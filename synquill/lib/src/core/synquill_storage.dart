// ignore_for_file: invalid_use_of_protected_member
import 'dart:async';
import 'dart:developer' as developer;
import 'package:dio/dio.dart';
import 'package:drift/drift.dart';
import 'package:logging/logging.dart';
import 'package:queue/queue.dart';
import 'package:synquill/src/core/database_provider.dart';
import 'package:synquill/src/core/model_info_registry_provider.dart';
import 'package:synquill/src/core/synquill_data_model.dart';
import 'package:synquill/src/core/synquill_repository.dart';
import 'package:synquill/src/core/synquill_repository_provider.dart';
import 'package:synquill/src/drift/sync_queue_dao.dart';
import 'package:synquill/src/drift/synquill_migrations.dart';
import 'package:synquill/src/runtime/background_sync.dart';
import 'package:synquill/src/runtime/dependency_resolver.dart';
import 'package:synquill/src/runtime/id_negotiation_service.dart';
import 'package:synquill/src/runtime/request_queue.dart';
import 'package:synquill/src/runtime/retry_executor.dart';

part 'synquill_runtime.dart';

/// Base class for synced data storage configuration.
class SynquillStorageConfig {
  /// Optional Dio client for network requests.
  /// If null, an internal default client will be configured.
  /// Optional Dio client for network requests.
  /// If null, an internal default client will be configured.
  final Dio? dio;

  /// The concurrency level for the remoteFirst request queue. Defaults to 1.
  final int foregroundQueueConcurrency;

  /// The concurrency level for the localFirst request queue. Defaults to 2.
  final int backgroundQueueConcurrency;

  /// Default data save policy for all repositories.
  /// If null, defaults to [DataSavePolicy.localFirst].
  final DataSavePolicy? defaultSavePolicy;

  /// Default data load policy for all repositories.
  /// If null, defaults to [DataLoadPolicy.localThenRemote].
  final DataLoadPolicy? defaultLoadPolicy;

  /// Retry configuration

  /// Initial retry delay for failed sync operations.
  final Duration initialRetryDelay;

  /// Maximum retry delay for failed sync operations.
  final Duration maxRetryDelay;

  /// Backoff multiplier for exponential retry delays.
  final double backoffMultiplier;

  /// Jitter percentage (0.0 to 1.0) to add randomness to retry delays.
  final double jitterPercent;

  /// Maximum number of retry attempts before marking task as dead.
  final int maxRetryAttempts;

  /// Adaptive polling intervals

  /// Polling interval when app is in foreground.
  final Duration foregroundPollInterval;

  /// Polling interval when app is in background.
  final Duration backgroundPollInterval;

  /// Minimum retry delay to prevent excessive CPU usage.
  final Duration minRetryDelay;

  /// Whether to record HTTP request bodies in logs/debugging.
  ///  Defaults to false.
  final bool recordRequestBody;

  /// Whether to record HTTP response bodies in logs/debugging.
  ///  Defaults to false.
  final bool recordResponseBody;

  /// Whether to record HTTP request headers in logs/debugging.
  ///  Defaults to false.
  final bool recordRequestHeaders;

  /// Whether to record HTTP response headers in logs/debugging.
  ///  Defaults to false.
  final bool recordResponseHeaders;

  /// Queue capacity management timeouts

  /// Timeout for foreground queue when waiting for capacity.
  /// Defaults to 10 seconds for critical user operations.
  final Duration foregroundQueueCapacityTimeout;

  /// Timeout for load queue when waiting for capacity.
  /// Defaults to 5 seconds for UI-related operations.
  final Duration loadQueueCapacityTimeout;

  /// Timeout for background queue when waiting for capacity.
  /// Defaults to 2 seconds for background operations.
  final Duration backgroundQueueCapacityTimeout;

  /// Interval for checking queue capacity during wait.
  /// Defaults to 100 milliseconds.
  final Duration queueCapacityCheckInterval;

  /// Maximum queue capacity for foreground operations.
  /// Defaults to 50 to prevent memory issues.
  final int maxForegroundQueueCapacity;

  /// Maximum queue capacity for load operations.
  /// Defaults to 50 to prevent memory issues.
  final int maxLoadQueueCapacity;

  /// Maximum queue capacity for background operations.
  /// Defaults to 50 to prevent memory issues.
  final int maxBackgroundQueueCapacity;

