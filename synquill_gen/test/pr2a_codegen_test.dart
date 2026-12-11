import 'package:analyzer/dart/element/nullability_suffix.dart';
import 'package:source_gen/source_gen.dart';
import 'package:synquill_gen/synquill_gen.dart';
import 'package:test/test.dart';

import 'test_utils.dart';

void main() {
  group('PR2a DaoGenerator', () {
    final model = ModelInfo(
      className: 'Document',
      tableName: 'documents',
      importPath: 'package:example/document.dart',
      fields: [
        FieldInfo(name: 'id', dartType: MockDartType('String')),
        FieldInfo(name: 'title', dartType: MockDartType('String')),
        FieldInfo(name: 'payload', dartType: MockDartType('Uint8List')),
        FieldInfo(
          name: 'createdAt',
          dartType: MockDartType(
            'DateTime',
            nullabilitySuffix: NullabilitySuffix.question,
          ),
        ),
      ],
    );

    test('generates QueryNormalizer, offset-only limit, LIKE escape, and '
        'ArgumentError for unsupported operator/type pairs', () {
      final allCode = DaoGenerator.generateAllDaoCode([model]);

      expect(allCode, contains('QueryNormalizer.normalize(queryParams)'));
      expect(allCode, contains('if (normalized.isUnsatisfiable)'));
      expect(allCode, contains('query.limit(-1, offset: offset);'));
      expect(allCode, contains('String _escapeLike(String value)'));
      expect(allCode, contains("escapeChar: r'\\'"));
      expect(allCode, contains("if (fieldType == 'Uint8List')"));
      expect(allCode, contains('throw ArgumentError('));
      expect(allCode, contains('column.isNull()'));
      expect(allCode, contains('column.isNotNull()'));
      expect(allCode, contains("if (fieldType == 'SyncStatus')"));
      expect(allCode, contains("case 'SyncStatus':"));
    });

    test(
      'generates typed notExistsQuery in tryGetAllWithoutPendingSyncOps',
      () {
        final daoCode = DaoGenerator.generateDaoClass(model);

        expect(
          daoCode,
          contains('Future<List<Document>>? tryGetAllWithoutPendingSyncOps'),
        );
        expect(daoCode, contains('notExistsQuery(pendingSubquery)'));
        expect(daoCode, contains('attachedDatabase.syncQueueItems'));
        expect(daoCode, isNot(contains('CustomExpression')));
      },
    );

    test(
      'generates Dart fallback for > 500 excluded IDs in getAllExcludingIds',
      () {
        final daoCode = DaoGenerator.generateDaoClass(model);

        expect(daoCode, contains('if (excludedIds.length <= 500)'));
        expect(daoCode, contains('applyPagination: false'));
        expect(daoCode, contains('!excludedIds.contains(item.id)'));
      },
    );

    test('uses Value.absentIfNull for createdAt in saveModel', () {
      final daoCode = DaoGenerator.generateDaoClass(model);

      expect(
        daoCode,
        contains('createdAt: Value.absentIfNull(model.createdAt)'),
      );
    });
  });

  group('PR2a TableGenerator', () {
    test('generates BlobColumn for Uint8List, withDefault on createdAt, and '
        'escaped @Indexed name', () {
      final model = ModelInfo(
        className: 'Asset',
        tableName: 'assets',
        importPath: 'package:example/asset.dart',
        fields: [
          FieldInfo(name: 'id', dartType: MockDartType('String')),
          FieldInfo(name: 'bytes', dartType: MockDartType('Uint8List')),
          FieldInfo(
            name: 'tag',
            dartType: MockDartType('String'),
            isIndexed: true,
            indexName: "idx_asset's_tag",
          ),
          FieldInfo(
            name: 'createdAt',
            dartType: MockDartType(
              'DateTime',
              nullabilitySuffix: NullabilitySuffix.question,
            ),
          ),
        ],
      );

      final tableCode = TableGenerator.generateTableClass(model);

      expect(tableCode, contains('BlobColumn get bytes => blob()();'));
      expect(
        tableCode,
        contains(
          'DateTimeColumn get createdAt => '
          'dateTime().nullable().withDefault(currentDateAndTime)();',
        ),
      );
      expect(tableCode, contains(r"@TableIndex(name: 'idx_asset\'s_tag'"));
    });

    test('generates CREATE INDEX IF NOT EXISTS statements for mappedBy and '
        'createdAt (H7)', () {
      final parent = ModelInfo(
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
      final child = ModelInfo(
        className: 'Task',
        tableName: 'tasks',
        importPath: 'package:example/task.dart',
        fields: [
          FieldInfo(name: 'id', dartType: MockDartType('String')),
          FieldInfo(name: 'projectId', dartType: MockDartType('String')),
        ],
      );

      final statements = TableGenerator.generateIndexStatements([
        parent,
        child,
      ]);

      expect(
        statements,
        contains(
          'CREATE INDEX IF NOT EXISTS "idx_projects_created_at" '
          'ON "projects" ("created_at")',
        ),
      );
      expect(
        statements,
        contains(
          'CREATE INDEX IF NOT EXISTS "idx_tasks_projectId" '
          'ON "tasks" ("project_id")',
        ),
      );
    });
  });

  group('PR2a ModelAnalyzer & FieldValidator & ModelInfoRegistryGenerator', () {
    test(
      'skips concrete computed getters but keeps abstract @freezed getters',
      () {
        final cls = MockClassElement(
          name: 'Item',
          fields: [
            MockFieldElement(name: 'id', type: MockDartType('String')),
            MockFieldElement(
              name: 'freezedTitle',
              type: MockDartType('String'),
              isOriginGetterSetter: true,
              getter: MockGetterElement(isAbstract: true),
            ),
            MockFieldElement(
              name: 'computedLabel',
              type: MockDartType('String'),
              isOriginGetterSetter: true,
              getter: MockGetterElement(isAbstract: false),
            ),
          ],
        );

        final extracted = ModelAnalyzer.extractFields(cls);
        final names = extracted.map((f) => f.name).toList();

        expect(names, containsAll(['id', 'freezedTitle']));
        expect(names, isNot(contains('computedLabel')));
      },
    );

    test('validates ManyToOne default foreignKeyColumn and String/String? type '
        '(D6b)', () {
      expect(ModelAnalyzer.defaultForeignKeyColumn('Category'), 'categoryId');

      final category = ModelInfo(
        className: 'Category',
        tableName: 'categories',
        importPath: 'package:example/category.dart',
        fields: [FieldInfo(name: 'id', dartType: MockDartType('String'))],
      );
      final invalidProduct = ModelInfo(
        className: 'Product',
        tableName: 'products',
        importPath: 'package:example/product.dart',
        fields: [
          FieldInfo(name: 'id', dartType: MockDartType('String')),
          FieldInfo(name: 'categoryId', dartType: MockDartType('int')),
        ],
        relations: const [
          RelationInfo(
            relationType: RelationType.manyToOne,
            targetType: 'Category',
          ),
        ],
      );

      expect(
        () => ModelAnalyzer.validateRelations([category, invalidProduct]),
        throwsA(isA<InvalidGenerationSourceError>()),
      );
    });

    test('registers unidirectional @OneToMany in ModelInfoRegistryGenerator '
        'with sourceModelType and jsonKey', () {
      final parent = ModelInfo(
        className: 'Author',
        tableName: 'authors',
        importPath: 'package:example/author.dart',
        fields: [FieldInfo(name: 'id', dartType: MockDartType('String'))],
        relations: const [
          RelationInfo(
            relationType: RelationType.oneToMany,
            targetType: 'Book',
            mappedBy: 'authorId',
          ),
        ],
      );
      final child = ModelInfo(
        className: 'Book',
        tableName: 'books',
        importPath: 'package:example/book.dart',
        fields: [
          FieldInfo(name: 'id', dartType: MockDartType('String')),
          FieldInfo(
            name: 'authorId',
            dartType: MockDartType('String'),
            jsonKey: 'author_id',
          ),
        ],
      );

      final code = ModelInfoRegistryGenerator.generateModelInfoRegistry([
        parent,
        child,
      ]);

      expect(code, contains("fieldName: 'authorId'"));
      expect(code, contains("targetType: 'Author'"));
      expect(code, contains("sourceTable: 'books'"));
      expect(code, contains("sourceModelType: 'Book'"));
      expect(code, contains("jsonKey: 'author_id'"));
    });

    test('FieldValidator enforces H8 supported field types allowlist', () {
      final validModel = ModelInfo(
        className: 'Valid',
        tableName: 'valids',
        importPath: 'package:example/valid.dart',
        fields: [
          FieldInfo(name: 'a', dartType: MockDartType('String')),
          FieldInfo(name: 'b', dartType: MockDartType('int')),
          FieldInfo(name: 'c', dartType: MockDartType('double')),
          FieldInfo(name: 'd', dartType: MockDartType('bool')),
          FieldInfo(name: 'e', dartType: MockDartType('DateTime')),
          FieldInfo(name: 'f', dartType: MockDartType('Uint8List')),
          FieldInfo(name: 'g', dartType: MockDartType('SyncStatus')),
        ],
      );
      expect(
        () => FieldValidator.validateSupportedFieldTypes(validModel),
        returnsNormally,
      );

      final invalidModel = ModelInfo(
        className: 'Invalid',
        tableName: 'invalids',
        importPath: 'package:example/invalid.dart',
        fields: [
          FieldInfo(
            name: 'meta',
            dartType: MockDartType('Map<String, dynamic>'),
          ),
        ],
      );
      expect(
        () => FieldValidator.validateSupportedFieldTypes(invalidModel),
        throwsA(isA<InvalidGenerationSourceError>()),
      );
    });
  });

  group('PR2a ModelExtensionGenerator & AdapterInfo', () {
    test('disambiguates colliding relation methods with By<FkField>', () {
      final user = ModelInfo(
        className: 'User',
        tableName: 'users',
        importPath: 'package:example/user.dart',
        fields: [FieldInfo(name: 'id', dartType: MockDartType('String'))],
      );
      final message = ModelInfo(
        className: 'Message',
        tableName: 'messages',
        importPath: 'package:example/message.dart',
        fields: [
          FieldInfo(name: 'id', dartType: MockDartType('String')),
          FieldInfo(name: 'senderId', dartType: MockDartType('String')),
          FieldInfo(name: 'receiverId', dartType: MockDartType('String')),
        ],
        relations: const [
          RelationInfo(
            relationType: RelationType.manyToOne,
            targetType: 'User',
            foreignKeyColumn: 'senderId',
          ),
          RelationInfo(
            relationType: RelationType.manyToOne,
            targetType: 'User',
            foreignKeyColumn: 'receiverId',
          ),
        ],
      );

      final code = ModelExtensionGenerator.generateModelExtensions(message, [
        user,
        message,
      ]);

      expect(code, contains('loadUserBySenderId'));
      expect(code, contains('watchUserBySenderId'));
      expect(code, contains('loadUserByReceiverId'));
      expect(code, contains('watchUserByReceiverId'));
      expect(
        code.indexOf('.distinct()'),
        lessThan(code.indexOf('.switchMap(')),
      );
    });

    test(
      'generates pure replaceIdEverywhere and UnsupportedError for localOnly',
      () {
        final syncedModel = ModelInfo(
          className: 'Note',
          tableName: 'notes',
          importPath: 'package:example/note.dart',
          fields: [FieldInfo(name: 'id', dartType: MockDartType('String'))],
        );
        final localModel = ModelInfo(
          className: 'Draft',
          tableName: 'drafts',
          importPath: 'package:example/draft.dart',
          localOnly: true,
          fields: [FieldInfo(name: 'id', dartType: MockDartType('String'))],
        );

        final syncedCode = ModelExtensionGenerator.generateModelExtensions(
          syncedModel,
          [syncedModel],
        );
        expect(
          syncedCode,
          contains('final json = Map<String, dynamic>.from(toJson());'),
        );
        expect(syncedCode, contains('return Note.fromJson(json);'));

        final localCode = ModelExtensionGenerator.generateModelExtensions(
          localModel,
          [localModel],
        );
        expect(localCode, contains('throw UnsupportedError('));
      },
    );

    test('AdapterInfo equality and hashCode include isGeneric', () {
      final a = AdapterInfo(
        adapterName: 'MyAdapter',
        importPath: 'package:example/adapter.dart',
        dartType: MockDartType('MyAdapter'),
        isGeneric: true,
      );
      final b = AdapterInfo(
        adapterName: 'MyAdapter',
        importPath: 'package:example/adapter.dart',
        dartType: MockDartType('MyAdapter'),
        isGeneric: false,
      );

      expect(a, isNot(equals(b)));
    });
  });
}
