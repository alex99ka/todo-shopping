import 'package:flutter/material.dart';

import 'package:shared_preferences/shared_preferences.dart';

import '../core/errors.dart';
import '../lists/repo.dart' show avatars, loadNames, setMyAvatar, uid;

/// The recipe book's avatars (assets/avatars, drawn by its tool/make_avatars.py).
const avatarCount = 19;

/// Someone who never picked one: one of the twelve foods, from their uid.
/// The recipe book works it out the same way, so a person looks the same in both.
int defaultAvatar(String uid) => uid.codeUnits.fold(0, (a, c) => (a * 31 + c) % 1000003) % 12;

/// A person's small round picture: the one they picked, else their default.
class PersonAvatar extends StatelessWidget {
  const PersonAvatar(this.uid, {super.key, this.radius = 14, this.avatar, this.name});
  final String uid;
  final double radius;

  /// Shown instead of what [avatars] says (the picker's grid).
  final int? avatar;
  final String? name;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
        valueListenable: avatars,
        builder: (context, all, _) => Semantics(
          label: name,
          image: true,
          child: CircleAvatar(
            radius: radius,
            backgroundImage: AssetImage('assets/avatars/${avatar ?? all[uid] ?? defaultAvatar(uid)}.png'),
          ),
        ),
      );
}

/// After the update that brought avatars: once, to someone who has none yet.
/// A pick made in the recipe book counts too, since both read the same one.
Future<void> askAvatarOnce(BuildContext context) async {
  final prefs = await SharedPreferences.getInstance();
  if (prefs.getBool('avatar.asked') ?? false) return;
  await loadNames(); // the recipe book's answer, not the cached one
  if (avatars.value.containsKey(uid) || !context.mounted) return;
  await prefs.setBool('avatar.asked', true);
  if (!context.mounted) return;
  final messenger = ScaffoldMessenger.of(context);
  final pick = await pickAvatar(context, uid,
      intro: 'בחרו דמות, כדי שיזהו אתכם ברשימות ובספר המתכונים. אפשר להחליף בכל רגע בהגדרות.');
  if (pick == null || pick < 0) return;
  try {
    await setMyAvatar(pick);
  } catch (e) {
    showError(messenger, e, 'הדמות לא נשמרה');
  }
}

/// Pick one of the avatars; -1 is "the default", null cancelled.
Future<int?> pickAvatar(BuildContext context, String uid, {String? intro}) => showDialog<int>(
      context: context,
      builder: (c) {
        final current = avatars.value[uid];
        return AlertDialog(
          title: const Text('הדמות שלי'),
          content: SizedBox(
            width: 320,
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              if (intro != null) Padding(padding: const EdgeInsets.only(bottom: 12), child: Text(intro)),
              Flexible(child: GridView.count(
              crossAxisCount: 4,
              shrinkWrap: true,
              mainAxisSpacing: 8,
              crossAxisSpacing: 8,
              children: [
                for (var i = 0; i < avatarCount; i++)
                  InkWell(
                    customBorder: const CircleBorder(),
                    onTap: () => Navigator.pop(c, i),
                    child: Container(
                      decoration: (current ?? defaultAvatar(uid)) == i
                          ? BoxDecoration(
                              shape: BoxShape.circle,
                              border: Border.all(color: Theme.of(c).colorScheme.primary, width: 3))
                          : null,
                      child: PersonAvatar(uid, avatar: i, radius: 30, name: 'דמות ${i + 1}'),
                    ),
                  ),
              ],
            )),
            ]),
          ),
          actions: [
            if (current != null) TextButton(onPressed: () => Navigator.pop(c, -1), child: const Text('ברירת המחדל')),
            TextButton(onPressed: () => Navigator.pop(c), child: const Text('ביטול')),
          ],
        );
      },
    );