  /// Maximum network timeout for HTTP requests.
  final Duration maximumNetworkTimeout;

  /// Whether background sync should pause on HTTP 401 authentication errors
  /// until `SynquillStorage.resumeSync()` is called.
  ///
  /// When `null`, resolves via [effectivePauseSyncOnAuthError] to
  /// `onAuthRequired != null`.
  final bool? pauseSyncOnAuthError;

  /// Optional callback invoked when a sync operation fails with an
  /// authentication error (HTTP 401 / `AuthenticationException`).
  final void Function(Object error, {String? modelType})? onAuthRequired;

  /// Effective pause-on-auth-error setting: defaults to `true` when
  /// [onAuthRequired] is provided and `false` otherwise.
  bool get effectivePauseSyncOnAuthError =>
      pauseSyncOnAuthError ?? (onAuthRequired != null);

  /// Creates a new [SynquillStorageConfig].
  const SynquillStorageConfig({
    this.dio,
    this.foregroundQueueConcurrency = 1,
    this.backgroundQueueConcurrency = 2,
    this.defaultSavePolicy = DataSavePolicy.localFirst,
    this.defaultLoadPolicy = DataLoadPolicy.localThenRemote,
    this.initialRetryDelay = const Duration(seconds: 2),
    this.maxRetryDelay = const Duration(minutes: 30),
    this.backoffMultiplier = 2.0,
    this.jitterPercent = 0.2, // ±20% jitter
    this.maxRetryAttempts = 50,
    this.foregroundPollInterval = const Duration(seconds: 5),
    this.backgroundPollInterval = const Duration(minutes: 5),
    this.minRetryDelay = const Duration(seconds: 1),
    this.recordRequestBody = false,
    this.recordResponseBody = false,
    this.recordRequestHeaders = false,
    this.recordResponseHeaders = false,
    this.foregroundQueueCapacityTimeout = const Duration(seconds: 10),
    this.loadQueueCapacityTimeout = const Duration(seconds: 5),
    this.backgroundQueueCapacityTimeout = const Duration(seconds: 2),
    this.queueCapacityCheckInterval = const Duration(milliseconds: 100),
    this.maximumNetworkTimeout = const Duration(seconds: 20),
    this.maxForegroundQueueCapacity = 50,
    this.maxLoadQueueCapacity = 50,
    this.maxBackgroundQueueCapacity = 50,
    this.pauseSyncOnAuthError,
    this.onAuthRequired,
  });
}

/// Main class for interacting with the synced data storage.
///
/// This class must be initialized before use by calling [SynquillStorage.init].
class SynquillStorage {
  static final SynquillStorage _facade = SynquillStorage._();
  static _SynquillRuntime? _runtime;
  static Future<void>? _initFuture;
  static GeneratedDatabase? _initializingDatabase;
  static SynquillStorageConfig? _configForTesting;

  /// Default logger — initialized once as a static final to prevent
  /// listener accumulation on re-initialization cycles (e.g. in tests).
  static final Logger _defaultLogger = Logger('SynquillStorage')
    ..onRecord.listen((record) {
      developer.log(
        record.message,
        time: DateTime.now(),
        name: record.loggerName,
        level: record.level.value,
        error: record.error,
        stackTrace: record.stackTrace,
      );
    });

  /// Private constructor.
  SynquillStorage._();

  static const String _notInitializedMessage =
      'SynquillStorage has not been initialized. '
      'Call SynquillStorage.init() first.';

  static T _requireInitialized<T>(T? value, String componentName) {
    assert(componentName.isNotEmpty);
    if (value == null) {
      throw StateError(_notInitializedMessage);
    }
    return value;
  }

  static _SynquillRuntime _requireRuntime() =>
      _requireInitialized(_runtime, 'runtime');

  /// Returns the singleton instance of [SynquillStorage].
  ///
  /// Throws [StateError] if [init] has not been called.
  static SynquillStorage get instance {
    _requireRuntime();
    return _facade;
  }

  /// Returns the global configuration.
  ///
  /// Returns null if [init] has not been called or no config was provided.
  static SynquillStorageConfig? get config =>
      _runtime?.config ?? _configForTesting;

