import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

class UndoStep {
  UndoStep(this.label, this.undo, this.redo);

  /// What was done, in a few words: "מחיקה".
  final String label;
  final Future<void> Function() undo, redo;
}

/// A step that can't be taken back any more; [message] says why.
class UndoRefused implements Exception {
  const UndoRefused(this.message);
  final String message;
}

/// What the user changed since the app opened, to undo and redo in order. The
/// writes themselves record here, so a screen can't forget to. They are never
/// awaited: offline, a write resolves only once it is synced.
class AppUndo extends ChangeNotifier {
  static final instance = AppUndo();
  static const limit = 50;

  final _done = <UndoStep>[], _undone = <UndoStep>[];
  List<UndoStep>? _group;

  UndoStep? get last => _done.lastOrNull;
  UndoStep? get next => _undone.lastOrNull;

  /// Set by the app: shows what was undone, and what couldn't be.
  void Function(String text) say = (_) {};
  void Function(Object error, String what) fail = (_, _) {};

  void record(UndoStep step) {
    if (_group case final group?) return group.add(step);
    _done.add(step);
    if (_done.length > limit) _done.removeAt(0);
    _undone.clear();
    notifyListeners();
  }

  /// Everything [act] records before it returns is one step.
  void group(String label, void Function() act) {
    if (_group != null) return act();
    final steps = _group = [];
    try {
      act();
    } finally {
      _group = null;
      if (steps.isNotEmpty) {
        record(UndoStep(
          label,
          () => Future.wait([for (final s in steps.reversed) s.undo()]),
          () => Future.wait([for (final s in steps) s.redo()]),
        ));
      }
    }
  }

  /// The last step, or [step] (a message's own "ביטול") while it is still there.
  void undo([UndoStep? step]) => _move(step ?? last, _done, _undone, (s) => s.undo, 'בוטל');
  void redo() => _move(next, _undone, _done, (s) => s.redo, 'בוצע שוב');

  void _move(UndoStep? step, List<UndoStep> from, List<UndoStep> to,
      Future<void> Function() Function(UndoStep) write, String did) {
    if (step == null || !from.remove(step)) return;
    to.add(step);
    notifyListeners();
    say('$did: ${step.label}');
    Future.sync(write(step)).catchError((Object e) {
      to.remove(step);
      notifyListeners();
      fail(e, 'הפעולה "${step.label}" לא שוחזרה');
    });
  }

  /// Another account's changes aren't yours to undo.
  void clear() {
    if (_done.isEmpty && _undone.isEmpty) return;
    _done.clear();
    _undone.clear();
    Future.microtask(notifyListeners); // may be called while building
  }

  /// Ctrl+Z, Ctrl+Y and Ctrl+Shift+Z (Cmd on a Mac), by the key's place, so they
  /// work on a Hebrew layout too. In a text field they stay the field's own.
  bool onKey(KeyEvent e) {
    final keys = HardwareKeyboard.instance;
    final z = e.physicalKey == PhysicalKeyboardKey.keyZ;
    if (e is KeyUpEvent ||
        !(z || e.physicalKey == PhysicalKeyboardKey.keyY) ||
        !(keys.isControlPressed || keys.isMetaPressed) ||
        keys.isAltPressed ||
        FocusManager.instance.primaryFocus?.context?.findAncestorStateOfType<EditableTextState>() != null) {
      return false;
    }
    z && !keys.isShiftPressed ? undo() : redo();
    return true;
  }
}
