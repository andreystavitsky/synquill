import 'dart:io';

/// Local dev script to regenerate `synquill/test/support/` fixtures using
/// `synquill_gen`, `drift_dev`, and `json_serializable` inside an isolated
/// temporary package.
///
/// Usage (from `synquill/`):
/// ```bash
/// dart run tool/regenerate_test_support.dart
/// ```
Future<void> main() async {
  final packageRoot = Directory.current.absolute;
  final workspaceRoot = packageRoot.parent;
  final testSupportDir = Directory(
    '${packageRoot.path}${Platform.pathSeparator}test'
    '${Platform.pathSeparator}support',
  );
  final testModelsDir = Directory(
    '${testSupportDir.path}${Platform.pathSeparator}test_models',
  );

  if (!testModelsDir.existsSync()) {
    stderr.writeln(
      'Error: Expected ${testModelsDir.path} to exist. '
      'Run this script from the synquill/ directory.',
    );
    exitCode = 1;
    return;
  }

  final tempDir = Directory.systemTemp.createTempSync('synquill_test_support_');
  try {
    final tempLibDir = Directory(
      '${tempDir.path}${Platform.pathSeparator}lib',
    )..createSync(recursive: true);
    final tempModelsDir = Directory(
      '${tempLibDir.path}${Platform.pathSeparator}test_models',
    )..createSync(recursive: true);

    // 1. Copy test_models into temporary package.
    for (final entity in testModelsDir.listSync(recursive: true)) {
      if (entity is File) {
        final relative =
            entity.path.substring(testModelsDir.path.length + 1);
        final dest = File(
          '${tempModelsDir.path}${Platform.pathSeparator}$relative',
        );
        dest.parent.createSync(recursive: true);
        entity.copySync(dest.path);
      }
    }

    // 2. Write pubspec.yaml with path dependencies.
    String yamlPath(String p) => p.replaceAll('\\', '/');
    final synquillPath = yamlPath(packageRoot.path);
    final synquillGenPath = yamlPath(
      '${workspaceRoot.path}${Platform.pathSeparator}synquill_gen',
    );
    final synquillUtilsPath = yamlPath(
      '${workspaceRoot.path}${Platform.pathSeparator}synquill_utils',
    );

    final pubspec = '''
name: synquill_test_support
publish_to: none

environment:
  sdk: '>=3.5.0 <4.0.0'

dependencies:
  cuid2: ^3.1.0
  dio: ^5.4.0
  drift: ^2.26.0
  json_annotation: ^4.9.0
  synquill:
    path: '$synquillPath'
  synquill_utils:
    path: '$synquillUtilsPath'

dev_dependencies:
  build_runner: ^2.4.15
  drift_dev: ^2.26.0
  json_serializable: ^6.9.0
  synquill_gen:
    path: '$synquillGenPath'

dependency_overrides:
  synquill:
    path: '$synquillPath'
  synquill_utils:
    path: '$synquillUtilsPath'
''';
    File('${tempDir.path}${Platform.pathSeparator}pubspec.yaml')
        .writeAsStringSync(pubspec);

    // 3. Run dart pub get and build_runner.
    await _run('dart', ['pub', 'get'], workingDirectory: tempDir.path);
    await _run(
      'dart',
      ['run', 'build_runner', 'build', '--delete-conflicting-outputs'],
      workingDirectory: tempDir.path,
    );

    // 4. Copy generated files back with depth-adjusted imports.
    final generatedEntry = File(
      '${tempLibDir.path}${Platform.pathSeparator}synquill.generated.dart',
    );
    if (generatedEntry.existsSync()) {
      final content = generatedEntry
          .readAsStringSync()
          .replaceAll('package:synquill_test_support/', '');
      File(
        '${testSupportDir.path}${Platform.pathSeparator}'
        'synquill.generated.dart',
      ).writeAsStringSync(content);
    }

    final tempGeneratedDir = Directory(
      '${tempLibDir.path}${Platform.pathSeparator}generated',
    );
    final destGeneratedDir = Directory(
      '${testSupportDir.path}${Platform.pathSeparator}generated',
    );
    if (tempGeneratedDir.existsSync()) {
      destGeneratedDir.createSync(recursive: true);
      for (final entity in tempGeneratedDir.listSync(recursive: true)) {
        if (entity is File) {
          final relative =
              entity.path.substring(tempGeneratedDir.path.length + 1);
          final dest = File(
            '${destGeneratedDir.path}${Platform.pathSeparator}$relative',
          );
          dest.parent.createSync(recursive: true);
          final content = entity
              .readAsStringSync()
              .replaceAll('package:synquill_test_support/', '../');
          dest.writeAsStringSync(content);
        }
      }
    }

    // Copy any regenerated *.g.dart files inside test_models/.
    for (final entity in tempModelsDir.listSync(recursive: true)) {
      if (entity is File && entity.path.endsWith('.g.dart')) {
        final relative =
            entity.path.substring(tempModelsDir.path.length + 1);
        final dest = File(
          '${testModelsDir.path}${Platform.pathSeparator}$relative',
        );
        dest.parent.createSync(recursive: true);
        entity.copySync(dest.path);
      }
    }

    stdout.writeln('Successfully regenerated ${testSupportDir.path}');
  } finally {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  }
}

Future<void> _run(
  String executable,
  List<String> arguments, {
  required String workingDirectory,
}) async {
  final result = await Process.run(
    executable,
    arguments,
    workingDirectory: workingDirectory,
    runInShell: Platform.isWindows,
  );
  stdout.write(result.stdout);
  stderr.write(result.stderr);
  if (result.exitCode != 0) {
    throw ProcessException(
      executable,
      arguments,
      'Exited with code ${result.exitCode}',
      result.exitCode,
    );
  }
}
