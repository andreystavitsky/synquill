// ignore_for_file: deprecated_member_use, depend_on_referenced_packages

import 'package:analyzer/dart/constant/value.dart';
import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/dart/element/type.dart';
import 'package:build/build.dart';
import 'package:glob/glob.dart';
import 'package:json_annotation/json_annotation.dart';
import 'package:source_gen/source_gen.dart';
import 'package:synquill_utils/synquill_utils.dart';

import 'package:synquill_gen/src/model_info.dart';
import 'package:synquill_gen/src/adapter_info.dart';

// TypeCheckers for relation annotations
const _oneToManyChecker = TypeChecker.fromUrl(
  'package:synquill_utils/src/annotations.dart#OneToMany',
);
const _manyToOneChecker = TypeChecker.fromUrl(
  'package:synquill_utils/src/annotations.dart#ManyToOne',
);
const _indexedChecker = TypeChecker.fromUrl(
  'package:synquill_utils/src/annotations.dart#Indexed',
);
const _synquillIdKeyChecker = TypeChecker.fromUrl(
  'package:synquill_utils/src/annotations.dart#SynquillIdKey',
);
const _synquillRepositoryChecker = TypeChecker.fromUrl(
  'package:synquill_utils/src/annotations.dart#SynquillRepository',
);
const _jsonKeyChecker = TypeChecker.typeNamed(
  JsonKey,
  inPackage: 'json_annotation',
);
const _jsonSerializableChecker = TypeChecker.typeNamed(
  JsonSerializable,
  inPackage: 'json_annotation',
);

/// Analyzes Dart source files to extract model information
class ModelAnalyzer {
  /// Finds all models with @SynquillRepository annotation in the project
  static Future<List<ModelInfo>> findAnnotatedModels(
    BuildStep buildStep,
  ) async {
    // Find all Dart files in lib/
    final dartFiles = <AssetId>[];
    await for (final input in buildStep.findAssets(Glob('lib/**.dart'))) {
      dartFiles.add(input);
    }

    // Collect all models with @SynquillRepository annotation
    final annotatedModels = <ModelInfo>[];

    for (final asset in dartFiles) {
      // Skip our own generated outputs
      if (asset.path == 'lib/synquill.generated.dart' ||
          asset.path.startsWith('lib/generated/')) {
        continue;
      }

      // Skip part files - they can't be processed as libraries
      if (!await buildStep.resolver.isLibrary(asset)) {
        continue;
      }

      final library = await buildStep.resolver.libraryFor(asset);

      for (final element in library.children) {
        if (element is ClassElement) {
          final annotation = _synquillRepositoryChecker.firstAnnotationOf(
            element,
          );

          if (annotation != null) {
            final reader = ConstantReader(annotation);
            final tableName = reader.peek('tableName')?.stringValue ??
                PluralizationUtils.toSnakeCasePlural(element.displayName);

            // Extract adapter information with import paths
            final adapters = await _extractAdapterInfo(
              reader.peek('adapters')?.listValue ?? [],
              buildStep,
            );

            // Extract class-level relations from relations field
            final rawRelations = _extractClassLevelRelations(
              reader.peek('relations')?.listValue ?? [],
              sourceModelType: element.displayName,
            );

            // Extract localOnly parameter
            final localOnly = reader.peek('localOnly')?.boolValue ?? false;

            // Extract idGeneration parameter safely
            final idGenerationConstant = reader.peek('idGeneration');
            String idGeneration = 'client';

            if (idGenerationConstant != null && !idGenerationConstant.isNull) {
              final enumObj = idGenerationConstant.objectValue;
              final enumValue = enumObj.getField('_name')?.toStringValue() ??
                  enumObj.variable?.name;
              if (enumValue == 'server') {
                idGeneration = 'server';
              }
            }

            final fields = extractFields(element, rawRelations);
            final fieldJsonKeys = {
              for (final f in fields) f.name: f.jsonKey ?? f.name,
            };
            final relations = rawRelations.map((r) {
              if (r.relationType == RelationType.manyToOne &&
                  r.foreignKeyColumn != null) {
                return RelationInfo(
                  relationType: r.relationType,
                  targetType: r.targetType,
                  mappedBy: r.mappedBy,
                  foreignKeyColumn: r.foreignKeyColumn,
                  cascadeDelete: r.cascadeDelete,
                  sourceModelType: element.displayName,
                  jsonKey: fieldJsonKeys[r.foreignKeyColumn] ??
                      r.foreignKeyColumn,
                );
              }
              return r;
            }).toList();
            final idJsonKey = extractIdJsonKey(element);

            annotatedModels.add(
              ModelInfo(
                className: element.displayName,
                importPath: asset.uri.toString(),
                tableName: tableName,
                fields: fields,
                adapters: adapters,
                relations: relations,
                localOnly: localOnly,
                idGeneration: idGeneration,
                idJsonKey: idJsonKey,
              ),
            );
          }
        }
      }
    }

    // Detect duplicates based on className
    final uniqueModels = <String, ModelInfo>{};
    for (final model in annotatedModels) {
      if (uniqueModels.containsKey(model.className)) {
        throw InvalidGenerationSourceError(
          'Duplicate @SynquillRepository model class name '
          '"${model.className}" found in "${model.importPath}" and '
          '"${uniqueModels[model.className]!.importPath}".',
        );
      }
      uniqueModels[model.className] = model;
    }

    final models = uniqueModels.values.toList()
      ..sort((a, b) => a.className.compareTo(b.className));

    // Validate relations
    _validateRelations(models);

    return models;
  }

