import 'package:drift/drift.dart';
import 'package:logging/logging.dart';
import 'package:synquill/src/core/database_provider.dart';
import 'package:synquill/src/core/synquill_data_model.dart';
import 'package:synquill/src/core/synquill_repository.dart';

/// Enum representing different data store policies.
enum DataSavePolicy {
  /// Save to local database first, then queue for remote sync
  localFirst,

  /// Save to remote API first, then save to local database on success, and
  /// throw an exception on failure
  remoteFirst,
}

/// Enum representing different data store policies.
enum DataLoadPolicy {
  /// look for data in local database
  localOnly,

  /// look for data in local database first, then load from remote API
  /// in the background
  localThenRemote,

  /// Load from remote API first, then save to local database on success
  remoteFirst,
}

/// Defines a factory function for creating repository instances.
/// The factory takes a [SynquillDatabase] instance and returns a repository
/// of type [SynquillRepositoryBase<M>].
/// [M] is the model type.
typedef RepositoryFactory<M extends SynquillDataModel<M>>
    = SynquillRepositoryBase<M> Function(GeneratedDatabase db);

/// Instance-backed repository factory and cache registry.
///
/// Each initialized Synquill runtime owns one registry so generated repository
/// registrations and cached repository instances are scoped to that runtime.
/// The static [SynquillRepositoryProvider] keeps a fallback registry for direct
/// provider use when storage is not initialized.
class SynquillRepositoryRegistry {
  final Map<Type, RepositoryFactory<SynquillDataModel<dynamic>>> _factories =
      {};
  // Cache: Type -> SynquillDatabase instance -> Repository instance
  final Map<
      Type,
      Map<GeneratedDatabase,
          SynquillRepositoryBase<SynquillDataModel<dynamic>>>> _instances = {};
  // Mapping from model type string names to Type objects for runtime lookup
  final Map<String, Type> _typeNameMapping = {};

  final Logger _log;

  /// Creates an empty repository registry.
  SynquillRepositoryRegistry({
    Logger? logger,
  }) : _log = logger ?? Logger('SynquillRepositoryRegistry');

  /// Copies registered factories from [source] into this registry.
  ///
  /// Cached repository instances are intentionally not copied, so a new runtime
  /// always creates repository instances for its own database.
  void copyFactoriesFrom(SynquillRepositoryRegistry source) {
    _factories.addAll(source._factories);
    _typeNameMapping.addAll(source._typeNameMapping);
    _instances.clear();
  }

  /// Registers a factory function for creating instances of a repository for a
  /// specific model type [M].
  void register<M extends SynquillDataModel<M>>(
    RepositoryFactory<M> factory,
  ) {
    _log.fine('Registering repository factory for type $M');
    _factories[M] = factory as RepositoryFactory<SynquillDataModel<dynamic>>;

    // Register type name mapping for runtime lookup
    final typeName = M.toString();
    _typeNameMapping[typeName] = M;
    _log.fine('Registered type name mapping: "$typeName" -> $M');

    // Clear any cached instances for this type, as the factory might have
    // changed.
    _instances.remove(M);
  }

  /// Retrieves a repository instance for the given model type [M] and database
  /// [db].
  SynquillRepositoryBase<M> getFrom<M extends SynquillDataModel<M>>(
    GeneratedDatabase db,
  ) {
    _log.fine('Getting repository for type $M for db#${db.hashCode}');
    final factory = _factories[M];
    if (factory == null) {
      final errorMsg = 'No repository factory registered for type $M. '
          'Call SynquillRepositoryProvider.register<$M>((db) => YourRepo(db)) '
          'first.';
      _log.severe(errorMsg);
      throw StateError(errorMsg);
    }

    final typeInstances = _instances.putIfAbsent(M, () => {});

    var repo = typeInstances[db];
    if (repo == null) {
      _log.finer(
        'Creating new instance of repository for type $M'
        ' with db#${db.hashCode}',
      );
      repo = factory(db);
      typeInstances[db] = repo;
    } else {
      _log.finer(
        'Returning cached instance of repository for type $M'
        ' with db#${db.hashCode}',
      );
    }
    return repo as SynquillRepositoryBase<M>;
  }