  /// Returns the global database instance.
  ///
  /// Throws [StateError] if [init] has not been called.
  static GeneratedDatabase get database =>
      _requireInitialized(_runtime?.database, 'database');

  /// Returns the global logger instance.
  ///
  /// Throws [StateError] if [init] has not been called.
  static Logger get logger => _requireInitialized(_runtime?.logger, 'logger');

  /// Returns the global queue manager instance.
  ///
  /// Throws [StateError] if [init] has not been called.
  static RequestQueueManager get queueManager =>
      _requireInitialized(_runtime?.queueManager, 'queueManager');

  /// Returns the global retry executor instance.
  ///
  /// Throws [StateError] if [init] has not been called.
  static RetryExecutor get retryExecutor =>
      _requireInitialized(_runtime?.retryExecutor, 'retryExecutor');

  /// Returns the global dependency resolver instance.
  ///
  /// Throws [StateError] if [init] has not been called.
  static DependencyResolver get dependencyResolver =>
      _requireInitialized(_runtime?.dependencyResolver, 'dependencyResolver');

  /// Returns the global background sync manager instance.
  ///
  /// Throws [StateError] if [init] has not been called.
  static BackgroundSyncManager get backgroundSyncManager => _requireInitialized(
        _runtime?.backgroundSyncManager,
        'backgroundSyncManager',
      );

  /// Returns the global sync queue DAO instance.
  ///
  /// Throws [StateError] if [init] has not been called.
  static SyncQueueDao get syncQueueDao =>
      _requireInitialized(_runtime?.syncQueueDao, 'syncQueueDao');

  /// Checks if the device currently has an internet connection.
  ///
  /// Returns true if internet connection is available, false otherwise.
  ///
  /// Uses the connectivity checker function if provided, otherwise returns
  /// the last known status from the connectivity stream, or true if neither
  /// is available.
  ///
  /// If [init] has not been called, returns false.
  static Future<bool> get isConnected async {
    final runtime = _runtime;
    if (runtime == null) {
      return false;
    }

    return runtime.isConnected;
  }

  /// Whether background sync is currently paused due to an authentication
  /// error (D4) or an explicit [pauseSync] call.
  static bool get isAuthPaused =>
      _runtime?.retryExecutor?.isAuthPaused ?? false;

  /// Pauses background sync until [resumeSync] is called (D4).
  static void pauseSync() {
    retryExecutor.pauseSync();
  }

  /// Resumes background sync after authentication has been refreshed (D4).
  static void resumeSync() {
    retryExecutor.resumeSync();
  }

  /// Initializes the synced storage system.
  ///
  /// This method must be called once before any other operations.
  ///
  /// - [database]: The Drift database instance to use for local storage.
  /// - [config]: Optional configuration for the storage system.
  /// - [logger]: Optional custom logger implementation.
  /// - [initializeFn]: Optional function to call after database setup.
  ///   This should typically be the generated
  ///   `initializeSynquillStorage` function.
  /// - [connectivityStream]: Optional stream that emits connectivity status.
  ///   When provided, the system will listen to this stream and handle
  ///   connectivity changes automatically.
  /// - [connectivityChecker]: Optional function to check current connectivity.
  ///   Used by the [isConnected] getter when available.
  /// - [enableInternetMonitoring]: Whether to enable internet connection
  ///   monitoring. Defaults to true. Can be set to false for testing.
  static Future<void> init({
    required GeneratedDatabase database,
    SynquillStorageConfig? config,
    Logger? logger,
    void Function(GeneratedDatabase)? initializeFn,
    Stream<bool>? connectivityStream,
    Future<bool> Function()? connectivityChecker,
    bool enableInternetMonitoring = true,
  }) async {
    final inFlight = _initFuture;
    if (inFlight != null) {
      if (!identical(database, _initializingDatabase)) {
        throw StateError(
          'SynquillStorage.init() is already in progress with a different '
          'database instance.',
        );
      }
      return inFlight;
    }

    if (_runtime != null) {
      if (identical(database, _runtime!.database)) {
        _runtime!.logger.info('SynquillStorage already initialized');
        return;
      }
      throw StateError(
        'SynquillStorage is already initialized with a different database '
        'instance. Call SynquillStorage.close() before re-initializing.',
      );
    }

    final initCompleter = Completer<void>();
    _initFuture = initCompleter.future;
    _initializingDatabase = database;

    final runtime = _SynquillRuntime(
      database: database,
      config: config ?? const SynquillStorageConfig(),
      logger: logger ?? _defaultLogger,
    );
    // Publish _runtime before starting background services (D5b).
    _runtime = runtime;

    try {
      await SynquillMigrations.migrateInternalTables(database);
      await runtime.initialize(
        initializeFn: initializeFn,
        connectivityStream: connectivityStream,
        connectivityChecker: connectivityChecker,
        enableInternetMonitoring: enableInternetMonitoring,
      );
      initCompleter.complete();
    } catch (error, stackTrace) {
      try {
        await runtime.close();
      } catch (cleanupError, cleanupStackTrace) {
        runtime.logger.warning(
          'Failed to clean up resources after initialization failure',
          cleanupError,
          cleanupStackTrace,
        );
      } finally {
        _runtime = null;
        _configForTesting = null;
        _resetGlobalProviders();
      }
      initCompleter.completeError(error, stackTrace);
      // Prevent unhandled error if no concurrent caller awaited initCompleter.
      unawaited(initCompleter.future.catchError((Object _) {}));
      Error.throwWithStackTrace(error, stackTrace);
    } finally {
      _initFuture = null;
      _initializingDatabase = null;
    }
  }

