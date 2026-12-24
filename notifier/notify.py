"""Push notifier for Todo and Shopping.

Firebase's free plan has no Cloud Functions, so this polls Firestore and sends
the pushes itself: new items in a list, due reminders, a morning summary of the
day's tasks, and new releases, each only to people who left that type on in
Settings (users/{uid}.notify). It forwards problem reports (Firestore `reports`)
to Telegram, alerts there once when a job starts failing, and keeps lists in
sync with Home Assistant (ha_sync.py) when HA_TOKEN and HA_SYNC are set.

  python notify.py             run forever
  python notify.py --once      one live cycle
  python notify.py --selftest  check the pure logic, no network
"""

import json
import logging
import os
import sys
import time
import urllib.error
import urllib.request
import warnings
from datetime import datetime, timedelta
from zoneinfo import ZoneInfo

import firebase_admin
from firebase_admin import exceptions, firestore, messaging
from google.api_core.exceptions import FailedPrecondition
from google.cloud.firestore_v1.base_query import FieldFilter

import ha_sync

APP_URL = os.environ.get('APP_URL', 'https://alex-todo-shopping.web.app').rstrip('/')
GITHUB_REPO = os.environ.get('GITHUB_REPO', 'alex99ka/todo-shopping')
POLL_SECONDS = int(os.environ.get('POLL_SECONDS', '30'))
RELEASE_EVERY_S = 3600
# The morning summary goes out once a day from this hour, in this time zone.
DIGEST_HOUR = int(os.environ.get('DIGEST_HOUR', '8'))
TZ = ZoneInfo(os.environ.get('TIME_ZONE', 'Asia/Jerusalem'))
# Items are re-scanned this far behind the cursor: `date` is the client's clock
# and a write made offline (no signal in the shop) arrives late with an old date.
LOOKBACK_MS = 10 * 60 * 1000
REPORTS_PER_HOUR = 10
# FCM's answers that mean the token will never work again.
DEAD_TOKEN = (messaging.UnregisteredError, messaging.SenderIdMismatchError, exceptions.InvalidArgumentError)

log = logging.getLogger('notifier')
# The app stores FCM registration tokens (getToken), not the installation IDs that 'fid' wants.
warnings.filterwarnings('ignore', 'Message.token is deprecated')


def now_ms():
    return int(time.time() * 1000)


# --- pure logic (covered by --selftest) ---

def recipients(lst, household, exclude=None):
    """Everyone who sees the list: its members plus its household's members.

    Mirrors inHousehold() in firestore.rules: a household only counts when the
    list was filed under this incarnation of it (same createdAt), so whoever
    recreates a deleted household's id gets none of its old lists' pushes.
    Stricter than the rules: only while the list's owner is still in the
    household, so a list left behind by an owner who moved out stays quiet.
    """
    uids = set(lst.get('memberUids') or [])
    bound = lst.get('householdCreatedAt')
    hm = set((household or {}).get('memberUids') or [])
    if household and bound is not None and bound == household.get('createdAt') and lst.get('ownerUid') in hm:
        uids |= hm
    uids.discard(exclude)
    return uids


def same_epoch(item, lst):
    """Mirrors sameEpoch() in the rules: items left behind by a deleted list
    do not belong to a list later recreated under the same id."""
    return lst is not None and item.get('listCreatedAt') == lst.get('createdAt')


def wants(user, kind):
    """users/{uid}.notify.<kind>: the switch in Settings, on unless turned off."""
    notify = (user or {}).get('notify')
    return not isinstance(notify, dict) or notify.get(kind) is not False


def mates_of(households):
    """Everyone sharing a household with each member: their friends/{uid}.mates."""
    out = {}
    for h in households:
        ms = set(h.get('memberUids') or [])
        for m in ms:
            out.setdefault(m, set()).update(ms - {m})
    return out


def report_text(r):
    """One Telegram message per problem report (lib/core/report.dart's fields)."""
    lines = [f"🐞 משימות וקניות · {r.get('email')} · {r.get('version')} {r.get('platform')}",
             str(r.get('text') or ''), '']
    lines += [str(x) for x in (r.get('diagnostics') or [])]
    if r.get('errors'):
        lines += ['', 'שגיאות:'] + [str(x) for x in r['errors']]
    return '\n'.join(lines)[:4000]


def over_report_limit(sent, uid, now):
    """Any Google account can write reports: forward at most REPORTS_PER_HOUR per
    account (like the recipe server's /report). sent: {uid: [times forwarded]}."""
    sent[uid] = [t for t in sent.get(uid, []) if t > now - 3600]
    return len(sent[uid]) >= REPORTS_PER_HOUR


