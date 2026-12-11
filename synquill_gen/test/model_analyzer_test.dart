import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/dart/element/type.dart';
import 'package:source_gen/source_gen.dart';
import 'package:test/test.dart';
import 'package:synquill_gen/synquill_gen.dart';

import 'test_utils.dart';

void main() {
  group('ModelAnalyzer relation field validation', () {
    test('should automatically index ManyToOne fields', () {
      final classElement = _MockClassElement(
        name: 'Product',
        fields: [
          _MockFieldElement(
            name: 'categoryId',
            type: MockDartType('String'),
          ),
        ],
      );
      final relations = [
        const RelationInfo(
          targetType: 'Category',
          relationType: RelationType.manyToOne,
          foreignKeyColumn: 'categoryId',
        ),
      ];

      final extracted = ModelAnalyzer.extractFields(classElement, relations);
      expect(extracted, hasLength(1));

      final manyToOneField = extracted.single;
      expect(manyToOneField.name, 'categoryId');
      expect(manyToOneField.isIndexed, isTrue);
      expect(manyToOneField.isManyToOne, isTrue);
      expect(manyToOneField.relationTarget, 'Category');
      expect(manyToOneField.foreignKeyColumn, 'categoryId');
      expect(manyToOneField.indexName, isNull);
      expect(manyToOneField.isUniqueIndex, isFalse);
    });

    test('should not index non-foreign-key fields for OneToMany relations', () {
      final classElement = _MockClassElement(
        name: 'Category',
        fields: [
          _MockFieldElement(
            name: 'title',
            type: MockDartType('String'),
          ),
        ],
      );
      final relations = [
        const RelationInfo(
          targetType: 'Product',
          relationType: RelationType.oneToMany,
          mappedBy: 'categoryId',
        ),
      ];

      final extracted = ModelAnalyzer.extractFields(classElement, relations);
      expect(extracted, hasLength(1));

      final field = extracted.single;
      expect(field.name, 'title');
      expect(field.isIndexed, isFalse);
      expect(field.isManyToOne, isFalse);
      expect(field.isOneToMany, isFalse);
    });
  });

  group('ModelAnalyzer custom id JSON key validation', () {
    test('extracts custom id JSON key from id field', () {
      expect(
        ModelAnalyzer.validateIdJsonKeyCandidates(
          'FavoritePlace',
          const {'id': 'placeId'},
        ),
        'placeId',
      );
    });

    test('defaults id JSON key to id', () {
      expect(
        ModelAnalyzer.validateIdJsonKeyCandidates(
          'FavoritePlace',
          const {},
        ),
        'id',
      );
    });

    test('infers id JSON key from JsonKey name on id field', () {
      expect(
        ModelAnalyzer.validateIdJsonKeyCandidates(
          'FavoritePlace',
          const {},
          inferredJsonKeyCandidates: const {'id': 'placeId'},
        ),
        'placeId',
      );
    });

    test('prefers SynquillIdKey over inferred JsonKey name', () {
      expect(
        ModelAnalyzer.validateIdJsonKeyCandidates(
          'FavoritePlace',
          const {'id': 'apiPlaceId'},
          inferredJsonKeyCandidates: const {'id': 'placeId'},
        ),
        'apiPlaceId',
      );
    });

    test('ignores JsonKey name on non-id fields', () {
      expect(
        ModelAnalyzer.validateIdJsonKeyCandidates(
          'FavoritePlace',
          const {},
          inferredJsonKeyCandidates: const {'title': 'placeTitle'},
        ),
        'id',
      );
    });

    test('rejects custom id key on non-id fields', () {
      expect(
        () => ModelAnalyzer.validateIdJsonKeyCandidates(
          'FavoritePlace',
          const {'externalId': 'placeId'},
        ),
        throwsA(isA<InvalidGenerationSourceError>()),
      );
    });

    test('rejects duplicate custom id key annotations', () {
      expect(
        () => ModelAnalyzer.validateIdJsonKeyCandidates(
          'FavoritePlace',
          const {
            'id': 'placeId',
            'externalId': 'externalPlaceId',
          },
        ),
        throwsA(isA<InvalidGenerationSourceError>()),
      );
    });

    test('rejects empty custom id key', () {
      expect(
        () => ModelAnalyzer.validateIdJsonKeyCandidates(
          'FavoritePlace',
          const {'id': ''},
        ),
        throwsA(isA<InvalidGenerationSourceError>()),
      );
    });

    test('rejects empty inferred JsonKey name on id field', () {
      expect(
        () => ModelAnalyzer.validateIdJsonKeyCandidates(
          'FavoritePlace',
          const {},
          inferredJsonKeyCandidates: const {'id': ''},
        ),
        throwsA(isA<InvalidGenerationSourceError>()),
      );
    });
  });
}

// Mock analyzer elements for testing ModelAnalyzer.extractFields
class _MockClassElement implements ClassElement {
  _MockClassElement({
    required this.name,
    required this.fields,
  });

  @override
  final String name;

  @override
  final List<FieldElement> fields;

  @override
  InterfaceType? get supertype => null;

  @override
  List<InterfaceType> get mixins => const [];

  @override
  Metadata get metadata => _EmptyMetadata();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MockFieldElement implements FieldElement {
  _MockFieldElement({
    required this.name,
    required this.type,
  });

  @override
  final String name;

  @override
  final DartType type;

  @override
  bool get isStatic => false;

  @override
  bool get isPublic => true;

  @override
  bool get isOriginGetterSetter => false;

  @override
  Metadata get metadata => _EmptyMetadata();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _EmptyMetadata implements Metadata {
  @override
  List<ElementAnnotation> get annotations => const [];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
