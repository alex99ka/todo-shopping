import 'package:flutter/material.dart';

import '../core/undo.dart';

/// Undo and redo, side by side; each is off when there is nothing for it.
class UndoButtons extends StatelessWidget {
  const UndoButtons({super.key});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: AppUndo.instance,
        builder: (context, _) {
          final h = AppUndo.instance;
          return Row(mainAxisSize: MainAxisSize.min, children: [
            IconButton(
              tooltip: h.last == null ? 'אין מה לבטל' : 'ביטול: ${h.last!.label}',
              icon: const Icon(Icons.undo),
              onPressed: h.last == null ? null : h.undo,
            ),
            IconButton(
              tooltip: h.next == null ? 'אין מה לבצע שוב' : 'ביצוע חוזר: ${h.next!.label}',
              icon: const Icon(Icons.redo),
              onPressed: h.next == null ? null : h.redo,
            ),
          ]);
        },
      );
}
