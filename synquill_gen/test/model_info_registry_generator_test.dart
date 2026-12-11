import 'package:synquill_gen/synquill_gen.dart';
import 'package:test/test.dart';

import 'test_utils.dart';

void main() {
  group('ModelInfoRegistryGenerator custom id JSON keys', () {
    test('registers custom id JSON key metadata', () {
      final code = ModelInfoRegistryGenerator.generateModelInfoRegistry([
        ModelInfo(
          className: 'FavoritePlace',
          tableName: 'favorite_places',
          // ignore: deprecated_member_use_from_same_package
          endpoint: '/favorite_places',
          importPath: 'package:example/favorite_place.dart',
          fields: [
            FieldInfo(name: 'id', dartType: MockDartType('String')),
          ],
          idJsonKey: 'placeId',
        ),
      ]);

      expect(
        code,
        contains(
          'ModelInfoRegistryProvider.registerIdJsonKey('
          "'FavoritePlace', 'placeId');",
        ),
      );
    });

    test('does not register default id JSON key metadata', () {
      final code = ModelInfoRegistryGenerator.generateModelInfoRegistry([
        ModelInfo(
          className: 'User',
          tableName: 'users',
          // ignore: deprecated_member_use_from_same_package
          endpoint: '/users',
          importPath: 'package:example/user.dart',
          fields: [
            FieldInfo(name: 'id', dartType: MockDartType('String')),
          ],
        ),
      ]);

      expect(code, isNot(contains('registerIdJsonKey')));
    });

    test('escapes custom id JSON keys as Dart string literals', () {
      final code = ModelInfoRegistryGenerator.generateModelInfoRegistry([
        ModelInfo(
          className: 'FavoritePlace',
          tableName: 'favorite_places',
          // ignore: deprecated_member_use_from_same_package
          endpoint: '/favorite_places',
          importPath: 'package:example/favorite_place.dart',
          fields: [
            FieldInfo(name: 'id', dartType: MockDartType('String')),
          ],
          idJsonKey: r"place'Id$bad\name",
        ),
      ]);

      expect(
        code,
        contains(
          r"ModelInfoRegistryProvider.registerIdJsonKey('FavoritePlace', 'place\'Id\$bad\\name');",
        ),
      );
    });
  });
}