  /// Completely obliterates all local storage data.
  ///
  /// This method is destructive and irreversible. It will:
  /// - Clear all request queues (foreground, load, background)
  /// - Cancel any network tasks in progress
  /// - Remove all sync queue tasks and data
  /// - Clear all cached repository instances
  /// - Truncate all local database tables for all repositories
  /// - Reset background sync state and timers
  ///
  /// This is intended for scenarios like user logout, data reset,
  /// or when you need to completely start fresh with local storage.
  ///
  /// ⚠️ **WARNING**: This operation cannot be undone. All local data
  /// will be permanently lost.
  ///
  /// The method preserves the SynquillStorage initialization state,
  /// so the system remains functional after calling this method.
  ///
  /// Throws [StateError] if [SynquillStorage] has not been initialized.
  ///
  /// Example:
  /// ```dart
  /// // Complete data reset (e.g., user logout)
  /// await SynquillStorage.instance.obliterateLocalStorage();
  /// ```
  Future<void> obliterateLocalStorage() async {
    final runtime = _requireRuntime();

    runtime.logger.warning('Starting obliteration of all local storage data');

    try {
      // 0. Stop realtime subscriptions before mutating local storage.
      runtime.logger.info('Disposing realtime subscriptions');
      await runtime.repositoryRegistry.disposeCachedRealtimeSubscriptions();

      // 1. Stop RetryExecutor and reset auth-pause state + ID mappings.
      if (runtime.retryExecutor != null) {
        await runtime.retryExecutor!.stop();
        runtime.retryExecutor!.resumeSync();
      }
      IdNegotiationService.clearTemporaryIdMappings();

      // 2. Clear all request queues to prevent any pending operations.
      runtime.logger.info('Clearing all request queues');
      try {
        await runtime.queueManager?.clearQueuesOnDisconnect();
      } catch (e) {
        if (e is! QueueCancelledException) {
          runtime.logger.warning('Unexpected error while clearing queues: $e');
          rethrow;
        }
        runtime.logger.info('Request queues cleared (tasks cancelled)');
      }

      // 3. Reset background sync manager to stop any running sync operations.
      runtime.logger.info('Resetting background sync manager');
      await BackgroundSyncManager.reset();

      // 4. Clear sync queue and all model data atomically in reverse
      // dependency order (children before parents) without swallowing errors.
      runtime.logger.info(
        'Clearing sync queue and model data (atomic transaction)',
      );
      await runtime.database.transaction(() async {
        await _clearSyncQueueData();
        await _truncateAllRepositoryData();
      });

      // 5. Clear all cached repository instances (but preserve registrations).
      runtime.logger.info('Clearing cached repository instances');
      runtime.repositoryRegistry.clearInstances();

      runtime.logger.warning(
        'Local storage obliteration completed successfully',
      );
    } catch (e, stackTrace) {
      runtime.logger.severe(
        'Error during local storage obliteration: $e',
        e,
        stackTrace,
      );
      rethrow;
    } finally {
      // Do not restart background services if storage was closed concurrently.
      if (!runtime._isClosed && identical(_runtime, runtime)) {
        runtime.logger.info('Re-initializing background sync manager');
        await runtime.initializeBackgroundSync();
        runtime.retryExecutor?.start();
      }
    }
  }