def display_name(user, uid=None):
    # users/{uid} is written by its owner with no size limit; an oversized body
    # makes FCM answer INVALID_ARGUMENT, which would read as a dead token.
    if uid == ha_sync.BY:
        return 'Home Assistant'
    return str((user or {}).get('displayName') or 'מישהו')[:60]


def digest_counts(rows, day_start, day_end):
    """rows: (uids who should hear about it, dueAt) -> {uid: (overdue, today)}."""
    out = {}
    for uids, due in rows:
        for uid in uids:
            late, today = out.get(uid, (0, 0))
            if due < day_start:
                late += 1
            elif due < day_end:
                today += 1
            out[uid] = (late, today)
    return {uid: c for uid, c in out.items() if any(c)}


def digest_text(late, today):
    parts = []
    if today:
        parts.append('משימה אחת להיום' if today == 1 else f'{today} משימות להיום')
    if late:
        parts.append('אחת באיחור' if late == 1 else f'{late} באיחור')
    return ' · '.join(parts)


def group_new_items(items):
    """(list_id, item) pairs in date order -> {(list_id, by): [items]}."""
    groups = {}
    for list_id, item in items:
        groups.setdefault((list_id, item.get('by')), []).append(item)
    return groups


def unseen(found, seen, floor):
    """Drop (item_id, list_id, item) already pushed, remember the rest, and
    forget ids older than the look-back floor so `seen` stays small."""
    fresh = [(list_id, item) for item_id, list_id, item in found if item_id not in seen]
    for item_id, _, item in found:
        seen[item_id] = item.get('date') or 0
    for item_id in [k for k, d in seen.items() if d <= floor]:
        del seen[item_id]
    return fresh


def added_text(who, names):
    return f'"{names[0]}" נוסף ע״י {who}' if len(names) == 1 else f'{len(names)} פריטים נוספו ע״י {who}'


def build_message(token, title, body, path):
    return messaging.Message(
        token=token,
        notification=messaging.Notification(title=title, body=body),
        data={'path': path},
        webpush=messaging.WebpushConfig(fcm_options=messaging.WebpushFCMOptions(link=APP_URL + path)),
        android=messaging.AndroidConfig(priority='high'),
    )


# --- Firestore / FCM ---

def send(token_snaps, title, body, path):
    refs = {s.id: s.reference for s in token_snaps}  # doc id == token; dict also dedupes
    tokens = list(refs)
    for i in range(0, len(tokens), 500):
        chunk = tokens[i:i + 500]
        resp = messaging.send_each([build_message(t, title, body, path) for t in chunk])
        for token, r in zip(chunk, resp.responses):
            if isinstance(r.exception, DEAD_TOKEN):
                refs[token].delete()
            elif r.exception:
                log.warning('push failed: %s', r.exception)
        log.info('push %r -> %d/%d delivered', title, resp.success_count, len(chunk))


def tokens_of(db, uids, kind):
    """The devices of everyone in uids who wants pushes of this kind."""
    users = db.collection('users')
    return [s for uid in uids if wants(users.document(uid).get().to_dict(), kind)
            for s in users.document(uid).collection('tokens').stream()]


def telegram(text):
    """The shared bot: sendMessage only (another service may read its updates)."""
    token, chat = os.environ.get('TELEGRAM_BOT_TOKEN'), os.environ.get('TELEGRAM_CHAT_ID')
    if not token or not chat:
        log.warning('Telegram is not set up; dropped: %s', text[:200])
        return False
    req = urllib.request.Request(f'https://api.telegram.org/bot{token}/sendMessage',
                                 data=json.dumps({'chat_id': chat, 'text': text[:4000]}).encode(),
                                 headers={'Content-Type': 'application/json'})
    with urllib.request.urlopen(req, timeout=20):
        return True


def members(db, list_id, exclude=None):
    """(list doc, recipient uids), or (None, empty) if the list is gone."""
    lst = db.collection('lists').document(list_id).get().to_dict()
    if lst is None:
        return None, set()
    hid = lst.get('householdId')
    household = db.collection('households').document(hid).get().to_dict() if hid else None
    return lst, recipients(lst, household, exclude)


