import 'package:flutter_test/flutter_test.dart';
import 'package:todo_shopping/lists/links.dart';
import 'package:todo_shopping/lists/repo.dart';

void main() {
  test('joined lines name the latest recipe that has one, with its link', () {
    Item i(int date, [String? recipe, String? url]) =>
        Item('$date', {'date': date, 'recipe': ?recipe, 'recipeUrl': ?url});
    final r = newestRecipe([i(1, 'מרק', 'https://alex-recipe-book.web.app/recipe/a'), i(3, 'פשטידה'), i(2, 'סלט')]);
    expect(r?.recipe, 'פשטידה');
    expect(r?.recipeUrl, '', reason: 'the older recipe\'s link must not stay on the newer one');
    expect(newestRecipe([i(1, 'מרק'), i(3)])?.recipe, 'מרק', reason: 'a line typed by hand has none');
    expect(newestRecipe([i(1), i(2)]), isNull);
  });

  test('only the recipe book\'s recipe pages may be linked', () {
    expect(recipeLink.hasMatch('https://alex-recipe-book.web.app/recipe/0f3c2a9e-1b2c-4d5e-8f90-123456789abc'), isTrue);
    for (final bad in [
      'http://alex-recipe-book.web.app/recipe/x',
      'https://alex-recipe-book.web.app.evil.com/recipe/x',
      'https://alex-recipe-book.web.app/recipe/x/../../y',
      'https://alex-recipe-book.web.app/recipe/',
      'javascript:alert(1)',
    ]) {
      expect(recipeLink.hasMatch(bad), isFalse, reason: bad);
    }
  });
}
