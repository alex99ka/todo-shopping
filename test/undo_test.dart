import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:todo_shopping/core/undo.dart';
import 'package:todo_shopping/lists/item_undo.dart';
import 'package:todo_shopping/ui/undo_buttons.dart';

void main() {
  late AppUndo h;
  late List<String> log;
  UndoStep step(String n) =>
      UndoStep(n, () async => log.add('-$n'), () async => log.add('+$n'));

  setUp(() {
    h = AppUndo();
    log = [];
  });

  test('undo, redo, and a new action after an undo clears redo', () {
    h..record(step('a'))..record(step('b'));
    h.undo();
    h.redo();
    h.undo();
    expect(log, ['-b', '+b', '-b']);
    expect(h.next!.label, 'b');
    h.record(step('c'));
    expect(h.next, isNull);
    h..undo()..undo()..undo(); // the third has nothing left
    expect(log, ['-b', '+b', '-b', '-c', '-a']);
  });

  test('a group is one step, undone last first', () {
    h.group('both', () => h..record(step('a'))..record(step('b')));
    h.undo();
    expect(log, ['-b', '-a']);
    expect(h.last, isNull);
    h.redo();
    expect(log.sublist(2), ['+a', '+b']);
  });

  test('keeps the last 50', () {
    for (var i = 0; i < 60; i++) {
      h.record(step('$i'));
    }
    for (var i = 0; i < 60; i++) {
      h.undo();
    }
    expect(log.length, 50);
    expect(log.last, '-10');
  });

  test('a message undoes its own step, even after a newer one', () {
    final a = step('a');
    h..record(a)..record(step('b'));
    h..undo(a)..undo(a);
    expect(log, ['-a']);
    expect(h.last!.label, 'b');
  });

  test('an undo that fails says so and is not offered for redo', () async {
    Object? said;
    h.fail = (e, _) => said = e;
    h.record(UndoStep('x', () async => throw const UndoRefused('no'), () async {}));
    h.undo();
    await Future<void>.delayed(Duration.zero);
    expect(said, isA<UndoRefused>());
    expect([h.last, h.next], [null, null]);
  });

  Future<void> press(WidgetTester t, LogicalKeyboardKey key, {bool shift = false}) async {
    await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    if (shift) await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await t.sendKeyEvent(key);
    if (shift) await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  }

  testWidgets('Ctrl+Z, Ctrl+Y and Ctrl+Shift+Z; a text field keeps its own', (t) async {
    HardwareKeyboard.instance.addHandler(h.onKey);
    addTearDown(() => HardwareKeyboard.instance.removeHandler(h.onKey));
    final focus = FocusNode();
    addTearDown(focus.dispose);
    await t.pumpWidget(MaterialApp(home: Scaffold(body: TextField(focusNode: focus))));
    h.record(step('a'));
    await t.sendKeyEvent(LogicalKeyboardKey.keyZ); // no Ctrl
    expect(log, isEmpty);
    await press(t, LogicalKeyboardKey.keyZ);
    await press(t, LogicalKeyboardKey.keyY);
    await press(t, LogicalKeyboardKey.keyZ);
    await press(t, LogicalKeyboardKey.keyZ, shift: true);
    expect(log, ['-a', '+a', '-a', '+a']);
    focus.requestFocus();
    await t.pump();
    await press(t, LogicalKeyboardKey.keyZ);
    expect(log.length, 4);
  });

  testWidgets('the buttons are off when there is nothing for them', (t) async {
    addTearDown(AppUndo.instance.clear);
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: UndoButtons())));
    List<bool> on() => [
          for (final i in [Icons.undo, Icons.redo])
            t.widget<IconButton>(find.widgetWithIcon(IconButton, i)).onPressed != null,
        ];
    expect(on(), [false, false]);
    AppUndo.instance.record(step('a'));
    await t.pump();
    expect(on(), [true, false]);
    await t.tap(find.byIcon(Icons.undo));
    await t.pump();
    expect(on(), [false, true]);
    expect(log, ['-a']);
  });

  test('an undo writes only what the change changed, within the rules', () {
    final before = {'name': 'חלב', 'state': true, 'doneBy': 'wife', 'by': 'wife', 'date': 1, 'priority': 'low'};
    final after = applied(before, {'state': false, 'doneBy': null, 'priority': 'low', 'category': 'Dairy'});
    final back = itemDiff(after, before, 'me');
    // doneBy may only name yourself, so whoever ticked it is not restored.
    expect(back.set, {'state': true, 'doneBy': null});
    expect(back.remove, ['category']);
    final again = itemDiff(before, after, 'me');
    expect(again.set, {'state': false, 'doneBy': null, 'category': 'Dairy'});
    expect(again.remove, isEmpty);
  });
}