def new_items(db, st):
    # ponytail: date is the client's clock. The look-back window catches late and
    # offline writes up to LOOKBACK_MS old; a phone whose clock is further behind
    # than that is still missed. The upper bound stops a phone running ahead from
    # dragging the cursor into the future. Real fix: a server timestamp on items.
    snaps = (db.collection_group('items')
             .where(filter=FieldFilter('date', '>', st['cursor'] - LOOKBACK_MS))
             .where(filter=FieldFilter('date', '<=', now_ms()))
             .order_by('date')
             .stream())
    found = [(s.id, s.reference.parent.parent.id, s.to_dict()) for s in snaps]
    if found:
        st['cursor'] = max(st['cursor'], max(item['date'] for _, _, item in found))
    # Marked seen before sending: a failed send drops that push instead of repeating it every poll.
    items = unseen(found, st['seen'], st['cursor'] - LOOKBACK_MS)
    for (list_id, by), group in group_new_items(items).items():
        lst, uids = members(db, list_id, exclude=by)
        group = [i for i in group if same_epoch(i, lst)]
        if not uids or not group:
            continue
        user = db.collection('users').document(by).get().to_dict() if by and by != ha_sync.BY else None
        names = [i.get('name') or '' for i in group]
        send(tokens_of(db, uids, 'items'), lst.get('name') or 'רשימה', added_text(display_name(user, by), names),
             f'/details/{list_id}')


def reminders(db, st):
    snaps = (db.collection_group('items')
             .where(filter=FieldFilter('reminded', '==', False))
             .where(filter=FieldFilter('remindAt', '<=', now_ms()))
             .limit(200)
             .stream())
    for s in snaps:
        item = s.to_dict()
        if not item.get('state'):
            list_id = s.reference.parent.parent.id
            lst, uids = members(db, list_id)
            if same_epoch(item, lst):
                send(tokens_of(db, uids, 'reminders'), 'תזכורת', item.get('name') or '', f'/details/{list_id}')
        s.reference.update({'reminded': True})


def digest(db, st):
    """Once a day after DIGEST_HOUR: each person's tasks due today and overdue.
    A task with an assignee counts only for them."""
    now = datetime.now(TZ)
    day = now.date().isoformat()
    if now.hour < DIGEST_HOUR or st.get('digest_day') == day:
        return
    ref = db.document('notifier/state')
    if (ref.get().to_dict() or {}).get('lastDigest') == day:
        st['digest_day'] = day
        return
    start = now.replace(hour=0, minute=0, second=0, microsecond=0)
    day_start = int(start.timestamp() * 1000)
    day_end = int((start + timedelta(days=1)).timestamp() * 1000)
    snaps = (db.collection_group('items')
             .where(filter=FieldFilter('state', '==', False))
             .where(filter=FieldFilter('dueAt', '<', day_end))
             .stream())
    lists, rows = {}, []
    for s in snaps:
        item = s.to_dict()
        list_id = s.reference.parent.parent.id
        if list_id not in lists:
            lists[list_id] = members(db, list_id)
        lst, uids = lists[list_id]
        if not same_epoch(item, lst):
            continue
        who = {item['assignee']} & uids if item.get('assignee') in uids else uids
        rows.append((who, item['dueAt']))
    # Recorded once the query worked (a missing index retries next poll) and before
    # sending, so a restart or a failed send never repeats it.
    st['digest_day'] = day
    ref.set({'lastDigest': day}, merge=True)
    for uid, (late, today) in digest_counts(rows, day_start, day_end).items():
        send(tokens_of(db, [uid], 'morning'), 'בוקר טוב', digest_text(late, today), '/home')
    log.info('digest %s sent', day)


def ha(db, st):
    ha_sync.sync(db, now_ms, st)


def newest_release(releases):
    """The tag of the newest full release in GitHub's list (newest first), or None."""
    return next((r['tag_name'] for r in releases if not r.get('draft') and not r.get('prerelease')), None)


def latest_release():
    """Latest release tag, or None while the repo has no releases. The recipe
    server's copy of the list first: GitHub's 60 calls/hour are shared by the whole home."""
    for url in (f'https://pi5-home-server-ts.tail4f470e.ts.net/api/v1/releases/{GITHUB_REPO.split("/")[-1]}',
                f'https://api.github.com/repos/{GITHUB_REPO}/releases?per_page=10'):
        req = urllib.request.Request(
            url, headers={'Accept': 'application/vnd.github+json', 'User-Agent': 'todo-shopping-notifier'})
        try:
            with urllib.request.urlopen(req, timeout=20) as r:
                return newest_release(json.load(r))
        except (OSError, ValueError) as e:
            error = e
    raise error