  /// Retrieves a repository instance for the given model type [M] using the
  /// default database from [DatabaseProvider].
  SynquillRepositoryBase<M> get<M extends SynquillDataModel<M>>() {
    final db = DatabaseProvider.instance; // Will throw if not initialized
    return getFrom<M>(db);
  }

  /// Retrieves a repository instance for the given model type [M] using the
  /// default database, or returns null if no default database is configured.
  SynquillRepositoryBase<M>? tryGet<M extends SynquillDataModel<M>>() {
    final db = DatabaseProvider.instanceOrNull;
    if (db == null) {
      return null;
    }
    return getFrom<M>(db);
  }

  /// Retrieves a repository instance by model type string name.
  SynquillRepositoryBase<SynquillDataModel<dynamic>>? getByTypeName(
    String modelTypeName,
  ) {
    final db = DatabaseProvider.instanceOrNull;
    if (db == null) {
      return null;
    }
    return getByTypeNameFrom(modelTypeName, db);
  }

  /// Retrieves a repository instance by model type string name for a specific
  /// database.
  SynquillRepositoryBase<SynquillDataModel<dynamic>>? getByTypeNameFrom(
    String modelTypeName,
    GeneratedDatabase db,
  ) {
    _log.fine('Looking up repository for model type name: "$modelTypeName"');

    // Look up the Type object from the string name
    final modelType = _typeNameMapping[modelTypeName];
    if (modelType == null) {
      _log.fine('No type mapping found for model type name: "$modelTypeName"');
      return null;
    }

    // Get the factory for this type
    final factory = _factories[modelType];
    if (factory == null) {
      _log.warning('No factory registered for type: $modelType');
      return null;
    }

    // Get or create repository instance
    final typeInstances = _instances.putIfAbsent(modelType, () => {});
    var repo = typeInstances[db];
    if (repo == null) {
      _log.finer(
        'Creating new repository instance for type $modelType '
        'with db#${db.hashCode}',
      );
      repo = factory(db);
      typeInstances[db] = repo;
    } else {
      _log.finer(
        'Returning cached repository instance for type $modelType '
        'with db#${db.hashCode}',
      );
    }

    return repo;
  }

  /// Gets all registered model type names.
  List<String> getAllRegisteredTypeNames() {
    return _typeNameMapping.keys.toList();
  }

  /// Clears all cached repository instances but preserves factory
  /// registrations.
  void clearInstances() {
    _log.info(
      'Clearing all cached repository instances while preserving factory '
      'registrations.',
    );
    _instances.clear();
  }

  /// Disposes realtime subscriptions for all cached repository instances.
  Future<void> disposeCachedRealtimeSubscriptions() async {
    final repositories = _instances.values
        .expand((instancesByDb) => instancesByDb.values)
        .toSet()
        .toList();
    for (final repository in repositories) {
      try {
        await repository.disposeRealtime();
      } catch (error, stackTrace) {
        _log.warning(
          'Failed to dispose realtime subscriptions for '
          '${repository.runtimeType}: $error',
          error,
          stackTrace,
        );
      }
    }
  }

  /// Disposes all cached repository instances (including their initialized
  /// adapters) with per-repository error isolation.
  Future<void> disposeCachedRepositories() async {
    final repositories = _instances.values
        .expand((instancesByDb) => instancesByDb.values)
        .toSet()
        .toList();
    for (final repository in repositories) {
      try {
        await repository.disposeAsync(includeRealtime: false);
      } catch (error, stackTrace) {
        _log.warning(
          'Failed to dispose repository ${repository.runtimeType}: $error',
          error,
          stackTrace,
        );
      }
    }
  }

