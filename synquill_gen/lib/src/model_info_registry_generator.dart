import 'package:synquill_utils/synquill_utils.dart';

import 'package:synquill_gen/src/builder_utils.dart';
import 'package:synquill_gen/src/model_info.dart';

/// Generates model info registry code for model metadata
class ModelInfoRegistryGenerator {
  /// Generates model registry initialization code
  static String generateModelInfoRegistry(List<ModelInfo> models) {
    final buffer = StringBuffer();

    buffer.writeln('/// Register all model metadata');
    buffer.writeln('void registerModelRelations() {');

    // Generate custom id JSON key registrations
    _generateIdJsonKeyRegistrations(buffer, models);

    // Generate cascade delete registrations
    _generateCascadeDeleteRegistrations(buffer, models);

    // Generate foreign key registrations
    _generateForeignKeyRegistrations(buffer, models);

    buffer.writeln('}');
    return buffer.toString();
  }

  /// Generates custom id JSON key registration code.
  static void _generateIdJsonKeyRegistrations(
    StringBuffer buffer,
    List<ModelInfo> models,
  ) {
    buffer.writeln('  // === ID JSON KEYS ===');

    for (final model in models) {
      if (model.idJsonKey != 'id') {
        final modelTypeLiteral = BuilderUtils.dartStringLiteral(
          model.className,
        );
        final idJsonKeyLiteral = BuilderUtils.dartStringLiteral(
          model.idJsonKey,
        );
        buffer.writeln(
          '  ModelInfoRegistryProvider.registerIdJsonKey('
          '$modelTypeLiteral, $idJsonKeyLiteral);',
        );
      }
    }

    buffer.writeln();
  }

  /// Generates cascade delete relation registration code
  static void _generateCascadeDeleteRegistrations(
    StringBuffer buffer,
    List<ModelInfo> models,
  ) {
    buffer.writeln('  // === CASCADE DELETE RELATIONS ===');

    for (final model in models) {
      final className = model.className;

      // Find class-level relations with cascade delete enabled
      final cascadeDeleteRelations = model.relations
          .where(
            (relation) =>
                relation.relationType == RelationType.oneToMany &&
                relation.cascadeDelete,
          )
          .toList();

      if (cascadeDeleteRelations.isNotEmpty) {
        buffer.writeln('  // Register cascade delete relations for $className');
        buffer.writeln(
          '  ModelInfoRegistryProvider.registerCascadeDeleteRelations(',
        );
        buffer.writeln('    \'$className\',');
        buffer.writeln('    [');

        for (final relation in cascadeDeleteRelations) {
          buffer.writeln('      const CascadeDeleteRelation(');
          buffer.writeln(
            '        fieldName: \''
            '${PluralizationUtils.toCamelCasePlural(relation.targetType)}\',',
          );
          buffer.writeln('        targetType: \'${relation.targetType}\',');
          buffer.writeln('        mappedBy: \'${relation.mappedBy}\',');
          buffer.writeln('      ),');
        }

        buffer.writeln('    ],');
        buffer.writeln('  );');
      }
    }
  }

  /// Generates foreign key relation registration code
  static void _generateForeignKeyRegistrations(
    StringBuffer buffer,
    List<ModelInfo> models,
  ) {
    buffer.writeln();
    buffer.writeln('  // === FOREIGN KEY RELATIONS ===');

    final modelByName = <String, ModelInfo>{
      for (final model in models) model.className: model,
    };

    // Group foreign key relations by target type, deduplicating by
    // (sourceTable, fieldName).
    final Map<String, List<ForeignKeyInfo>> foreignKeysByTarget = {};
    final seen = <String>{};

    void addForeignKey({
      required String targetType,
      required String fieldName,
      required String sourceTable,
      required String sourceModelType,
      required String jsonKey,
    }) {
      final key = '$targetType|$sourceTable|$fieldName';
      if (!seen.add(key)) return;
      foreignKeysByTarget.putIfAbsent(targetType, () => []);
      foreignKeysByTarget[targetType]!.add(
        ForeignKeyInfo(
          fieldName: fieldName,
          sourceTable: sourceTable,
          sourceModelType: sourceModelType,
          jsonKey: jsonKey,
        ),
      );
    }

    String resolveJsonKey(ModelInfo sourceModel, String fieldName) {
      for (final f in sourceModel.fields) {
        if (f.name == fieldName && f.jsonKey != null && f.jsonKey!.isNotEmpty) {
          return f.jsonKey!;
        }
      }
      return fieldName;
    }

    for (final model in models) {
      final tableName = model.tableName;

      // Find ManyToOne relations (which create foreign keys on this model)
      for (final relation in model.relations) {
        if (relation.relationType == RelationType.manyToOne &&
            relation.foreignKeyColumn != null) {
          final fkCol = relation.foreignKeyColumn!;
          addForeignKey(
            targetType: relation.targetType,
            fieldName: fkCol,
            sourceTable: tableName,
            sourceModelType: relation.sourceModelType ?? model.className,
            jsonKey: relation.jsonKey ?? resolveJsonKey(model, fkCol),
          );
        } else if (relation.relationType == RelationType.oneToMany &&
            relation.mappedBy != null) {
          // Also register unidirectional @OneToMany so target's FK is tracked
          final childModel = modelByName[relation.targetType];
          if (childModel != null) {
            final fkCol = relation.mappedBy!;
            addForeignKey(
              targetType: model.className,
              fieldName: fkCol,
              sourceTable: childModel.tableName,
              sourceModelType: childModel.className,
              jsonKey: resolveJsonKey(childModel, fkCol),
            );
          }
        }
      }
    }

    // Generate registration code for each target type
    for (final entry in foreignKeysByTarget.entries) {
      final targetType = entry.key;
      final foreignKeys = entry.value;

      buffer.writeln('  // Register foreign key relations for $targetType');
      buffer.writeln(
        '  ModelInfoRegistryProvider.registerForeignKeyRelations(',
      );
      buffer.writeln('    ${BuilderUtils.dartStringLiteral(targetType)},');
      buffer.writeln('    [');

      for (final fk in foreignKeys) {
        buffer.writeln('      const ForeignKeyRelation(');
        buffer.writeln(
          '        fieldName: ${BuilderUtils.dartStringLiteral(fk.fieldName)},',
        );
        buffer.writeln(
          '        targetType: ${BuilderUtils.dartStringLiteral(targetType)},',
        );
        buffer.writeln(
          '        sourceTable: '
          '${BuilderUtils.dartStringLiteral(fk.sourceTable)},',
        );
        buffer.writeln(
          '        sourceModelType: '
          '${BuilderUtils.dartStringLiteral(fk.sourceModelType)},',
        );
        buffer.writeln(
          '        jsonKey: ${BuilderUtils.dartStringLiteral(fk.jsonKey)},',
        );
        buffer.writeln('      ),');
      }

      buffer.writeln('    ],');
      buffer.writeln('  );');
    }
  }
}

/// Helper class for foreign key information
class ForeignKeyInfo {
  /// The name of the foreign key field.
  final String fieldName;

  /// The name of the source table for the foreign key.
  final String sourceTable;

  /// The name of the source model class owning the foreign key.
  final String sourceModelType;

  /// The JSON key name of the foreign key field.
  final String jsonKey;

  /// Creates a [ForeignKeyInfo].
  const ForeignKeyInfo({
    required this.fieldName,
    required this.sourceTable,
    this.sourceModelType = '',
    this.jsonKey = '',
  });
}