  /// Collect all fields from a class including inherited fields
  static List<FieldElement> _collectAllFields(ClassElement element) {
    final allFields = <String, FieldElement>{};

    // Traverse up the inheritance hierarchy
    _traverseInheritance(element, allFields);

    return allFields.values.toList();
  }

  /// Recursively traverse the inheritance hierarchy to collect fields
  static void _traverseInheritance(
    ClassElement element,
    Map<String, FieldElement> allFields,
  ) {
    // Add fields from the current class
    for (final field in element.fields) {
      // Only add if we haven't seen this field name before
      // (child overrides parent)
      final fieldName = field.name;
      if (fieldName != null && !allFields.containsKey(fieldName)) {
        allFields[fieldName] = field;
      }
    }

    // Traverse superclass if it exists and is not Object
    final superclass = element.supertype;
    if (superclass != null && !superclass.isDartCoreObject) {
      final superElement = superclass.element;
      if (superElement is ClassElement) {
        _traverseInheritance(superElement, allFields);
      }
    }

    // Also traverse mixins
    for (final mixin in element.mixins) {
      final mixinElement = mixin.element;
      if (mixinElement is ClassElement) {
        _traverseInheritance(mixinElement, allFields);
      } else {
        // Handle MixinElement separately
        _traverseMixinFields(mixinElement, allFields);
      }
    }
  }

  /// Handle fields from mixins (which are InterfaceElements)
  static void _traverseMixinFields(
    InterfaceElement element,
    Map<String, FieldElement> allFields,
  ) {
    // Add fields from the mixin
    for (final field in element.fields) {
      // Only add if we haven't seen this field name before
      final fieldName = field.name;
      if (fieldName != null && !allFields.containsKey(fieldName)) {
        allFields[fieldName] = field;
      }
    }

    // Traverse mixin's superclass constraints if it has any
    if (element is MixinElement) {
      for (final constraint in element.superclassConstraints) {
        if (!constraint.isDartCoreObject) {
          final constraintElement = constraint.element;
          if (constraintElement is ClassElement) {
            _traverseInheritance(constraintElement, allFields);
          }
        }
      }
    }
  }

