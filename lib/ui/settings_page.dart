import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../config.dart';
import '../core/app_info.dart';
import '../core/auth.dart';
import '../core/diagnostics.dart';
import '../core/errors.dart';
import '../core/export.dart';
import '../core/home_widgets.dart';
import '../core/lock.dart';
import '../core/notifications.dart';
import '../core/remote_config.dart';
import '../core/report.dart';
import '../core/settings_store.dart';
import '../core/tour.dart';
import '../core/update.dart';
import '../core/web_update.dart';
import '../lists/logic.dart' show oneSlip;
import '../lists/repo.dart' show myName, setMyAvatar, setMyName;
import 'avatar.dart';
import 'common.dart' show askText;
import 'skeleton.dart';

/// As in the recipe book: a search over the groups, each group a page of its
/// own, in this order: look, devices, updates, notifications, security, data,
/// help, account.
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  bool? _fingerprint;
  final _search = TextEditingController();

  /// Bumped when this page's own state changes, so an open group page redraws.
  final _revision = ValueNotifier(0);

  @override
  void dispose() {
    _search.dispose();
    _revision.dispose();
    super.dispose();
  }

  void _changed(VoidCallback f) {
    setState(f);
    _revision.value++;
  }

  @override
  void initState() {
    super.initState();
    fingerprintSetting().then((v) {
      if (mounted) _changed(() => _fingerprint = v);
    });
  }

  ScaffoldMessengerState get _messenger => ScaffoldMessenger.of(context);
  void _say(String text) => _messenger.showSnackBar(SnackBar(content: Text(text)));

  Future<void> _toggleFingerprint(bool on) async {
    if (!on) {
      await disableFingerprint();
      _changed(() => _fingerprint = false);
      return;
    }
    final r = await enableFingerprint();
    if (!mounted) return;
    _changed(() => _fingerprint = r == FingerprintResult.enabled);
    if (r == FingerprintResult.unsupported) _say(errorText(Errors.noBiometrics));
  }

  Future<void> _report() async {
    final c = TextEditingController();
    final text = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('דיווח על בעיה'),
        content: TextField(
          controller: c,
          autofocus: true,
          maxLines: 5,
          decoration: const InputDecoration(
            hintText: 'מה קרה? מה ניסיתם לעשות?',
            helperText: 'יישלחו גם הגרסה, המכשיר והשגיאות האחרונות',
            helperMaxLines: 2,
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('ביטול')),
          FilledButton(onPressed: () => Navigator.pop(ctx, c.text), child: const Text('שליחה')),
        ],
      ),
    );
    if (text == null || text.trim().isEmpty) return;
    try {
      await sendProblemReport(text.trim());
      _say('הדיווח נשלח. תודה!');
    } catch (e) {
      showError(_messenger, e, 'שליחת הדיווח נכשלה');
    }
  }

  /// The name friends see, here and in the recipe book; empty = the Google name.
  Future<void> _myName() async {
    final google = FirebaseAuth.instance.currentUser?.displayName ?? '';
    final name = await askText(
      context,
      'השם שלי',
      initial: myName.value.isEmpty ? google : myName.value,
      hint: 'ריק = השם מחשבון Google',
      allowEmpty: true,
      maxLength: 40,
    );
    if (name == null || !mounted) return;
    try {
      await setMyName(name == google ? '' : name);
    } catch (e) {
      showError(_messenger, e, 'השם לא נשמר');
    }
  }

  Future<void> _myAvatar() async {
    final me = FirebaseAuth.instance.currentUser?.uid ?? '';
    final pick = await pickAvatar(context, me);
    if (pick == null || !mounted) return;
    try {
      await setMyAvatar(pick);
    } catch (e) {
      showError(_messenger, e, 'הדמות לא נשמרה');
    }
  }

  void _whatsNew() {
    // This version's own steps, else its release notes as one card.
    final steps = whatsNew(AppInfo.previousVersion(), AppInfo.version);
    Navigator.popUntil(context, (r) => r.isFirst);
    runningTour.value = steps.isNotEmpty
        ? steps
        : [
            TourStep(
              'מה חדש בגרסה ${AppInfo.version}',
              AppConfig.releaseNotes.isEmpty ? 'תיקונים ושיפורים.' : AppConfig.releaseNotes,
            ),
          ];
  }

  List<_Group> _groups() {
    final user = FirebaseAuth.instance.currentUser;
    final updater = AppUpdater.instance;
    return [
      _Group(
        'העדפות',
        Icons.tune,
        ['ערכת נושא', 'כמו במכשיר', 'בהיר', 'כהה'],
        [
          ListenableBuilder(
            listenable: SettingsStore.instance,
            builder: (context, _) => Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: SegmentedButton<ThemeMode>(
                segments: const [
                  ButtonSegment(value: ThemeMode.system, label: Text('כמו במכשיר')),
                  ButtonSegment(value: ThemeMode.light, label: Text('בהיר')),
                  ButtonSegment(value: ThemeMode.dark, label: Text('כהה')),
                ],
                selected: {SettingsStore.instance.themeMode},
                onSelectionChanged: (s) => SettingsStore.instance.setThemeMode(s.first),
              ),
            ),
          ),
        ],
      ),
      if (homeWidgetsSupported)
        _Group(
          'שיתוף ומכשירים',
          Icons.devices_other_outlined,
          ['הוספת וידג׳ט למסך הבית'],
          [
            ListTile(
              leading: const Icon(Icons.widgets_outlined),
              title: const Text('הוספת וידג׳ט למסך הבית'),
              subtitle: const Text('מעבר בין רשימות, סימון והוספה בלי לפתוח את האפליקציה'),
              onTap: () => pinHomeWidget(context),
            ),
          ],
        ),
      _Group(
        'האפליקציה והעדכונים',
        Icons.system_update,
        ['גרסה', 'בדיקת עדכונים', 'גרסאות בטא', 'מה חדש בגרסה הזו'],
        tour: ['settings.update'],
        [
          TourTarget(
            'settings.update',
            child: ListenableBuilder(
              listenable: Listenable.merge([updater, WebUpdate.instance]),
              builder: (context, _) => ListTile(
                leading: const Icon(Icons.system_update),
                // Only early users see whether this is a beta.
                title: Text(
                  'גרסה ${AppInfo.versionLabel}'
                  '${RemoteConfig.instance.earlyUser && updater?.runningBeta == true ? ' · בטא' : ''}',
                ),
                subtitle: Text(
                  updater == null
                      ? (WebUpdate.instance.available != null
                            ? 'גרסה ${WebUpdate.instance.available} זמינה: רענון'
                            : 'האתר מתעדכן לבד')
                      : updater.checking
                      ? 'בודק…'
                      : updater.progress != null
                      ? 'מוריד… ${(updater.progress! * 100).round()}%'
                      : updater.error != null
                      ? errorText(updater.error!)
                      : updater.available != null
                      ? (updater.ready && updater.installsByItself
                            ? 'גרסה ${updater.available!.version} תותקן לבד כשתצאו'
                            : 'גרסה ${updater.available!.version} זמינה')
                      : updater.lastResult ?? 'מתעדכן לבד ברקע',
                ),
                trailing: updater?.available != null
                    ? FilledButton(onPressed: updater!.install, child: const Text('עדכון'))
                    : TextButton(
                        onPressed: () => updater == null
                            ? (WebUpdate.instance.available != null
                                  ? WebUpdate.instance.apply()
                                  : WebUpdate.instance.check())
                            : updater.check(),
                        child: const Text('בדיקה'),
                      ),
              ),
            ),
          ),
          if (updater != null && RemoteConfig.instance.earlyUser)
            ListenableBuilder(
              listenable: SettingsStore.instance,
              builder: (context, _) => SwitchListTile(
                secondary: const Icon(Icons.science_outlined),
                title: const Text('גרסאות בטא'),
                subtitle: const Text('מקבלים כל גרסה ראשונים, לפני שהיא עוברת לכולם. רק אצלך'),
                value: SettingsStore.instance.beta,
                onChanged: (on) {
                  SettingsStore.instance.setBeta(on);
                  updater.early = on;
                },
              ),
            ),
          ListTile(
            leading: const Icon(Icons.new_releases_outlined),
            title: const Text('מה חדש בגרסה הזו'),
            onTap: _whatsNew,
          ),
        ],
      ),
      _Group(
        'התראות',
        Icons.notifications_outlined,
        ['התראות במכשיר הזה', ...notificationTypes.values],
        [
          if (kIsWeb)
            ListTile(
              leading: const Icon(Icons.notifications_active_outlined),
              title: const Text('התראות במכשיר הזה'),
              onTap: () async => _say(await enableWebNotifications()),
            ),
          if (defaultTargetPlatform == TargetPlatform.windows && !kIsWeb)
            const ListTile(leading: Icon(Icons.info_outline), title: Text('במחשב יש רק התראות של האפליקציה עצמה')),
          if (user != null)
            StreamBuilder<Map<String, bool>>(
              stream: notificationPrefs(),
              builder: (context, snap) => Column(
                children: [
                  for (final e in notificationTypes.entries)
                    SwitchListTile(
                      title: Text(e.value),
                      value: snap.data?[e.key] ?? true,
                      onChanged: (v) => setNotificationPref(e.key, v),
                    ),
                ],
              ),
            ),
        ],
      ),
      _Group(
        'אבטחה ופרטיות',
        Icons.shield_outlined,
        ['כניסה בטביעת אצבע', 'כניסה קודמת לחשבון', 'מה מגן על הנתונים'],
        tour: ['settings.fingerprint'],
        [
          if (_fingerprint != null)
            TourTarget(
              'settings.fingerprint',
              child: SwitchListTile(
                secondary: const Icon(Icons.fingerprint),
                title: const Text('כניסה בטביעת אצבע'),
                subtitle: const Text('נפתח בטביעת אצבע, ואחרי 5 דקות בחוץ'),
                value: _fingerprint!,
                onChanged: _toggleFingerprint,
              ),
            ),
          if (user != null)
            StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
              stream: FirebaseFirestore.instance.doc('users/${user.uid}').snapshots(),
              builder: (context, snap) {
                final prev = snap.data?.data()?['previousSignIn'];
                final where = snap.data?.data()?['previousPlatform'];
                return ListTile(
                  leading: const Icon(Icons.history),
                  title: const Text('כניסה קודמת לחשבון'),
                  subtitle: Text(
                    prev is Timestamp
                        ? '${prev.toDate().toString().substring(0, 16)}${where == null ? '' : ' · $where'}'
                        : 'זו הכניסה הראשונה',
                  ),
                );
              },
            ),
          const ListTile(
            leading: Icon(Icons.shield_outlined),
            title: Text('מה מגן על הנתונים'),
            subtitle: Text(
              'רשימה גלויה רק למי שבה ולמשק הבית שלה, וכללי Firebase '
              'בודקים כל קריאה וכתיבה. כל לילה נשמר גיבוי מוצפן. מומלץ אימות '
              'דו-שלבי בחשבון Google.',
            ),
          ),
        ],
      ),
      _Group(
        'הרשימות והנתונים',
        Icons.storage_outlined,
        ['ייצוא נתונים'],
        [
          ListTile(
            leading: const Icon(Icons.download_outlined),
            title: const Text('ייצוא נתונים'),
            subtitle: const Text('כל הרשימות: JSON וקובץ CSV לאקסל'),
            onTap: () async {
              try {
                final n = await exportData();
                _say('יוצאו $n רשומות');
              } catch (e) {
                showError(_messenger, e, 'הייצוא נכשל');
              }
            },
          ),
        ],
      ),
      _Group(
        'עזרה ותמיכה',
        Icons.help_outline,
        ['סיור באפליקציה', 'דיווח על בעיה', 'מצב המערכת'],
        tour: ['settings.report', 'settings.tour'],
        [
          TourTarget(
            'settings.tour',
            child: ListTile(
              leading: const Icon(Icons.school_outlined),
              title: const Text('סיור באפליקציה'),
              subtitle: const Text('הדרכה אינטראקטיבית בכל מה שיש כאן'),
              onTap: () {
                Navigator.popUntil(context, (r) => r.isFirst);
                runningTour.value = fullTour;
              },
            ),
          ),
          TourTarget(
            'settings.report',
            child: ListTile(
              leading: const Icon(Icons.bug_report_outlined),
              title: const Text('דיווח על בעיה'),
              onTap: _report,
            ),
          ),
          ListTile(
            leading: const Icon(Icons.monitor_heart_outlined),
            title: const Text('מצב המערכת'),
            onTap: () => Navigator.push(context, MaterialPageRoute<void>(builder: (_) => const DiagnosticsPage())),
          ),
        ],
      ),
      _Group(
        'החשבון שלך',
        Icons.account_circle_outlined,
        ['הדמות שלי', 'השם שלי', 'החלפת חשבון', 'יציאה'],
        [
          ListTile(
            leading: PersonAvatar(user?.uid ?? '', radius: 16),
            title: const Text('הדמות שלי'),
            subtitle: const Text('כך מזהים אותך ברשימות, גם בספר המתכונים'),
            onTap: _myAvatar,
          ),
          ValueListenableBuilder(
            valueListenable: myName,
            builder: (context, mine, _) => ListTile(
              leading: const Icon(Icons.badge_outlined),
              title: const Text('השם שלי'),
              subtitle: Text(
                '${mine.isEmpty ? user?.displayName ?? '' : mine} · כך חברים רואים אותך, '
                'גם בספר המתכונים',
              ),
              onTap: _myName,
            ),
          ),
          ListTile(
            leading: const Icon(Icons.account_circle_outlined),
            title: Text(user?.displayName ?? ''),
            subtitle: Text(user?.email ?? ''),
          ),
          ListTile(
            leading: const Icon(Icons.switch_account_outlined),
            title: const Text('החלפת חשבון'),
            onTap: () async {
              Navigator.popUntil(context, (r) => r.isFirst);
              try {
                await Auth.switchAccount();
              } catch (e) {
                showError(_messenger, e, 'החלפת החשבון נכשלה');
              }
            },
          ),
          ListTile(
            leading: const Icon(Icons.logout),
            title: const Text('יציאה'),
            onTap: () async {
              final yes = await showDialog<bool>(
                context: context,
                builder: (c) => AlertDialog(
                  title: const Text('לצאת מהחשבון?'),
                  content: const Text('הכניסה הבאה תהיה שוב עם Google.'),
                  actions: [
                    TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('ביטול')),
                    FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('יציאה')),
                  ],
                ),
              );
              if (yes != true || !mounted) return;
              Navigator.popUntil(context, (r) => r.isFirst);
              await Auth.signOut();
            },
          ),
        ],
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final groups = _groups();
    final query = _search.text.trim().toLowerCase();
    final shown = query.isEmpty ? groups : groups.where((g) => g.corpus.contains(query)).toList();
    final terms = {
      for (final g in groups) ...[g.title, ...g.terms],
    };
    final suggestions = query.isEmpty
        ? const <String>[]
        : terms.where((t) => t.toLowerCase() != query && t.toLowerCase().contains(query)).take(5).toList();
    // Nothing found: a term with one letter off ("התרעות" → "התראות").
    final meant = shown.isNotEmpty || query.length < 3
        ? null
        : terms.where((t) => t.split(' ').any((w) => oneSlip(w, query))).firstOrNull;
    return Scaffold(
      appBar: AppBar(title: const Text('הגדרות')),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: TextField(
              controller: _search,
              onChanged: (_) => setState(() {}),
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                prefixIcon: const Icon(Icons.search),
                hintText: 'חיפוש בהגדרות',
                border: const OutlineInputBorder(),
                suffixIcon: query.isEmpty
                    ? null
                    : IconButton(
                        tooltip: 'ניקוי החיפוש',
                        icon: const Icon(Icons.close),
                        onPressed: () => setState(_search.clear),
                      ),
              ),
            ),
          ),
          if (suggestions.isNotEmpty)
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsetsDirectional.fromSTEB(16, 2, 16, 8),
              child: Row(
                children: [
                  for (final s in suggestions)
                    Padding(
                      padding: const EdgeInsetsDirectional.only(end: 8),
                      child: ActionChip(
                        avatar: const Icon(Icons.search, size: 16),
                        label: Text(s),
                        onPressed: () => _complete(s),
                      ),
                    ),
                ],
              ),
            ),
          Expanded(
            child: shown.isEmpty
                ? Center(
                    child: Wrap(
                      alignment: WrapAlignment.center,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        const Text('לא נמצאו הגדרות'),
                        if (meant != null)
                          TextButton(onPressed: () => _complete(meant), child: Text('התכוונת ל־$meant?')),
                      ],
                    ),
                  )
                : ListView(children: [for (final g in shown) _groupTile(g), const SizedBox(height: 32)]),
          ),
        ],
      ),
    );
  }

  void _complete(String s) => setState(
    () => _search.value = TextEditingValue(
      text: s,
      selection: TextSelection.collapsed(offset: s.length),
    ),
  );

  Widget _groupTile(_Group g) {
    Widget tile = ListTile(
      leading: Icon(g.icon),
      title: Text(g.title),
      subtitle: Text(g.terms.take(3).join(' · '), maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: const Icon(Icons.chevron_right),
      onTap: () => Navigator.push(
        context,
        MaterialPageRoute<void>(
          builder: (_) => Scaffold(
            appBar: AppBar(title: Text(g.title)),
            // Rebuilt from this page's state, so a switch flipped there shows at once.
            body: ValueListenableBuilder(
              valueListenable: _revision,
              builder: (context, _, _) => ListView(
                children: [..._groups().firstWhere((x) => x.title == g.title).children, const SizedBox(height: 32)],
              ),
            ),
          ),
        ),
      ),
    );
    // The tour points at the group while its settings are a tap away.
    for (final id in g.tour) {
      tile = TourTarget(id, child: tile);
    }
    return tile;
  }
}