  /// Clears all sync queue data from the database.
  static Future<void> _clearSyncQueueData() async {
    final runtime = _requireRuntime();
    final count = await runtime.syncQueueDao!.deleteAllTasks();
    runtime.logger.info('Cleared $count sync queue tasks');
  }

  /// Truncates local storage data for all registered repositories in reverse
  /// dependency order (children before parents).
  static Future<void> _truncateAllRepositoryData() async {
    final runtime = _requireRuntime();
    final repositoryTypeNames =
        runtime.repositoryRegistry.getAllRegisteredTypeNames().toList();

    // Sort descending by dependency level so child tables are truncated before
    // parent tables under PRAGMA foreign_keys = ON.
    repositoryTypeNames.sort((a, b) {
      final levelA = DependencyResolver.getDependencyLevel(a);
      final levelB = DependencyResolver.getDependencyLevel(b);
      final cmp = levelB.compareTo(levelA);
      return cmp != 0 ? cmp : a.compareTo(b);
    });

    runtime.logger.info(
      'Found ${repositoryTypeNames.length} registered repository types',
    );

    for (final typeName in repositoryTypeNames) {
      final repository = runtime.repositoryRegistry.getByTypeName(typeName);
      if (repository != null) {
        await repository.truncateLocalStorage();
        runtime.logger.fine(
          'Truncated local storage for repository: $typeName',
        );
      } else {
        runtime.logger.warning('Repository not found for type: $typeName');
      }
    }

    runtime.logger.info('Completed truncation for all repositories');
  }

  /// Closes the synced storage system and releases all resources.
  ///
  /// This method resets the singleton instance, closes the database,
  /// and cancels connectivity monitoring. After calling this method,
  /// [init] must be called again before using the storage system.
  static Future<void> close() async {
    final runtime = _runtime;
    if (runtime != null) {
      try {
        await runtime.close();
      } finally {
        _runtime = null;
        _configForTesting = null;
      }
      return;
    }

    _configForTesting = null;
    _resetGlobalProviders();
  }

  static void _resetGlobalProviders() {
    DatabaseProvider.reset();
    SynquillRepositoryProvider.resetAll();
    DependencyResolver.clearDependencies();
    ModelInfoRegistryProvider.reset();
  }

  /// Sets the configuration for testing purposes without full initialization.
  ///
  /// This method is primarily intended for testing purposes.
  static void setConfigForTesting(SynquillStorageConfig config) {
    final runtime = _runtime;
    if (runtime != null) {
      runtime.config = config;
    } else {
      _configForTesting = config;
    }
  }

  /// Retrieves a repository instance by model type string name.
  ///
  /// This method allows lookup of repositories when only the string model type
  /// name is known (e.g., from sync queue operations or runtime lookups).
  ///
  /// - [modelTypeName]: The string name of the model type
  ///  (e.g., 'User', 'Todo')
  ///
  /// Returns the repository instance for the given model type, or null if no
  /// repository is registered for that type.
  ///
  /// Throws [StateError] if [SynquillStorage] has not been initialized.
  ///
  /// Example:
  /// ```dart
  /// // Get repository by string model name
  /// final userRepo = SynquillStorage.instance.getRepositoryByName('User');
  /// if (userRepo != null) {
  ///   // Use the repository
  /// }
  /// ```
  SynquillRepositoryBase<SynquillDataModel<dynamic>>? getRepositoryByName(
    String modelTypeName,
  ) {
    return _requireRuntime().getRepositoryByName(modelTypeName);
  }

  /// Gets a strongly-typed repository for the specified model type.
  ///
  /// This method provides compile-time type safety by returning the
  /// concrete repository type (e.g., UserRepository) rather than the
  /// base type. The method will return the correct repository type
  /// based on the model type provided.
  ///
  /// Type parameter [T] must extend [SynquillDataModel] and represents
  /// the model type for which to retrieve the repository.
  ///
  /// Example:
  /// ```dart
  /// // Get strongly-typed repository - returns UserRepository
  /// final userRepo = storage.getRepository<User>();
  /// final user = await userRepo.findOne("user_id");
  /// ```
  SynquillRepositoryBase<T> getRepository<T extends SynquillDataModel<T>>() {
    return _requireRuntime().getRepository<T>();
  }