  /// Extract fields from a class element
  static List<FieldInfo> extractFields(
    ClassElement element, [
    List<RelationInfo>? classLevelRelations,
  ]) {
    final fields = <FieldInfo>[];

    // Collect all fields including inherited ones
    final allFields = _collectAllFields(element);

    // Build a map of foreign key fields from class-level ManyToOne relations
    final foreignKeyFields = <String, RelationInfo>{};
    if (classLevelRelations != null) {
      for (final relation in classLevelRelations) {
        if (relation.relationType == RelationType.manyToOne) {
          final foreignKeyColumn = relation.foreignKeyColumn;
          if (foreignKeyColumn != null) {
            foreignKeyFields[foreignKeyColumn] = relation;
          }
        }
      }
    }

    // Determine class-level @JsonSerializable(fieldRename: ...) if present
    final fieldRename = _extractFieldRename(element);

    // Analyze all public, non-static fields
    for (final field in allFields) {
      final fieldName = field.name;
      if (fieldName == null) {
        continue;
      }

      if (!field.isStatic &&
          field.isPublic &&
          fieldName != 'hashCode' &&
          fieldName != 'runtimeType') {
        // Skip internal fields that start with $ (like $repository getter)
        if (fieldName.startsWith('\$')) {
          continue;
        }

        // Skip computed non-abstract getter-only properties (keep @freezed
        // abstract getters, H9)
        if (field.isOriginGetterSetter &&
            field.setter == null &&
            !(field.getter?.isAbstract ?? false)) {
          continue;
        }

        // Respect @JsonKey(ignore: true) and
        // @JsonKey(includeFromJson: false, includeToJson: false)
        final jsonKeyAnnotation = _jsonKeyChecker.firstAnnotationOf(field);
        String? jsonKey;
        if (jsonKeyAnnotation != null) {
          final jsonKeyReader = ConstantReader(jsonKeyAnnotation);
          final isIgnored = jsonKeyReader.peek('ignore')?.boolValue ?? false;
          final includeFromJson =
              jsonKeyReader.peek('includeFromJson')?.boolValue;
          final includeToJson = jsonKeyReader.peek('includeToJson')?.boolValue;
          if (isIgnored ||
              (includeFromJson == false && includeToJson == false)) {
            continue;
          }
          jsonKey = jsonKeyReader.peek('name')?.stringValue;
        }
        jsonKey ??= _applyFieldRename(fieldName, fieldRename);

        // Check for relation annotations (deprecated field-level annotations)
        final oneToManyAnnotation = _oneToManyChecker.firstAnnotationOf(field);
        final manyToOneAnnotation = _manyToOneChecker.firstAnnotationOf(field);
        final indexedAnnotation = _indexedChecker.firstAnnotationOf(field);

        bool isManyToOne = false;
        String? foreignKeyColumn;
        String? relationTarget;
        bool isIndexed = false;
        String? indexName;
        bool isUniqueIndex = false;

        // Check if this field is a foreign key field from class-level relations
        final relationInfo = foreignKeyFields[fieldName];
        if (relationInfo != null) {
          isManyToOne = true;
          relationTarget = relationInfo.targetType;
          foreignKeyColumn = field.name;
        }

        // Check for field-level relation annotations -
        // these should cause an error
        if (oneToManyAnnotation != null) {
          throw InvalidGenerationSourceError(
            'Field "${field.name}" in class "${element.name}" has @OneToMany '
            'annotation. Field-level relation annotations are not allowed.\n\n'
            'Use class-level relations instead in @SynquillRepository:\n\n'
            '@SynquillRepository(\n'
            '  relations: [\n'
            '    OneToMany(target: TargetModel, mappedBy: "fieldName"),\n'
            '  ],\n'
            ')\n'
            'class ${element.name} extends '
            'SynquillDataModel<${element.name}> {\n'
            '  // ... your model fields\n'
            '}',
            element: element,
          );
        } else if (manyToOneAnnotation != null) {
          throw InvalidGenerationSourceError(
            'Field "${field.name}" in class "${element.name}" has @ManyToOne '
            'annotation. Field-level relation annotations are not allowed.\n\n'
            'Use class-level relations instead in @SynquillRepository:\n\n'
            '@SynquillRepository(\n'
            '  relations: [\n'
            '    ManyToOne(target: TargetModel, '
            'foreignKeyColumn: "${field.name}"),\n'
            '  ],\n'
            ')\n'
            'class ${element.name} extends '
            'SynquillDataModel<${element.name}> {\n'
            '  final ${field.type.getDisplayString(withNullability: true)} '
            '${field.name};\n'
            '  // ... your other model fields\n'
            '}',
            element: element,
          );
        }

        // Check for @Indexed annotation on relation fields - this should
        // cause an error
        if (indexedAnnotation != null && (isManyToOne)) {
          throw InvalidGenerationSourceError(
            'Field "${field.name}" in class "${element.name}" is a foreign key '
            'or relation field and cannot have @Indexed annotation. Foreign '
            'key fields are automatically indexed for optimal query '
            'performance.',
            element: field,
          );
        }

        if (indexedAnnotation != null) {
          isIndexed = true;
          final reader = ConstantReader(indexedAnnotation);
          indexName = reader.peek('name')?.stringValue;
          isUniqueIndex = reader.peek('unique')?.boolValue ?? false;
        }

        // Automatically index foreign key fields for better query performance
        if (isManyToOne) {
          isIndexed = true;
          // Use default index naming for auto-indexed foreign key fields
          indexName = null;
          isUniqueIndex = false;
        }

        fields.add(
          FieldInfo(
            name: fieldName,
            dartType: field.type,
            isOneToMany: false,
            isManyToOne: isManyToOne,
            foreignKeyColumn: foreignKeyColumn,
            relationTarget: relationTarget,
            isIndexed: isIndexed,
            indexName: indexName,
            isUniqueIndex: isUniqueIndex,
            jsonKey: jsonKey,
          ),
        );
      }
    }

    return fields;
  }

