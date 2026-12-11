import 'package:synquill_gen/synquill_gen.dart';
import 'package:test/test.dart';

import 'test_utils.dart';

void main() {
  group('PR2b.1 TableGenerator.generateSyncQueueItemsTable (D1)', () {
    test('includes leaseExpiresAt, revision, D1 defaults, and partial unique '
        'indexes without obsolete uniqueKeys', () {
      final code = TableGenerator.generateSyncQueueItemsTable();

      expect(
        code,
        contains(
          'IntColumn get leaseExpiresAt =>\n'
          "      integer().named('lease_expires_at').nullable()();",
        ),
      );
      expect(
        code,
        contains(
          'IntColumn get revision => '
          'integer().withDefault(const Constant(1))();',
        ),
      );
      expect(code, contains("withDefault(const Constant('completed'))"));
      expect(code, contains("withDefault(const Constant('pending'))"));
      expect(
        code,
        contains('CREATE UNIQUE INDEX IF NOT EXISTS idx_sync_queue_active_op'),
      );
      expect(
        code,
        contains(
          'ON sync_queue_items (model_type, model_id, op) '
          "WHERE status != 'dead'",
        ),
      );
      expect(
        code,
        contains('CREATE UNIQUE INDEX IF NOT EXISTS idx_temporary_client_id'),
      );
      expect(
        code,
        contains("WHERE temporary_client_id IS NOT NULL AND status != 'dead'"),
      );
      expect(code, isNot(contains('uniqueKeys')));
      expect(code, isNot(contains("Constant('complete')")));
      expect(code, isNot(contains("Constant('synced')")));
    });
  });

  group('PR2b.3 DatabaseGenerator', () {
    test('generates onBeforeOpen, beforeOpen with migrateInternalTables, '
        'indexStatements, and onUpgrade warning', () {
      final project = ModelInfo(
        className: 'Project',
        tableName: 'projects',
        importPath: 'package:example/project.dart',
        fields: [FieldInfo(name: 'id', dartType: MockDartType('String'))],
        relations: const [
          RelationInfo(
            relationType: RelationType.oneToMany,
            targetType: 'Task',
            mappedBy: 'projectId',
          ),
        ],
      );
      final task = ModelInfo(
        className: 'Task',
        tableName: 'tasks',
        importPath: 'package:example/task.dart',
        fields: [
          FieldInfo(name: 'id', dartType: MockDartType('String')),
          FieldInfo(name: 'projectId', dartType: MockDartType('String')),
        ],
      );

      final code = DatabaseGenerator.generateDatabaseClassFromVersion([
        project,
        task,
      ], 2);

      expect(code, contains('int get schemaVersion => 2;'));
      expect(
        code,
        contains('Future<void> Function(OpeningDetails)? onBeforeOpen,'),
      );
      expect(code, contains('await SynquillMigrations.migrateInternalTables('));
      expect(
        code,
        contains('CREATE INDEX IF NOT EXISTS "idx_tasks_projectId"'),
      );
      expect(
        code.indexOf('SynquillMigrations.migrateInternalTables'),
        lessThan(code.indexOf('_onBeforeOpen!(details)')),
      );
      expect(code, contains('without an onCustomMigration callback'));
      expect(code, contains('userDefinedTables'));
      expect(code, contains('userDefinedDaos'));
    });
  });
}
