import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/dart/element/nullability_suffix.dart';
import 'package:analyzer/dart/element/type.dart';

/// Shared mock [DartType] for `synquill_gen` unit tests.
class MockDartType implements DartType {
  final String _displayString;

  @override
  final NullabilitySuffix nullabilitySuffix;

  MockDartType(
    this._displayString, {
    this.nullabilitySuffix = NullabilitySuffix.none,
  });

  @override
  String getDisplayString({
    bool withNullability = true,
    bool includePositionalParameterNames = false,
  }) {
    if (withNullability && nullabilitySuffix == NullabilitySuffix.question) {
      return '$_displayString?';
    }
    return _displayString;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Shared mock [Metadata] with no annotations.
class EmptyMetadata implements Metadata {
  @override
  List<ElementAnnotation> get annotations => const [];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Shared mock [ClassElement] for `ModelAnalyzer` and `FieldValidator` tests.
class MockClassElement implements ClassElement {
  MockClassElement({
    required this.name,
    this.fields = const [],
    this.methods = const [],
    this.constructors = const [],
    this.allSupertypes = const [],
  });

  @override
  final String name;

  @override
  String get displayName => name;

  @override
  final List<FieldElement> fields;

  @override
  final List<MethodElement> methods;

  @override
  final List<ConstructorElement> constructors;

  @override
  final List<InterfaceType> allSupertypes;

  @override
  InterfaceType? get supertype => null;

  @override
  List<InterfaceType> get mixins => const [];

  @override
  Metadata get metadata => EmptyMetadata();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Shared mock [FieldElement] for `ModelAnalyzer.extractFields` tests.
class MockFieldElement implements FieldElement {
  MockFieldElement({
    required this.name,
    required this.type,
    this.isStatic = false,
    this.isPublic = true,
    this.isOriginGetterSetter = false,
    this.getter,
    this.setter,
  });

  @override
  final String name;

  @override
  final DartType type;

  @override
  final bool isStatic;

  @override
  final bool isPublic;

  @override
  final bool isOriginGetterSetter;

  @override
  final GetterElement? getter;

  @override
  final SetterElement? setter;

  @override
  Metadata get metadata => EmptyMetadata();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Shared mock [GetterElement] for testing abstract vs concrete getters.
class MockGetterElement implements GetterElement {
  MockGetterElement({required this.isAbstract});

  @override
  final bool isAbstract;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