  /// Extract and validate custom JSON key metadata for the model id field.
  static String extractIdJsonKey(ClassElement element) {
    final candidates = <String, String?>{};
    final candidateElements = <String, Element>{};
    final inferredJsonKeyCandidates = <String, String?>{};
    final inferredJsonKeyElements = <String, Element>{};

    for (final field in _collectAllFields(element)) {
      if (field.isStatic || !field.isPublic) {
        continue;
      }

      final fieldName = field.name;
      if (fieldName == null) {
        continue;
      }

      final annotation = _synquillIdKeyChecker.firstAnnotationOf(field);
      if (annotation != null) {
        final reader = ConstantReader(annotation);
        candidates[fieldName] = reader.peek('key')?.stringValue;
        candidateElements[fieldName] = field;
      }

      final jsonKeyAnnotation = _jsonKeyChecker.firstAnnotationOf(field);
      if (jsonKeyAnnotation != null) {
        final reader = ConstantReader(jsonKeyAnnotation);
        final nameReader = reader.peek('name');
        if (nameReader != null) {
          inferredJsonKeyCandidates[fieldName] = nameReader.stringValue;
          inferredJsonKeyElements[fieldName] = field;
        }
      }
    }

    return validateIdJsonKeyCandidates(
      element.displayName,
      candidates,
      inferredJsonKeyCandidates: inferredJsonKeyCandidates,
      classElement: element,
      fieldElements: candidateElements,
      inferredJsonKeyFieldElements: inferredJsonKeyElements,
    );
  }

  /// Validates custom id JSON key metadata collected from a model.
  static String validateIdJsonKeyCandidates(
    String className,
    Map<String, String?> candidates, {
    Map<String, String?> inferredJsonKeyCandidates = const {},
    Element? classElement,
    Map<String, Element>? fieldElements,
    Map<String, Element>? inferredJsonKeyFieldElements,
  }) {
    if (candidates.isNotEmpty) {
      return _validateExplicitIdJsonKeyCandidates(
        className,
        candidates,
        classElement: classElement,
        fieldElements: fieldElements,
      );
    }

    final inferredKey = inferredJsonKeyCandidates['id'];
    if (inferredKey == null && !inferredJsonKeyCandidates.containsKey('id')) {
      return 'id';
    }

    if (inferredKey == null || inferredKey.isEmpty) {
      throw InvalidGenerationSourceError(
        'Field "id" in class "$className" has an empty @JsonKey name. '
        'Provide the JSON key used by the API or remove the name override.',
        element: inferredJsonKeyFieldElements?['id'],
      );
    }

    return inferredKey;
  }

