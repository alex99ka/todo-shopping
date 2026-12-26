import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:todo_shopping/ui/popup_dialog.dart';

void main() {
  testWidgets('pop-ups from the server\'s sample show one after another', (t) async {
    final sample = parsePopups(File('test/contract/popups.json').readAsStringSync());
    late BuildContext context;
    await t.pumpWidget(MaterialApp(home: Builder(builder: (c) {
      context = c;
      return const Scaffold();
    })));
    showPopups(context, [...sample, (title: '', body: 'С Новым годом!', image: null)]);
    await t.pumpAndSettle();
    expect(find.text('חג שמח'), findsOneWidget);
    expect((t.widget<Image>(find.byType(Image)).image as NetworkImage).url,
        startsWith('https://pi5-home-server-ts.tail4f470e.ts.net/api/v1/popups/'));
    await t.tap(find.byIcon(Icons.close));
    await t.pumpAndSettle();
    expect(find.text('חג שמח'), findsNothing);
    expect(find.text('С Новым годом!'), findsOneWidget);
    expect(find.byType(Image), findsNothing);
    await t.tap(find.byIcon(Icons.close));
    await t.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
  });
}