def release(db, st):
    if time.time() < st['next_release']:
        return
    # Set before trying, so a failing GitHub is not hit every poll (60 calls/hour limit).
    st['next_release'] = time.time() + RELEASE_EVERY_S
    tag = latest_release()
    if tag is None:
        return
    ref = db.document('notifier/state')
    stored = (ref.get().to_dict() or {}).get('lastRelease')
    if tag == stored:
        return
    if stored is not None:
        version = tag.lstrip('v')
        users = {d.id: d.to_dict() for d in db.collection('users').stream()}
        send([t for t in db.collection_group('tokens').stream()
               if wants(users.get(t.reference.parent.parent.id), 'updates')],
             'עדכון זמין', f'גרסה {version} מוכנה — פתחו את האפליקציה כדי לעדכן', '/settings')
    ref.set({'lastRelease': tag}, merge=True)
    log.info('release %s stored (was %s)', tag, stored)


def reports(db, st):
    """Settings › דיווח על בעיה lands in `reports`; each goes to Telegram, then away.
    Once a minute: an empty query still costs a read."""
    if time.time() < st.get('next_reports', 0):
        return
    st['next_reports'] = time.time() + 60
    sent = st.setdefault('report_times', {})
    for s in db.collection('reports').limit(20).stream():
        r, now = s.to_dict() or {}, time.time()
        if over_report_limit(sent, r.get('uid'), now):
            log.warning('report from %s dropped: over %d an hour', r.get('uid'), REPORTS_PER_HOUR)
            s.reference.delete()
        elif telegram(report_text(r)):
            sent[r.get('uid')].append(now)
            s.reference.delete()


def mates(db, st):
    """Housemates are friends, so the app can add them to a list directly
    (firestore.rules isFriendAdd). A listener on households marks a change;
    only then are they read again."""
    if 'mates_watch' not in st:
        st['mates_dirty'] = True
        st['mates'] = {d.id: set((d.to_dict() or {}).get('mates') or {}) for d in db.collection('friends').stream()}
        st['mates_watch'] = db.collection('households').on_snapshot(
            lambda *_: st.__setitem__('mates_dirty', True))
    if not st['mates_dirty']:
        return
    st['mates_dirty'] = False
    try:
        want = mates_of(d.to_dict() or {} for d in db.collection('households').stream())
        names = {}
        # shortcut: a renamed housemate keeps the old name here until the household changes.
        for uid in set(want) | set(st['mates']):
            new = want.get(uid, set())
            if new == st['mates'].get(uid, set()):
                continue
            for m in new - names.keys():
                names[m] = display_name(db.collection('users').document(m).get().to_dict())
            db.collection('friends').document(uid).set({'mates': {m: {'name': names[m]} for m in new}},
                                                       merge=['mates'])
            st['mates'][uid] = new
    except Exception:
        st['mates_dirty'] = True
        raise


def cycle(db, st):
    failing = st.setdefault('failing', set())
    for step in (new_items, reminders, digest, release, reports, mates, ha):
        try:
            step(db, st)
            failing.discard(step.__name__)
            continue
        except FailedPrecondition as e:
            log.error('%s: index missing or still building, retrying next poll: %s', step.__name__, e.message)
            error = e.message
        except Exception as e:
            log.exception('%s failed', step.__name__)
            error = f'{type(e).__name__}: {e}'
        # One alert per outage, not one a poll.
        if step.__name__ not in failing:
            failing.add(step.__name__)
            try:
                telegram(f'⚠️ משימות וקניות: {step.__name__} נכשל\n{error}'[:1000])
            except Exception:
                log.exception('could not even send the alert')