  static String _validateExplicitIdJsonKeyCandidates(
    String className,
    Map<String, String?> candidates, {
    Element? classElement,
    Map<String, Element>? fieldElements,
  }) {
    if (candidates.length > 1) {
      throw InvalidGenerationSourceError(
        'Class "$className" has multiple @SynquillIdKey annotations. '
        'Only the id field may declare a custom id JSON key.',
        element: classElement,
      );
    }

    final fieldName = candidates.keys.single;
    if (fieldName != 'id') {
      throw InvalidGenerationSourceError(
        'Field "$fieldName" in class "$className" has '
        '@SynquillIdKey annotation. @SynquillIdKey can only be applied to '
        'the id field because SynquillDataModel.id is the internal model '
        'identity.',
        element: fieldElements?[fieldName],
      );
    }

    final key = candidates[fieldName];
    if (key == null || key.isEmpty) {
      throw InvalidGenerationSourceError(
        'Field "id" in class "$className" has an empty '
        '@SynquillIdKey value. Provide the JSON key used by the API.',
        element: fieldElements?[fieldName],
      );
    }

    return key;
  }

  /// Extract the target type from a relation annotation
  static String? _getRelationTarget(ConstantReader? targetReader) {
    if (targetReader == null) return null;

    if (targetReader.isString) {
      // Target is specified as string to avoid circular imports
      return targetReader.stringValue;
    } else if (targetReader.isType) {
      // Target is specified as Type
      return targetReader.typeValue.element?.name;
    }

    return null;
  }

  /// Extract adapter information from the adapters annotation field
  static Future<List<AdapterInfo>> _extractAdapterInfo(
    List<DartObject> adapters,
    BuildStep buildStep,
  ) async {
    final List<AdapterInfo> adapterInfoList = [];

    for (final adapter in adapters) {
      final adapterType = adapter.toTypeValue();
      if (adapterType == null) continue;

      final element = adapterType.element;
      if (element == null) continue;

      // Get the source of the adapter to determine its import path
      final source = element.firstFragment.libraryFragment?.source;
      if (source == null) continue;

      // Convert the source URI to an import path
      String importPath;
      final sourceUri = source.uri;

      if (sourceUri.scheme == 'package') {
        // It's already a package import
        importPath = sourceUri.toString();
      } else if (sourceUri.scheme == 'asset') {
        // Convert asset:package_name/lib/path to package:package_name/path
        final path = sourceUri.path;
        final parts = path.split('/');
        if (parts.length >= 3 && parts[1] == 'lib') {
          final pkg = parts[0];
          final rest = parts.skip(2).join('/');
          importPath = 'package:$pkg/$rest';
        } else {
          importPath = sourceUri.toString();
        }
      } else if (sourceUri.scheme == 'file') {
        // Convert local file path to package import
        final path = sourceUri.path;
        final libIndex = path.lastIndexOf('/lib/');
        if (libIndex != -1) {
          final relativeToLib = path.substring(libIndex + 5);
          importPath = 'package:${buildStep.inputId.package}/$relativeToLib';
        } else {
          // Fallback
          importPath = _makeRelativeImport(buildStep.inputId.uri, sourceUri);
        }
      } else {
        // Fallback
        importPath = sourceUri.toString();
      }

      // Check if the adapter is generic (has type parameters)
      final isGeneric =
          (element is ClassElement && element.typeParameters.isNotEmpty) ||
              (element is MixinElement && element.typeParameters.isNotEmpty);

      final superclassConstraints = <String>[];
      if (element is MixinElement) {
        for (final constraint in element.superclassConstraints) {
          final constraintName = constraint.element.displayName;
          if (constraintName.isNotEmpty) {
            superclassConstraints.add(constraintName);
          }
        }
      }

      adapterInfoList.add(
        AdapterInfo(
          adapterName: element.name!,
          importPath: importPath,
          dartType: adapterType,
          isGeneric: isGeneric,
          superclassConstraints: superclassConstraints,
        ),
      );
    }

    return adapterInfoList;
  }

