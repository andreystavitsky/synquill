import 'dart:async';
import 'package:drift/drift.dart';
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:synquill/src/adapters/api_adapter.dart';
import 'package:synquill/src/core/repository_mixins/repository_delete_operations.dart';
import 'package:synquill/src/core/repository_mixins/repository_local_operations.dart';
import 'package:synquill/src/core/repository_mixins/repository_query_operations.dart';
import 'package:synquill/src/core/repository_mixins/repository_realtime_operations.dart';
import 'package:synquill/src/core/repository_mixins/repository_remote_operations.dart';
import 'package:synquill/src/core/repository_mixins/repository_save_operations.dart';
import 'package:synquill/src/core/repository_mixins/repository_sync_operations.dart';
import 'package:synquill/src/core/repository_mixins/repository_types.dart';
import 'package:synquill/src/core/synquill_data_model.dart';
import 'package:synquill/src/core/synquill_repository_provider.dart';
import 'package:synquill/src/core/synquill_storage.dart';
import 'package:synquill/src/runtime/request_queue.dart';

/// Base class for synchronized repositories.
///
/// This class provides the core functionality for repositories that
/// synchronize data between a local database and a remote API.
abstract class SynquillRepositoryBase<T extends SynquillDataModel<T>>
    with
        RepositoryLocalOperations<T>,
        RepositoryRemoteOperations<T>,
        RepositorySyncOperations<T>,
        RepositoryDeleteOperations<T>,
        RepositoryRealtimeOperations<T>,
        RepositoryQueryOperations<T>,
        RepositorySaveOperations<T> {
  /// The database connection.
  @override
  final GeneratedDatabase db;

  /// The logger for this repository.
  @override
  late final Logger log;

  /// The queue manager for handling API operations.
  late final RequestQueueManager _queueManager;

  /// Whether this repository created and owns [_queueManager].
  late final bool _ownsQueueManager;

  /// The stream controller for repository change events.
  final StreamController<RepositoryChange<T>> _changeController =
      StreamController<RepositoryChange<T>>.broadcast();

  Future<void>? _disposeFuture;

  /// Creates a new synchronized repository.
  SynquillRepositoryBase(this.db) {
    log = Logger('SynquillRepository<${T.toString()}>');
    try {
      _queueManager = SynquillStorage.queueManager;
      _ownsQueueManager = false;
    } catch (_) {
      // For tests or when SynquillStorage is not initialized
      _queueManager = RequestQueueManager(config: SynquillStorage.config);
      _ownsQueueManager = true;
    }
  }

  /// A broadcast stream of [RepositoryChange] events that notifies
  /// listeners when a repository item is created, updated, deleted,
  /// or when an error occurs.
  ///
  /// Events are emitted by repository mixins using [changeController].
  /// Subscribe to this stream to react to local data changes,
  /// update UI, trigger side-effects, or coordinate sync.
  ///
  /// Emits:
  /// - [RepositoryChangeType.created]: when a new item is inserted.
  /// - [RepositoryChangeType.updated]: when an item is modified.
  /// - [RepositoryChangeType.deleted]: when an item is removed.
  /// - [RepositoryChangeType.error]: when an operation fails.
  ///
  /// Example:
  /// ```dart
  /// repository.changes.listen((change) {
  ///   switch (change.type) {
  ///     case RepositoryChangeType.created:
  ///       // handle new item
  ///       break;
  ///     case RepositoryChangeType.updated:
  ///       // handle update
  ///       break;
  ///     case RepositoryChangeType.deleted:
  ///       // handle deletion
  ///       break;
  ///     case RepositoryChangeType.error:
  ///       // handle error
  ///       break;
  ///   }
  /// });
  /// ```
  Stream<RepositoryChange<T>> get changes => _changeController.stream;

  /// Safely emits a [RepositoryChange] event if [changeController] is still
  /// open.
  @override
  void emitChange(RepositoryChange<T> change) {
    if (!_changeController.isClosed) {
      _changeController.add(change);
    }
  }

  /// Gets the stream controller for emitting change events.
  /// This is used by the mixins to emit change events.
  @override
  @protected
  StreamController<RepositoryChange<T>> get changeController =>
      _changeController;

  /// Gets the queue manager for this repository.
  /// This is used by the mixins for sync operations.
  @override
  @protected
  RequestQueueManager get queueManager => _queueManager;

  /// Gets the default save policy from global configuration.
  @override
  @protected
  DataSavePolicy get defaultSavePolicy {
    return SynquillStorage.config?.defaultSavePolicy ??
        DataSavePolicy.localFirst;
  }

  /// Gets the default load policy from global configuration.
  @override
  @protected
  DataLoadPolicy get defaultLoadPolicy {
    return SynquillStorage.config?.defaultLoadPolicy ??
        DataLoadPolicy.localThenRemote;
  }

  /// Gets the API adapter for this repository.
  /// This needs to be implemented by the concrete generated repository.
  @override
  @protected
  ApiAdapterBase<T> get apiAdapter => throw UnimplementedError(
        'apiAdapter getter must be implemented by subclasses',
      );

  /// Finds an item by ID.
  /// Whether this repository is local-only (no remote sync).
  @override
  bool get localOnly;

  /// Disposes of resources used by this repository asynchronously.
  ///
  /// Idempotent: concurrent or repeated calls share the same future.
  Future<void> disposeAsync({bool includeRealtime = true}) {
    return _disposeFuture ??= _disposeInOrder(includeRealtime: includeRealtime);
  }

  /// Disposes of resources used by this repository.
  ///
  /// Preserves synchronous `void` signature for backwards compatibility;
  /// prefer awaiting [disposeAsync] when deterministic shutdown is required.
  void dispose() {
    unawaited(
      disposeAsync().catchError((Object error, StackTrace stackTrace) {
        log.warning(
          'Error disposing repository $runtimeType: $error',
          error,
          stackTrace,
        );
      }),
    );
  }

  /// Disposes realtime subscriptions owned by this repository.
  Future<void> disposeRealtime() {
    return disposeRealtimeSubscriptions();
  }

  /// Disposes the underlying API adapter if it has been initialized.
  ///
  /// Subclasses (including generated repositories) may override this to avoid
  /// eagerly instantiating lazy adapters during disposal.
  @protected
  FutureOr<void> disposeAdapterIfInitialized() {}

  Future<void> _disposeInOrder({bool includeRealtime = true}) async {
    if (includeRealtime) {
      await disposeRealtime();
    }
    if (!_changeController.isClosed) {
      await _changeController.close();
    }
    await disposeAdapterIfInitialized();
    if (_ownsQueueManager) {
      await _queueManager.dispose();
    }
  }
}