  /// Triggers background sync tasks to be processed immediately.
  ///
  /// This method is used to manually trigger the processing of pending sync
  /// queue items, typically from an app lifecycle hook, a background isolate,
  /// or an external scheduler callback configured by the app.
  ///
  /// It will process all due tasks in the sync queue using the retry executor.
  /// It does not register or schedule platform background jobs.
  ///
  /// Throws [StateError] if [SynquillStorage] has not been initialized.
  ///
  /// Example:
  /// ```dart
  /// // Trigger background sync processing
  /// await SynquillStorage.instance.processBackgroundSyncTasks();
  /// ```
  Future<void> processBackgroundSyncTasks({bool forceSync = false}) async {
    await _requireRuntime().processBackgroundSyncTasks(forceSync: forceSync);
  }

  /// Static method to trigger queued sync processing without an instance.
  ///
  /// This is useful for background isolates and external scheduler callbacks
  /// where you might not have easy access to the instance but need to trigger
  /// sync processing.
  ///
  /// Throws [StateError] if [SynquillStorage] has not been initialized.
  ///
  /// Example:
  /// ```dart
  /// // Trigger background sync from background isolate
  /// await SynquillStorage.processBackgroundSync();
  /// ```
  @pragma('vm:entry-point')
  static Future<void> processBackgroundSync() async {
    await instance.processBackgroundSyncTasks();
  }

  /// Initializes SynquillStorage in a background isolate.
  ///
  ///
  /// This method is designed to be called from background isolates to set up
  /// the minimal SynquillStorage infrastructure needed for sync operations.
  ///
  /// It's a lightweight initialization that doesn't set up UI-related features
  /// like connectivity monitoring, but provides access to the database,
  /// retry executor, and sync queue operations.
  ///
  /// [database] The database instance to use in the background isolate.
  /// [config] Optional configuration for the storage system.
  /// [logger] Optional logger for background operations.
  /// [initializeFn] Optional initialization function for repository setup.
  ///
  /// Example usage in a background isolate started by app-owned scheduler code:
  /// ```dart
  /// // In a Workmanager, BGTaskScheduler, or equivalent callback.
  /// await SynquillStorage.initForBackgroundIsolate(
  ///   database: myDatabase,
  ///   config: SynquillStorageConfig(),
  ///   initializeFn: initializeSynquillStorage,
  /// );
  ///
  /// // Now you can trigger sync
  /// await SynquillStorage.processBackgroundSync();
  /// ```
  @pragma('vm:entry-point')
  static Future<void> initForBackgroundIsolate({
    required GeneratedDatabase database,
    SynquillStorageConfig? config,
    Logger? logger,
    void Function(GeneratedDatabase)? initializeFn,
  }) async {
    // Initialize SynquillStorage without connectivity monitoring
    // for background use
    await init(
      database: database,
      config: config,
      logger: logger,
      initializeFn: initializeFn,
      enableInternetMonitoring: false,
    );

    final backgroundLogger = logger ?? Logger('BackgroundSyncIsolate');
    backgroundLogger.info('SynquillStorage initialized for background isolate');
  }

  /// Switches the retry executor to background mode for battery optimization.
  ///
  /// This method should be called when the app enters background mode
  /// to reduce polling frequency and conserve battery.
  ///
  /// Throws [StateError] if [SynquillStorage] has not been initialized.
  @pragma('vm:entry-point')
  static void enableBackgroundMode() {
    _requireInitialized(
      _runtime?.backgroundSyncManager,
      'backgroundSyncManager',
    );
    _runtime!.enableBackgroundMode();
  }

  /// Switches the retry executor to foreground mode for active use.
  ///
  /// This method should be called when the app returns to foreground
  /// to increase polling frequency for better responsiveness.
  ///
  /// Throws [StateError] if [SynquillStorage] has not been initialized.
  @pragma('vm:entry-point')
  static void enableForegroundMode({bool forceSync = false}) {
    _requireInitialized(
      _runtime?.backgroundSyncManager,
      'backgroundSyncManager',
    );
    _runtime!.enableForegroundMode(forceSync: forceSync);
  }
}