  /// Clears all registered factories and cached repository instances.
  void reset() {
    _log.info(
      'Resetting repository registry: clearing all factories and instances.',
    );
    _factories.clear();
    _instances.clear();
    _typeNameMapping.clear();
  }
}

/// Provides a centralized mechanism for registering and retrieving repository
/// instances.
/// This allows for dependency injection of repositories, primarily for testing
/// and decoupling model logic from concrete repository implementations.
class SynquillRepositoryProvider {
  SynquillRepositoryProvider._();

  static final SynquillRepositoryRegistry _fallbackRegistry =
      SynquillRepositoryRegistry(
    logger: Logger('SynquillRepositoryProvider.fallback'),
  );
  static SynquillRepositoryRegistry? _activeRegistry;

  static SynquillRepositoryRegistry get _registry =>
      _activeRegistry ?? _fallbackRegistry;

  /// Attaches the repository registry for the active Synquill runtime.
  static void attachRuntimeRegistry(SynquillRepositoryRegistry registry) {
    registry.copyFactoriesFrom(_fallbackRegistry);
    _activeRegistry = registry;
  }

  /// Detaches [registry] if it is the active Synquill runtime registry.
  static void detachRuntimeRegistry(SynquillRepositoryRegistry registry) {
    if (identical(_activeRegistry, registry)) {
      _activeRegistry = null;
    }
  }

  /// Resets fallback and active registries.
  ///
  /// This preserves the historical static cleanup behavior used by
  /// [SynquillStorage.close].
  static void resetAll() {
    _activeRegistry?.reset();
    _activeRegistry = null;
    _fallbackRegistry.reset();
  }

  /// Registers a factory function for creating instances of a repository for a
  /// specific model type [M].
  ///
  /// - [M]: The type of the [SynquillDataModel] the repository handles.
  /// - [factory]: A function that takes a [SynquillDatabase] and returns an
  /// instance of `SynquillRepositoryBase<M>`.
  ///
  /// Example:
  /// ```dart
  /// SynquillRepositoryProvider.register<MyModel>((db) => MyRepository(db));
  /// ```
  static void register<M extends SynquillDataModel<M>>(
    RepositoryFactory<M> factory,
  ) {
    _registry.register<M>(factory);
  }

  /// Retrieves a repository instance for the given model type [M] and database
  /// [db].
  ///
  /// If a repository instance for the specific [db] and type [M] has been
  /// created before,
  /// it's returned from a cache. Otherwise, the registered factory is used to
  /// create,
  /// cache, and return a new instance.
  ///
  /// - [M]: The type of the [SynquillDataModel] for which to get the repository
  /// - [db]: The [SynquillDatabase] instance the repository will operate on.
  ///
  /// Throws an [Exception] if no factory is registered for type [M].
  ///
  /// Example:
  /// ```dart
  /// final myRepo = SynquillRepositoryProvider.get<MyModel>(database);
  /// ```
  static SynquillRepositoryBase<M> getFrom<M extends SynquillDataModel<M>>(
    GeneratedDatabase db,
  ) {
    return _registry.getFrom<M>(db);
  }

  /// Retrieves a repository instance for the given model type [M] using the
  /// default database from [DatabaseProvider].
  ///
  /// This is a convenience method that uses the global database instance
  /// set via [DatabaseProvider.setInstance] or [initializeSynquillStorage].
  ///
  /// - [M]: The type of the [SynquillDataModel] for which to get the repository
  ///
  /// Throws a [StateError] if no default database has been configured.
  /// Throws an [Exception] if no factory is registered for type [M].
  ///
  /// Example:
  /// ```dart
  /// // After initialization
  /// await initializeSynquillStorage(database);
  ///
  /// // Get repository anywhere without database injection
  /// final myRepo = SynquillRepositoryProvider.getDefault<MyModel>();
  /// ```
  static SynquillRepositoryBase<M> get<M extends SynquillDataModel<M>>() {
    return _registry.get<M>();
  }

