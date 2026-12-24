# Push notifier

Firebase's free Spark plan has no Cloud Functions, so this small Python service sends the app's pushes instead. It runs in Docker on the Raspberry Pi and polls Firestore every `POLL_SECONDS`:

- **New items**: one push per list (and per person who added items) to everyone who can see the list, except the person who added them. The title is the list name and the body reads like `Alex added "Milk"` or `Alex added 12 items`.
- **Reminders**: items whose `remindAt` has passed get a `Reminder` push to every member, unless the item is already done. Then `reminded` is set to true.
- **Morning summary**: once a day from 08:00 (`DIGEST_HOUR`, `TIME_ZONE`), each person gets one push with their tasks due today and overdue. A task with an assignee counts only for them. The day is recorded in `notifier/state` first, so a restart never sends it twice.
- **Home Assistant** (`ha_sync.py`, optional): keeps app lists in two-way sync with HA to-do entities. See below.
- **New release**: about once an hour it checks GitHub's latest release. When the tag changes, it pushes `Update available` to every device. The first run only records the current tag.

Tapping a push opens the list (or Settings, for an update). Tokens that FCM reports as dead are deleted.

Each type goes only to people who left it on in the app's Settings (`users/{uid}.notify`: `items`, `reminders`, `morning`, `updates`; missing means on, which is every 3.x user).

- **Problem reports**: once a minute it forwards documents in `reports` (Settings › דיווח על בעיה, create-only in the rules) to the shared Telegram bot and deletes them.
- **Job alerts**: a step that starts failing sends one Telegram message; it alerts again only after it has worked once.

The service account `notifier@alex-todo-shopping.iam.gserviceaccount.com` has only `roles/datastore.user` and `roles/firebasecloudmessaging.admin`.

## Deploy on the Pi

This is its own compose project. It sits next to the recipe server's stack, not inside it, and exposes no ports.

```sh
# from this PC (repo root). The key is kept outside the repo, in ~/.keystores.
ssh -i ~/.ssh/pi5 alex@pi5-home-server.local mkdir -p /home/alex99ka/todo-notifier
scp -i ~/.ssh/pi5 notifier/notify.py notifier/ha_sync.py notifier/backup.py notifier/requirements.txt notifier/Dockerfile \
    notifier/docker-compose.yml notifier/.dockerignore alex@pi5-home-server.local:/home/alex99ka/todo-notifier/
scp -i ~/.ssh/pi5 ~/.keystores/notifier-service-account.json \
    alex@pi5-home-server.local:/home/alex99ka/todo-notifier/service-account.json

# on the Pi
cd /home/alex99ka/todo-notifier
chmod 600 service-account.json
docker compose up -d --build
docker compose logs -f        # expect "started: project alex-todo-shopping, poll 30s"
```

The container runs as uid 1000, the Pi's first user (`alex99ka`). If `id -u` on the Pi prints something else, change the `useradd --uid` line in the Dockerfile, or the key will not be readable.

To ship a new `notify.py`, copy it over and run `docker compose up -d --build` again. Settings live in `docker-compose.yml`: `APP_URL`, `GITHUB_REPO`, `POLL_SECONDS`, and `GOOGLE_APPLICATION_CREDENTIALS`. Optional: `DIGEST_HOUR` (8) and `TIME_ZONE` (Asia/Jerusalem); the Home Assistant settings go in `.env`.

On a restart, the service skips items added while it was down. It never replays history.
It re-checks the last 10 minutes on every poll, so an item saved offline (no signal in the
shop) still announces itself when it syncs, and nothing is announced twice.

## Home Assistant sync

Pairs an app list with an HA to-do entity, such as the built-in Shopping list (`todo.shopping_list`) or a Local To-do list. Whatever is added, renamed, ticked or deleted on one side shows up on the other within one poll: "Hey Google / Assist, add milk to the shopping list" lands in the app, and the app's list shows on HA dashboards and in automations. Only names and ticks cross over. Items from HA get their aisle from their name in the app. When both sides change the same item between polls, the app wins. The last synced state lives in Firestore at `notifier/ha-<listId>`.