  /// Extract class-level relations from @SynquillRepository annotations
  static List<RelationInfo> _extractClassLevelRelations(
    List<DartObject> relations, {
    String? sourceModelType,
  }) {
    final List<RelationInfo> relationInfoList = [];

    for (final relation in relations) {
      final relationType = relation.type;
      if (relationType == null) continue;

      final relationName = relationType.element?.name;
      if (relationName == null) continue;

      final reader = ConstantReader(relation);

      if (relationName == 'OneToMany') {
        final target = _getRelationTarget(reader.peek('target'));
        final mappedBy = reader.peek('mappedBy')?.stringValue;
        final cascadeDelete = reader.peek('cascadeDelete')?.boolValue ?? false;

        if (target != null && mappedBy != null) {
          relationInfoList.add(
            RelationInfo(
              relationType: RelationType.oneToMany,
              targetType: target,
              mappedBy: mappedBy,
              cascadeDelete: cascadeDelete,
              sourceModelType: sourceModelType,
            ),
          );
        }
      } else if (relationName == 'ManyToOne') {
        final target = _getRelationTarget(reader.peek('target'));
        final explicitFk = reader.peek('foreignKeyColumn')?.stringValue;
        final cascadeDelete = reader.peek('cascadeDelete')?.boolValue ?? false;

        if (target != null) {
          // D6b: default foreignKeyColumn to ${camelCase(targetType)}Id
          final foreignKeyColumn =
              explicitFk ?? defaultForeignKeyColumn(target);
          relationInfoList.add(
            RelationInfo(
              relationType: RelationType.manyToOne,
              targetType: target,
              foreignKeyColumn: foreignKeyColumn,
              cascadeDelete: cascadeDelete,
              sourceModelType: sourceModelType,
            ),
          );
        }
      }
    }

    return relationInfoList;
  }

  /// Returns the default foreign key column name for a [ManyToOne] target type:
  /// `${camelCase(targetType)}Id`.
  static String defaultForeignKeyColumn(String targetType) {
    if (targetType.isEmpty) return 'id';
    return '${targetType[0].toLowerCase()}${targetType.substring(1)}Id';
  }

  /// Validate that all relation fields exist in the referenced models
  /// and ensure mappedBy fields for OneToMany relations are indexed.
  static void validateRelations(List<ModelInfo> models) =>
      _validateRelations(models);

  static void _validateRelations(List<ModelInfo> models) {
    // Create a map for quick model lookup
    final modelMap = <String, ModelInfo>{};
    for (final model in models) {
      modelMap[model.className] = model;
    }

    // Track fields that should be indexed due to OneToMany mappedBy
    final fieldsToIndex = <String, Set<String>>{};

    for (final model in models) {
      for (final relation in model.relations) {
        if (relation.relationType == RelationType.oneToMany) {
          // For OneToMany, check that the target model has the mappedBy field
          final targetModel = modelMap[relation.targetType];
          if (targetModel == null) {
            throw InvalidGenerationSourceError(
              'OneToMany relation in ${model.className} references '
              'unknown target type ${relation.targetType}',
            );
          }

          final mappedBy = relation.mappedBy;
          if (mappedBy == null) {
            throw InvalidGenerationSourceError(
              'OneToMany relation in ${model.className} must specify mappedBy',
            );
          }

          final hasField = targetModel.fields.any((f) => f.name == mappedBy);
          if (!hasField) {
            throw InvalidGenerationSourceError(
              'OneToMany relation in ${model.className} specifies '
              'mappedBy="$mappedBy", but ${relation.targetType} '
              'does not have a field named "$mappedBy"',
            );
          }

          // Mark the mappedBy field for indexing
          fieldsToIndex.putIfAbsent(relation.targetType, () => <String>{});
          fieldsToIndex[relation.targetType]!.add(mappedBy);
        } else if (relation.relationType == RelationType.manyToOne) {
          // For ManyToOne, check that current model has foreignKeyColumn field
          final targetModel = modelMap[relation.targetType];
          if (targetModel == null) {
            throw InvalidGenerationSourceError(
              'ManyToOne relation in ${model.className} references '
              'unknown target type ${relation.targetType}',
            );
          }

          final foreignKeyColumn = relation.foreignKeyColumn ??
              defaultForeignKeyColumn(relation.targetType);
          final matchingFields = model.fields.where(
            (f) => f.name == foreignKeyColumn,
          );
          if (matchingFields.isEmpty) {
            throw InvalidGenerationSourceError(
              'ManyToOne relation in ${model.className} specifies '
              'foreignKeyColumn="$foreignKeyColumn", but ${model.className} '
              'does not have a field named "$foreignKeyColumn"',
            );
          }

          final fkField = matchingFields.first;
          if (!_isStringOrNullableString(fkField.dartType)) {
            throw InvalidGenerationSourceError(
              'ManyToOne foreignKeyColumn "$foreignKeyColumn" in '
              '${model.className} must have type String or String?, found '
              '"${fkField.dartType.getDisplayString(withNullability: true)}".',
            );
          }
        }
      }
    }

    // Apply indexing to mappedBy fields and validate @Indexed conflicts
    for (final model in models) {
      final modelFieldsToIndex = fieldsToIndex[model.className] ?? <String>{};

      for (final field in model.fields) {
        final shouldBeIndexed = modelFieldsToIndex.contains(field.name);

        // Check for @Indexed annotation conflict on mappedBy fields
        if (shouldBeIndexed &&
            field.isIndexed &&
            !field.isManyToOne &&
            !field.isOneToMany) {
          throw InvalidGenerationSourceError(
            'Field "${field.name}" in class "${model.className}" is a '
            'mappedBy field for a OneToMany relation and cannot have @Indexed '
            'annotation. Such fields are automatically indexed for optimal '
            'query performance.',
          );
        }
      }
    }
  }

