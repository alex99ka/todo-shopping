import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:todo_shopping/lists/links.dart';
import 'package:todo_shopping/lists/logic.dart';

/// The recipe server's `/import#` sample (its tests/test_contract.py writes it
/// from the real route). test/contract/import.json is a copy so CI runs without
/// the recipe repo; next to it on this PC the copy must still match.
const _server = '../recipe-book/recipe-server/server/tests/contract/import.json';

void main() {
  final sample = File('test/contract/import.json').readAsStringSync();

  test('the copy matches the server sample', () {
    final f = File(_server);
    if (!f.existsSync()) return markTestSkipped('recipe repo not next to this one');
    expect(jsonDecode(sample), jsonDecode(f.readAsStringSync()),
        reason: 'the server changed its /import# payload: copy it here and check import_screen.dart');
  });

  for (final (how, fragment) in [
    ('percent-encoded (web, as the server sends it)', Uri.encodeComponent(sample)),
    ('already decoded (Android)', sample),
  ]) {
    test('the sample parses as an import link, $how', () {
      final link = AppLink.parse('https://alex-todo-shopping.web.app/import#$fragment');
      expect(link, isA<ImportLink>());
      final data = jsonDecode((link! as ImportLink).json) as Map<String, dynamic>;
      expect(data['recipe'], isA<String>());
      final items = data['items'] as List;
      expect(items, isNotEmpty);
      for (final i in items.cast<Map<String, dynamic>>()) {
        expect(i['name'], isA<String>());
        expect(i['quantity'], isA<String>());
        expect(categories, contains(i['category']));
      }
    });
  }
}