/// One group of settings: a tile here, a page of its own when tapped.
class _Group {
  _Group(this.title, this.icon, this.terms, this.children, {this.tour = const []});
  final String title;
  final IconData icon;

  /// What the search finds it by: its settings' names.
  final List<String> terms;
  final List<Widget> children;
  final List<String> tour;

  String get corpus => [title, ...terms].join(' ').toLowerCase();
}

class DiagnosticsPage extends StatefulWidget {
  const DiagnosticsPage({super.key});

  @override
  State<DiagnosticsPage> createState() => _DiagnosticsPageState();
}

class _DiagnosticsPageState extends State<DiagnosticsPage> {
  late Future<List<Check>> _checks = runDiagnostics();

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('מצב המערכת')),
      body: RefreshIndicator(
        onRefresh: () async {
          setState(() => _checks = runDiagnostics());
          await _checks;
        },
        child: FutureBuilder<List<Check>>(
          future: _checks,
          builder: (context, snap) => !snap.hasData
              ? const SkeletonList(rows: 5)
              : ListView(
                  children: [
                    for (final check in snap.data!)
                      ListTile(
                        leading: Icon(
                          check.ok == null
                              ? Icons.info_outline
                              : check.ok!
                              ? Icons.check_circle_outline
                              : Icons.error_outline,
                          color: check.ok == false ? c.error : c.primary,
                        ),
                        title: Text(check.label),
                        subtitle: Text(check.value),
                      ),
                  ],
                ),
        ),
      ),
    );
  }
}
