// ignore_for_file: deprecated_member_use, depend_on_referenced_packages

import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/dart/element/type.dart';
import 'package:json_annotation/json_annotation.dart';
import 'package:source_gen/source_gen.dart';

import 'package:synquill_gen/src/model_info.dart';

const _jsonSerializableChecker = TypeChecker.typeNamed(
  JsonSerializable,
  inPackage: 'json_annotation',
);

const _freezedChecker = TypeChecker.typeNamedLiterally(
  'Freezed',
  inPackage: 'freezed_annotation',
);

/// Supported primitive and Synquill-native field types (H8 allowlist).
const Set<String> _supportedFieldTypes = {
  'String',
  'int',
  'double',
  'bool',
  'DateTime',
  'Uint8List',
  'SyncStatus',
};

/// Validates that models meet the requirements for code generation
class FieldValidator {
  /// Validates that all models have required methods and supported field types
  static Future<void> validateModelRequirements(
    List<ModelInfo> models,
    Future<ClassElement?> Function(String className) getClassElement,
  ) async {
    for (final model in models) {
      final classElement = await getClassElement(model.className);
      validateSupportedFieldTypes(model, element: classElement);
      if (classElement == null) continue;

      await validateJsonMethods(classElement, model.localOnly);
      validateFromDbConstructor(classElement);
    }
  }

  /// Validates that all model fields use supported Drift/Synquill types (H8).
  static void validateSupportedFieldTypes(
    ModelInfo model, {
    ClassElement? element,
  }) {
    for (final field in model.fields) {
      if (field.isOneToMany) continue;
      if (!isSupportedFieldType(field.dartType)) {
        final typeStr = field.dartType.getDisplayString(withNullability: true);
        throw InvalidGenerationSourceError(
          'Field "${field.name}" in model "${model.className}" has '
          'unsupported type "$typeStr". Supported types are: '
          '${_supportedFieldTypes.join(', ')} (and their nullable variants) '
          'or types with a Drift TypeConverter.',
          element: element,
        );
      }
    }
  }

  /// Returns true if [type] is in the H8 allowlist of supported field types.
  static bool isSupportedFieldType(DartType type) {
    final baseType = type.getDisplayString(withNullability: false);
    return _supportedFieldTypes.contains(baseType);
  }

  /// Validates that the model has required toJson and fromJson methods
  /// For localOnly models, these methods are not required
  static Future<void> validateJsonMethods(
    ClassElement element, [
    bool localOnly = false,
  ]) async {
    final className = element.name;

    // Skip JSON method validation for localOnly models
    if (localOnly) {
      return;
    }

    // Check if model has @JsonSerializable or @Freezed / @freezed annotation
    final hasJsonSerializable =
        _jsonSerializableChecker.hasAnnotationOf(element) ||
            _freezedChecker.hasAnnotationOf(element);

    if (hasJsonSerializable) {
      // For @JsonSerializable / @freezed models, the methods are generated
      return;
    }

    // For plain models, both methods must be manually implemented

    // Check for toJson method on the class or any supertype/mixin
    bool matchesToJson(MethodElement method) =>
        !method.isStatic &&
        !method.isAbstract &&
        method.name == 'toJson' &&
        method.formalParameters.isEmpty &&
        method.returnType.getDisplayString(withNullability: false) ==
            'Map<String, dynamic>';

    final hasOwnToJson = element.methods.any(matchesToJson);
    final hasInheritedToJson = element.allSupertypes.any(
      (supertype) =>
          !supertype.isDartCoreObject &&
          supertype.element.name != 'SynquillDataModel' &&
          supertype.methods.any(matchesToJson),
    );
    final hasToJson = hasOwnToJson || hasInheritedToJson;

    // Check for fromJson method (factory constructor or static method)
    final hasFactoryFromJson = element.constructors.any(
      (constructor) =>
          constructor.isFactory &&
          constructor.name == 'fromJson' &&
          constructor.formalParameters.length == 1 &&
          constructor.formalParameters.first.type.getDisplayString(
                withNullability: false,
              ) ==
              'Map<String, dynamic>',
    );

    final hasStaticFromJson = element.methods.any(
      (method) =>
          method.isStatic &&
          method.name == 'fromJson' &&
          method.formalParameters.length == 1 &&
          method.formalParameters.first.type.getDisplayString(
                withNullability: false,
              ) ==
              'Map<String, dynamic>' &&
          method.returnType.getDisplayString(withNullability: false) ==
              className,
    );

    final hasFromJson = hasFactoryFromJson || hasStaticFromJson;

    if (!hasToJson || !hasFromJson) {
      final missingMethods = <String>[];
      if (!hasToJson) missingMethods.add('toJson()');
      if (!hasFromJson) missingMethods.add('fromJson()');

      throw InvalidGenerationSourceError(
        'Model "$className" annotated with @SynquillRepository '
        'must implement the following methods: '
        '${missingMethods.join(', ')}.\n\n'
        'Either:\n'
        '1. Manually implement these methods:\n'
        '   - Map<String, dynamic> toJson()\n'
        '   - factory $className.fromJson(Map<String, dynamic> json) or\n'
        '   - static $className fromJson(Map<String, dynamic> json)\n\n'
        '2. Or use @JsonSerializable annotation to auto-generate them:\n'
        '   @JsonSerializable()\n'
        '   @SynquillRepository()\n'
        '   class $className extends SynquillDataModel<$className> { ... }\n\n'
        '3. Or use @freezed annotation with JSON serialization support.',
        element: element,
      );
    }
  }

  /// Validates that the model has a fromDb constructor
  static void validateFromDbConstructor(ClassElement element) {
    final className = element.name;

    // Check for fromDb constructor
    final hasFromDbConstructor = element.constructors.any(
      (constructor) => constructor.name == 'fromDb',
    );

    if (!hasFromDbConstructor) {
      throw InvalidGenerationSourceError(
        'Model "$className" annotated with @SynquillRepository '
        'must have a "fromDb" constructor.\n\n'
        'Add a fromDb constructor to your model:\n'
        '  $className.fromDb({required this.id, required this.name, ...});',
        element: element,
      );
    }
  }
}
