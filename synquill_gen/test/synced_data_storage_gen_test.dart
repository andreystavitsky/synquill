import 'package:synquill_gen/synquill_gen.dart';
import 'package:test/test.dart';

import 'test_utils.dart';

void main() {
  group('synced_data_storage_gen library tests', () {
    test('exported generators produce repository and table code', () {
      final model = ModelInfo(
        className: 'Todo',
        tableName: 'todos',
        // ignore: deprecated_member_use_from_same_package
        endpoint: '/todos',
        importPath: 'package:example/todo.dart',
        fields: [
          FieldInfo(
            name: 'title',
            dartType: MockDartType('String'),
          ),
        ],
      );

      final tableCode = TableGenerator.generateTableClass(model);
      final repositoryCode = RepositoryGenerator.generateRepositoryClass(model);

      expect(tableCode, contains('class TodoTable extends Table'));
      expect(tableCode, contains('TextColumn get title => text()();'));
      expect(repositoryCode, contains('class TodoRepository'));
      expect(
        repositoryCode,
        contains("throw UnimplementedError('No adapters specified for Todo');"),
      );
    });
  });
}
