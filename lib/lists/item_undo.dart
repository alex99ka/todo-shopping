import 'package:cloud_firestore/cloud_firestore.dart';

/// [item] after a write of [changes]; the only FieldValue written to an item
/// removes its field.
Map<String, dynamic> applied(Map<String, dynamic> item, Map<String, Object?> changes) => {
      for (final e in {...item, ...changes}.entries)
        if (e.value is! FieldValue) e.key: e.value,
    };

/// The fields that turn [now] into [then]: only those, so an undo leaves what
/// others changed meanwhile. The rules fix who added an item and when, and let
/// `doneBy` name only [uid].
({Map<String, dynamic> set, List<String> remove}) itemDiff(
    Map<String, dynamic> now, Map<String, dynamic> then, String uid) {
  const fixed = {'by', 'date', 'listCreatedAt'};
  return (
    set: {
      for (final e in then.entries)
        if (!fixed.contains(e.key) && (e.value != now[e.key] || !now.containsKey(e.key)))
          e.key: e.key == 'doneBy' && e.value != uid ? null : e.value,
    },
    remove: [for (final k in now.keys) if (!then.containsKey(k)) k],
  );
}