  static bool _isStringOrNullableString(DartType type) {
    final display = type.getDisplayString(withNullability: false);
    return display == 'String';
  }

  static String? _extractFieldRename(ClassElement element) {
    final annotation = _jsonSerializableChecker.firstAnnotationOf(element);
    if (annotation == null) return null;
    final reader = ConstantReader(annotation);
    final fieldRenameReader = reader.peek('fieldRename');
    if (fieldRenameReader == null || fieldRenameReader.isNull) return null;
    final obj = fieldRenameReader.objectValue;
    return obj.getField('_name')?.toStringValue() ?? obj.variable?.name;
  }

  static String _applyFieldRename(String fieldName, String? fieldRename) {
    switch (fieldRename) {
      case 'snake':
        return PluralizationUtils.toSnakeCase(fieldName);
      case 'kebab':
        return PluralizationUtils.toSnakeCase(fieldName).replaceAll('_', '-');
      case 'pascal':
        return PluralizationUtils.capitalize(fieldName);
      case 'screamingSnake':
        return PluralizationUtils.toSnakeCase(fieldName).toUpperCase();
      case 'none':
      case null:
      default:
        return fieldName;
    }
  }

  /// Convert absolute file URI to relative import path
  static String _makeRelativeImport(Uri from, Uri to) {
    // If it's a package URI, return as is
    if (to.scheme == 'package') {
      return to.toString();
    }

    // For file URIs, make them relative
    if (from.scheme == 'file' && to.scheme == 'file') {
      final fromPath = from.pathSegments;
      final toPath = to.pathSegments;

      // Find common prefix
      int commonLength = 0;
      final minLength =
          fromPath.length < toPath.length ? fromPath.length : toPath.length;

      for (int i = 0; i < minLength; i++) {
        if (fromPath[i] == toPath[i]) {
          commonLength++;
        } else {
          break;
        }
      }

      // Build relative path
      final List<String> relativeParts = [];

      // Add '..' for each directory we need to go up from the 'from' file
      final upLevels = fromPath.length -
          commonLength -
          1; // -1 because last segment is filename
      for (int i = 0; i < upLevels; i++) {
        relativeParts.add('..');
      }

      // Add the remaining path segments from 'to'
      for (int i = commonLength; i < toPath.length; i++) {
        relativeParts.add(toPath[i]);
      }

      return relativeParts.join('/');
    }

    // Fallback
    return to.toString();
  }
}