It is off until `/home/alex99ka/todo-notifier/.env` exists on the Pi:

```sh
HA_TOKEN=<long-lived access token>      # HA: your profile > Security > Long-lived access tokens
HA_SYNC=<app list id>=todo.shopping_list # several: L1=todo.a,L2=todo.b
# HA_URL=http://127.0.0.1:8123          # default; the notifier runs with host networking
```

The list id is the last part of the list's address in the app (`/details/<id>`). Then run `chmod 600 .env && docker compose up -d`. Keep `.env` out of the repo, since the token is a full HA login.

## Daily backup

`backup.py` runs at 03:45 from the Pi's crontab, in this same image:

```
45 3 * * * cd /home/alex99ka/todo-notifier && /usr/bin/docker compose run --rm notifier python backup.py >> /home/alex99ka/todo-notifier/backup.log 2>&1
```

It writes every Firestore document (subcollections too) as one JSON, encrypted, to the
Drive folder "רשימות גיבוי" (`todo-shopping-YYYY-MM-DD.json.enc`, 30 kept), and records
`notifier/backup`. A failure goes to the shared Telegram bot. `.env` needs `DRIVE_CLIENT_ID`,
`DRIVE_CLIENT_SECRET`, `DRIVE_REFRESH_TOKEN` and `BACKUP_PASSPHRASE` (the same lines as the
recipe book's backup; the passphrase is in the password manager) and `TELEGRAM_BOT_TOKEN`,
`TELEGRAM_CHAT_ID`.

- Restore test (writes nothing): `docker compose run --rm notifier python backup.py --verify`
- Open a backup by hand: `openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -pass env:BACKUP_PASSPHRASE -in X.json.enc -out X.json`
- Put it back (overwrites those documents, asks first):
  `docker compose run --rm -v $PWD/X.json:/tmp/X.json notifier python backup.py --restore /tmp/X.json`

## Run locally

```sh
python -m venv notifier/.venv
notifier/.venv/Scripts/pip install -r notifier/requirements.txt   # bin/ instead of Scripts/ on Linux
notifier/.venv/Scripts/python notifier/notify.py --selftest       # pure logic, no network
GOOGLE_APPLICATION_CREDENTIALS=~/.keystores/notifier-service-account.json notifier/.venv/Scripts/python notifier/notify.py --once
```

`--once` runs one live cycle against the real project. It sends real pushes if anything is due.

## What it costs

Nothing. FCM is free, and the Firestore usage stays well inside the Spark quota (50k reads and 20k writes per day):

| What | Reads/day |
|---|---|
| 2 queries per poll, each costing 1 read even when empty: 2 × 2,880 polls at 30 s | 5,760 |
| Release check, which reads `notifier/state` once an hour | 24 |
| Per new-items push or reminder: the list, its household, the adder's profile, and 1 per member's token query (at least 1 each) | ~5–10 each |

That comes to about 12% of the read quota at idle. Writes happen only for reminders (one `reminded` flag each), dead-token deletes, and a new release. At `POLL_SECONDS=10`, idle cost triples to about 17k reads/day, which is still under the quota. Don't go lower than that.

GitHub's unauthenticated API allows 60 calls an hour. This service makes 1. While the repo has no releases, or if it is private, GitHub answers 404 and release pushes are simply skipped.

## Rotate the key

1. Google Cloud console → IAM & Admin → Service accounts → `notifier@…` → Keys → Add key → JSON. You can also run `gcloud iam service-accounts keys create service-account.json --iam-account=notifier@alex-todo-shopping.iam.gserviceaccount.com`.
2. Save it as `~/.keystores/notifier-service-account.json` on this PC, copy it over
   `/home/alex99ka/todo-notifier/service-account.json` on the Pi and `chmod 600` it.
3. Run `docker compose up -d --force-recreate`. A plain `restart` is not enough: a single-file bind mount keeps pointing at the old file once it has been replaced.
4. Check `docker compose logs` for the `started` line, then delete the old key in the console.

The key never goes into git or the image. It is listed in `.gitignore` and `.dockerignore`, and the container mounts it read-only.