  /// Retrieves a repository instance for the given model type [M] using the
  /// default database, or returns null if no default database is configured.
  ///
  /// This is a null-safe version of [getDefault] that won't throw if the
  /// database hasn't been initialized.
  ///
  /// - [M]: The type of the [SynquillDataModel] for which to get the repository
  ///
  /// Returns null if no default database has been configured.
  /// Throws an [Exception] if no factory is registered for type [M].
  ///
  /// Example:
  /// ```dart
  /// final myRepo = SyncquillRepositoryProvider.tryGetDefault<MyModel>();
  /// if (myRepo != null) {
  ///   // Use repository
  /// } else {
  ///   // Handle case where database isn't initialized
  /// }
  /// ```
  static SynquillRepositoryBase<M>? tryGet<M extends SynquillDataModel<M>>() {
    return _registry.tryGet<M>();
  }

  /// Retrieves a repository instance by model type string name.
  ///
  /// This method allows lookup of repositories when only the string model type
  /// name is known (e.g., from sync queue operations), using the default
  /// database.
  ///
  /// - [modelTypeName]: The string name of the model type
  ///   (e.g., 'User', 'Todo')
  ///
  /// Returns the repository instance for the given model type, or null if no
  /// repository is registered for that type or if no default database is
  /// configured.
  ///
  /// Example:
  /// ```dart
  /// final userRepo = SynquillRepositoryProvider.getByTypeName('User');
  /// if (userRepo != null) {
  ///   // Use the repository
  /// }
  /// ```
  static SynquillRepositoryBase<SynquillDataModel<dynamic>>? getByTypeName(
    String modelTypeName,
  ) {
    return _registry.getByTypeName(modelTypeName);
  }

  /// Retrieves a repository instance by model type string name for a specific
  /// database.
  ///
  /// This method allows lookup of repositories when only the string model type
  /// name is known (e.g., from sync queue operations).
  ///
  /// - [modelTypeName]: The string name of the model type
  ///   (e.g., 'User', 'Todo')
  /// - [db]: The database instance to use
  ///
  /// Returns the repository instance for the given model type, or null if no
  /// repository is registered for that type.
  ///
  /// Example:
  /// ```dart
  /// final userRepo = SynquillRepositoryProvider.getByTypeNameFrom(
  ///   'User',
  ///   database,
  /// );
  /// if (userRepo != null) {
  ///   // Use the repository
  /// }
  /// ```
  static SynquillRepositoryBase<SynquillDataModel<dynamic>>? getByTypeNameFrom(
    String modelTypeName,
    GeneratedDatabase db,
  ) {
    return _registry.getByTypeNameFrom(modelTypeName, db);
  }

  /// Gets all registered model type names.
  ///
  /// Returns a list of all model type names that have been registered
  /// with the repository provider. Useful for operations that need to
  /// iterate over all registered repositories.
  ///
  /// Example:
  /// ```dart
  /// final typeNames = SynquillRepositoryProvider.getAllRegisteredTypeNames();
  /// for (final typeName in typeNames) {
  ///   final repo = SynquillRepositoryProvider.getByTypeName(typeName);
  ///   // Use the repository
  /// }
  /// ```
  static List<String> getAllRegisteredTypeNames() {
    return _registry.getAllRegisteredTypeNames();
  }

  /// Clears all cached repository instances but preserves
  /// factory registrations.
  ///
  /// Used when obliterating local storage but wanting to keep repository
  /// registrations intact.
  static void clearInstances() {
    _registry.clearInstances();
  }

  /// Disposes realtime subscriptions for all cached repository instances.
  static Future<void> disposeCachedRealtimeSubscriptions() async {
    await _registry.disposeCachedRealtimeSubscriptions();
  }

  /// Clears all registered factories and cached repository instances.
  ///
  /// Primarily used for cleaning up state in tests.
  static void reset() {
    _activeRegistry?.reset();
    _fallbackRegistry.reset();
  }
}