def selftest():
    assert recipients({'memberUids': ['a', 'b']}, None) == {'a', 'b'}
    filed = {'memberUids': ['a', 'b'], 'ownerUid': 'a', 'householdCreatedAt': 'T0'}
    assert recipients(filed, {'memberUids': ['a', 'c'], 'createdAt': 'T0'}, exclude='a') == {'b', 'c'}
    # The owner left the household: its members no longer get this list's pushes.
    assert recipients(filed, {'memberUids': ['c'], 'createdAt': 'T0'}) == {'a', 'b'}
    # A recreated household (new createdAt) or an unbound list adds no household members.
    assert recipients(filed, {'memberUids': ['x'], 'createdAt': 'T1'}) == {'a', 'b'}
    assert recipients({'memberUids': ['a']}, {'memberUids': ['x'], 'createdAt': None}) == {'a'}
    assert recipients({}, None, exclude='x') == set()

    sent = {'u': [100.0 + i for i in range(REPORTS_PER_HOUR)]}
    assert over_report_limit(sent, 'u', 200.0) and not over_report_limit(sent, 'v', 200.0)
    assert not over_report_limit(sent, 'u', 100.0 + 3600) and len(sent['u']) == REPORTS_PER_HOUR - 1

    assert same_epoch({'listCreatedAt': 'T0'}, {'createdAt': 'T0'})
    assert not same_epoch({'listCreatedAt': 'T0'}, {'createdAt': 'T1'})
    assert not same_epoch({'listCreatedAt': 'T0'}, None)
    assert display_name({'displayName': 'x' * 5000}) == 'x' * 60
    assert display_name(None) == 'מישהו'
    assert mates_of([{'memberUids': ['a', 'b']}, {'memberUids': ['a', 'c']}, {}]) ==         {'a': {'b', 'c'}, 'b': {'a'}, 'c': {'a'}}
    assert display_name(None, 'home-assistant') == 'Home Assistant'

    # The per-type switches: on unless turned off.
    assert wants(None, 'items') and wants({}, 'items') and wants({'notify': {'morning': False}}, 'items')
    assert not wants({'notify': {'items': False}}, 'items')
    assert wants({'notify': 'junk'}, 'items')
    text = report_text({'email': 'a@b', 'version': '4.0.0', 'platform': 'android', 'text': 'נתקע',
                        'diagnostics': ['גרסה: 4.0.0'], 'errors': ['X1 boom']})
    assert 'נתקע' in text and 'X1 boom' in text and text.startswith('🐞')
    assert len(report_text({'text': 'x' * 9000})) == 4000

    # Morning summary: per person; an item for someone in particular counts only for them.
    rows = [({'a', 'b'}, 50), ({'a', 'b'}, 150), ({'b'}, 160), ({'a'}, 999)]
    assert digest_counts(rows, 100, 200) == {'a': (1, 1), 'b': (1, 2)}
    assert digest_text(1, 2) == '2 משימות להיום · אחת באיחור'
    assert digest_text(0, 1) == 'משימה אחת להיום'
    ha_sync.selftest()

    milk, eggs, bread, tea = ({'name': n, 'by': b} for n, b in
                              (('Milk', 'u1'), ('Eggs', 'u1'), ('Bread', 'u1'), ('Tea', 'u2')))
    items = [('L1', milk), ('L2', eggs), ('L1', bread), ('L1', tea)]
    assert group_new_items(items) == {('L1', 'u1'): [milk, bread], ('L2', 'u1'): [eggs], ('L1', 'u2'): [tea]}

    # Look-back: an item already pushed is not pushed again by the next poll;
    # a late item (older date) still is; old ids are forgotten.
    seen = {}
    first = unseen([('i1', 'L1', {'date': 100}), ('i2', 'L1', {'date': 50})], seen, floor=0)
    assert [i['date'] for _, i in first] == [100, 50] and seen == {'i1': 100, 'i2': 50}
    again = unseen([('i1', 'L1', {'date': 100}), ('i3', 'L1', {'date': 90})], seen, floor=60)
    assert [i['date'] for _, i in again] == [90] and seen == {'i1': 100, 'i3': 90}

    assert added_text('Alex', ['Milk']) == '"Milk" נוסף ע״י Alex'
    assert added_text('Alex', ['x'] * 12) == '12 פריטים נוספו ע״י Alex'

    m = build_message('tok', 'Groceries', 'Alex added "Milk"', '/details/L1')
    assert (m.token, m.data, m.notification.title) == ('tok', {'path': '/details/L1'}, 'Groceries')
    assert m.webpush.fcm_options.link == APP_URL + '/details/L1' and APP_URL.startswith('https://')
    assert m.android.priority == 'high'
    full, beta, draft = {'tag_name': '1.0.0'}, {'tag_name': '1.2.0', 'prerelease': True}, {'tag_name': '1.3.0', 'draft': True}
    assert newest_release([draft, beta, full]) == '1.0.0'
    assert newest_release([beta]) is None and newest_release([]) is None
    print('selftest ok')


def main():
    logging.basicConfig(level=logging.INFO, format='%(asctime)s %(levelname)s %(message)s')
    if '--selftest' in sys.argv:
        return selftest()
    os.environ.setdefault('GOOGLE_APPLICATION_CREDENTIALS', '/app/service-account.json')
    db = firestore.client(firebase_admin.initialize_app())
    # cursor = boot time, so history is never replayed; seen = ids pushed within the look-back window
    st = {'cursor': now_ms(), 'next_release': 0, 'seen': {}}
    log.info('started: project %s, poll %ss', db.project, POLL_SECONDS)
    while True:
        cycle(db, st)
        if '--once' in sys.argv:
            return
        time.sleep(POLL_SECONDS)


if __name__ == '__main__':
    main()
