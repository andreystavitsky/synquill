import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/dart/element/type.dart';
import 'package:source_gen/source_gen.dart';
import 'package:synquill_gen/src/field_validator.dart';
import 'package:test/test.dart';

import 'test_utils.dart';

void main() {
  group('FieldValidator.validateJsonMethods', () {
    test('skips validation when localOnly is true', () async {
      final element = MockClassElement(name: 'LocalNote');

      await expectLater(
        FieldValidator.validateJsonMethods(element, true),
        completes,
      );
    });

    test('passes when concrete toJson and factory fromJson exist', () async {
      final element = MockClassElement(
        name: 'Task',
        methods: [
          _MockMethodElement(
            name: 'toJson',
            returnType: MockDartType('Map<String, dynamic>'),
          ),
        ],
        constructors: [
          _MockConstructorElement(
            name: 'fromJson',
            isFactory: true,
            formalParameters: [
              _MockFormalParameterElement(
                type: MockDartType('Map<String, dynamic>'),
              ),
            ],
          ),
        ],
      );

      await expectLater(
        FieldValidator.validateJsonMethods(element),
        completes,
      );
    });

    test('passes when concrete toJson and static fromJson exist', () async {
      final element = MockClassElement(
        name: 'Task',
        methods: [
          _MockMethodElement(
            name: 'toJson',
            returnType: MockDartType('Map<String, dynamic>'),
          ),
          _MockMethodElement(
            name: 'fromJson',
            isStatic: true,
            returnType: MockDartType('Task'),
            formalParameters: [
              _MockFormalParameterElement(
                type: MockDartType('Map<String, dynamic>'),
              ),
            ],
          ),
        ],
      );

      await expectLater(
        FieldValidator.validateJsonMethods(element),
        completes,
      );
    });

    test('throws when toJson is missing', () async {
      final element = MockClassElement(
        name: 'Task',
        constructors: [
          _MockConstructorElement(
            name: 'fromJson',
            isFactory: true,
            formalParameters: [
              _MockFormalParameterElement(
                type: MockDartType('Map<String, dynamic>'),
              ),
            ],
          ),
        ],
      );

      await expectLater(
        FieldValidator.validateJsonMethods(element),
        throwsA(isA<InvalidGenerationSourceError>()),
      );
    });

    test('throws when toJson is abstract', () async {
      final element = MockClassElement(
        name: 'AbstractTask',
        methods: [
          _MockMethodElement(
            name: 'toJson',
            isAbstract: true,
            returnType: MockDartType('Map<String, dynamic>'),
          ),
        ],
        constructors: [
          _MockConstructorElement(
            name: 'fromJson',
            isFactory: true,
            formalParameters: [
              _MockFormalParameterElement(
                type: MockDartType('Map<String, dynamic>'),
              ),
            ],
          ),
        ],
      );

      await expectLater(
        FieldValidator.validateJsonMethods(element),
        throwsA(isA<InvalidGenerationSourceError>()),
      );
    });

    test('throws when fromJson is missing', () async {
      final element = MockClassElement(
        name: 'Task',
        methods: [
          _MockMethodElement(
            name: 'toJson',
            returnType: MockDartType('Map<String, dynamic>'),
          ),
        ],
      );

      await expectLater(
        FieldValidator.validateJsonMethods(element),
        throwsA(isA<InvalidGenerationSourceError>()),
      );
    });
  });
}

class _MockMethodElement implements MethodElement {
  _MockMethodElement({
    required this.name,
    required this.returnType,
    this.isStatic = false,
    this.isAbstract = false,
    this.formalParameters = const [],
  });

  @override
  final String name;

  @override
  final DartType returnType;

  @override
  final bool isStatic;

  @override
  final bool isAbstract;

  @override
  final List<FormalParameterElement> formalParameters;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MockConstructorElement implements ConstructorElement {
  _MockConstructorElement({
    required this.name,
    this.isFactory = false,
    this.formalParameters = const [],
  });

  @override
  final String name;

  @override
  final bool isFactory;

  @override
  final List<FormalParameterElement> formalParameters;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MockFormalParameterElement implements FormalParameterElement {
  _MockFormalParameterElement({required this.type});

  @override
  final DartType type;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
