import 'dart:async';
import 'package:queue/queue.dart';
import 'package:logging/logging.dart';
import 'package:synquill/src/core/exceptions.dart';
import 'package:synquill/src/core/repository_mixins/repository_types.dart';
import 'package:synquill/src/core/synquill_storage.dart';
import 'package:synquill/src/runtime/network_task.dart';

/// Queue types for different API operations.
enum QueueType {
  /// Foreground queue for remoteFirst write operations
  /// (parallel: 1, delay: 50ms).
  foreground,

  /// Load queue for localThenRemote load operations
  /// (parallel: 2, delay: 50ms).
  load,

  /// Background queue for localFirst sync operations
  /// (parallel: 1, delay: 100ms).
  background,
}

/// Manages multiple request queues for different types of API operations.
///
/// This class provides three independent queues with different concurrency
/// and delay settings optimized for different use cases:
/// - foregroundQueue: For remoteFirst save operations
/// - loadQueue: For remoteFirst load operations
/// - backgroundQueue: For localFirst sync operations
///
/// Features:
/// - Smart capacity management with queue-specific timeouts
/// - Duplicate detection via idempotency keys
/// - Connectivity-responsive queue clearing/restoration
///
class RequestQueueManager {
  final Map<QueueType, RequestQueue> _queues = {};
  final Map<QueueType, Map<String, NetworkTask>> _activeIdempotencyTasks = {};
  final SynquillStorageConfig _config;
  late final Logger _log;

  /// Maximum number of tasks per queue to prevent memory issues
  final Map<QueueType, int> _maxQueueCapacities;

  /// Timeout durations for waiting when queues are at capacity
  final Map<QueueType, Duration> _capacityWaitTimeouts;

  /// Polling interval when waiting for queue capacity
  final Duration _capacityCheckInterval;

  /// Creates a new RequestQueueManager with configured queues.
  RequestQueueManager({SynquillStorageConfig? config})
      : _config = config ?? const SynquillStorageConfig(),
        _maxQueueCapacities = {
          QueueType.foreground: config?.maxForegroundQueueCapacity ?? 50,
          QueueType.load: config?.maxLoadQueueCapacity ?? 50,
          QueueType.background: config?.maxBackgroundQueueCapacity ?? 50,
        },
        _capacityWaitTimeouts = {
          QueueType.foreground: config?.foregroundQueueCapacityTimeout ??
              const Duration(seconds: 10),
          QueueType.load:
              config?.loadQueueCapacityTimeout ?? const Duration(seconds: 5),
          QueueType.background: config?.backgroundQueueCapacityTimeout ??
              const Duration(seconds: 2),
        },
        _capacityCheckInterval = config?.queueCapacityCheckInterval ??
            const Duration(milliseconds: 100) {
    _log = Logger('RequestQueueManager');

    _createQueues();

    // Initialize idempotency key tracking.
    for (final queueType in QueueType.values) {
      _activeIdempotencyTasks[queueType] = <String, NetworkTask>{};
    }

    _log.info('RequestQueueManager initialized with 3 queues');
  }

  /// Enqueues a NetworkTask to the appropriate queue.
  ///
  /// [task] The NetworkTask to enqueue.
  /// [queueType] The type of queue to use. If not specified,
  /// defaults based on operation.
  ///
  /// Returns the task result or throws an exception if:
  /// - Queue remains at capacity after timeout
  ///   (10s foreground, 5s load, 2s background)
  /// - Task is a duplicate (same idempotency key)
  /// - Device is offline for remoteFirst operations
  Future<T> enqueueTask<T>(NetworkTask<T> task, {QueueType? queueType}) async {
    queueType ??= _getDefaultQueueType(task);
    final queue = _queues[queueType]!;
    final idempotencyTasks = _activeIdempotencyTasks[queueType]!;

    // Check for duplicate idempotency key FIRST (before capacity check)
    // This prevents race conditions in idempotency key handling
    if (idempotencyTasks.containsKey(task.idempotencyKey)) {
      final message =
          'Duplicate task with idempotency key: ${task.idempotencyKey}';
      _log.fine(message);
      throw DuplicateSyncTaskException(message);
    }

    // Track idempotency key immediately to prevent race conditions
    idempotencyTasks[task.idempotencyKey] = task;

    var taskStarted = false;
    try {
      // Check capacity limit with wait-based strategy
      await _waitForQueueCapacity(queue, queueType);

      // For remoteFirst operations, check connectivity
      if (_isRemoteFirstOperation(queueType) &&
          !await SynquillStorage.isConnected) {
        const message = 'Cannot perform remoteFirst operation while offline';
        _log.warning(message);
        throw OfflineException(message);
      }

      if (queue.isDisposed || !identical(_queues[queueType], queue)) {
        throw QueueCancelledException();
      }

      _log.fine('Enqueueing $task to ${queueType.name} queue');

      // Track the task for cancellation purposes
      queue._pendingTasks.add(task);
      _releaseCancelledIdempotencyKey(task, idempotencyTasks);

      final result = await queue.addTask<T>(() async {
        queue._activeTasks.add(task);
        taskStarted = true;
        try {
          // Execute the task and return the result directly
          // The task.execute() will handle exceptions internally
          await task.execute();
          // task.future is now completed, await it to get the result
          return await task.future;
        } finally {
          // Remove from active and pending tasks when completed
          queue._activeTasks.remove(task);
          queue._pendingTasks.remove(task);
        }
      }, taskName: task.toString());

      return result;
    } on StateError {
      if (!taskStarted &&
          (queue.isDisposed || !identical(_queues[queueType], queue))) {
        throw QueueCancelledException();
      }
      rethrow;
    } finally {
      queue._activeTasks.remove(task);
      queue._pendingTasks.remove(task);
      _releaseIdempotencyKeyAfterSettlement(task, idempotencyTasks);
    }
  }

  /// Determines the default queue type for a NetworkTask.
  QueueType _getDefaultQueueType(NetworkTask task) {
    // Background sync operations go to background queue
    // Immediate operations go to foreground or load queue based on operation
    switch (task.operation) {
      case SyncOperation.create:
      case SyncOperation.update:
      case SyncOperation.delete:
        // These could be foreground or background depending on context
        // For now, default to foreground
        return QueueType.foreground;
      case SyncOperation.read:
        // Read operations are routed to the load queue, which is optimized for
        // parallel, stateless fetches. Unlike the foreground queue (used for
        // writes), the load queue allows higher concurrency and is designed for
        // non-mutating operations that do not require strict ordering or
        // idempotency guarantees.
        // Read operations are typically load operations
        return QueueType.load;
    }
  }

  /// Checks if the queue type represents a remoteFirst operation.
  bool _isRemoteFirstOperation(QueueType queueType) {
    return queueType == QueueType.foreground || queueType == QueueType.load;
  }

  /// Waits for queue capacity to become available, with timeout based on
  /// queue type.
  ///
  /// This method polls the queue capacity at regular intervals until either:
  /// - Space becomes available in the queue
  /// - The timeout expires (throws SynquillStorageException)
  Future<void> _waitForQueueCapacity(
    RequestQueue queue,
    QueueType queueType,
  ) async {
    final maxCapacity = _maxQueueCapacities[queueType]!;

    if (queue.activeAndPendingTasks < maxCapacity) {
      return; // Capacity available immediately
    }

    final timeout = _capacityWaitTimeouts[queueType]!;
    final startTime = DateTime.now();

    _log.info(
      'Queue ${queueType.name} is at capacity ($maxCapacity tasks), '
      'waiting up to ${timeout.inSeconds}s for space',
    );

    while (DateTime.now().difference(startTime) < timeout) {
      await Future.delayed(_capacityCheckInterval);

      if (queue.activeAndPendingTasks < maxCapacity) {
        final waitTime = DateTime.now().difference(startTime);
        _log.fine(
          'Queue ${queueType.name} capacity became available after '
          '${waitTime.inMilliseconds}ms',
        );
        return;
      }
    }

    // Timeout expired - throw exception
    final waitTime = DateTime.now().difference(startTime);
    final message = 'Queue ${queueType.name} remained at capacity after '
        '${waitTime.inMilliseconds}ms timeout';
    _log.warning(message);
    throw QueueCapacityExceededException(message);
  }

  /// Gets statistics for all queues.
  Map<QueueType, QueueStats> getQueueStats() {
    return _queues.map(
      (type, queue) => MapEntry(
        type,
        QueueStats(
          activeAndPendingTasks: queue.activeAndPendingTasks,
          pendingTasks: queue.pendingTasks,
        ),
      ),
    );
  }

  /// Clears all queues when connectivity is lost.
  ///
  /// This is the preferred approach since the Queue package doesn't support
  /// pause/resume operations. Tasks remain in the sync_queue database
  /// and will be restored when connectivity returns.
  Future<void> clearQueuesOnDisconnect() async {
    _log.info('Clearing all request queues due to connectivity loss');

    await Future.wait(
      _queues.values.map((queue) async {
        try {
          await queue.dispose();
        } catch (e) {
          if (e is! QueueCancelledException) {
            // Only log non-cancellation exceptions as these are expected
            _log.warning('Error disposing queue: $e');
          }
          // QueueCancelledException is expected when cancelling queues
        }
      }),
    );

    // Give time for any async cleanup to complete
    await Future.delayed(const Duration(milliseconds: 20));

    _createQueues();

    _log.info('All queues cleared and recreated');
  }

  /// Restores queue processing when connectivity returns.
  ///
  /// This triggers the RetryExecutor to immediately process due tasks
  /// and fill queues based on priority: foreground → load → background.
  Future<void> restoreQueuesOnConnect() async {
    _log.info('Restoring queue processing due to connectivity return');

    try {
      final retryExecutor = SynquillStorage.retryExecutor;
      if (retryExecutor.isAuthPaused) {
        _log.info(
          'Skipping queue restoration while sync is paused for authentication',
        );
        return;
      }
      // Trigger immediate processing of due tasks
      await retryExecutor.processDueTasksNow();
      _log.info('Queue restoration completed');
    } catch (e, stackTrace) {
      _log.severe('Error during queue restoration', e, stackTrace);
    }
  }

  /// Waits for all queues to complete their current tasks.
  Future<void> joinAll() async {
    _log.info('Waiting for all queues to complete');
    await Future.wait(_queues.values.map((queue) => queue.join()));
    _log.info('All queues completed');
  }

  /// Disposes all queues.
  Future<void> dispose() async {
    _log.info('Disposing RequestQueueManager');
    await Future.wait(_queues.values.map((queue) => queue.dispose()));
    _queues.clear();
    _log.info('RequestQueueManager disposed');
  }

  void _createQueues() {
    for (final queueType in QueueType.values) {
      _queues[queueType] = _createQueue(queueType);
    }
  }

  RequestQueue _createQueue(QueueType queueType) {
    return switch (queueType) {
      QueueType.foreground => RequestQueue(
          parallelism: _config.foregroundQueueConcurrency,
          delay: const Duration(milliseconds: 50),
          name: 'ForegroundQueue',
        ),
      QueueType.load => RequestQueue(
          parallelism: 2,
          delay: const Duration(milliseconds: 50),
          name: 'LoadQueue',
        ),
      QueueType.background => RequestQueue(
          parallelism: _config.backgroundQueueConcurrency,
          delay: const Duration(milliseconds: 100),
          name: 'BackgroundQueue',
        ),
    };
  }

  void _releaseIdempotencyKeyAfterSettlement(
    NetworkTask task,
    Map<String, NetworkTask> idempotencyTasks,
  ) {
    if (!task.executionStarted || task.isExecutionSettled) {
      _removeOwnedIdempotencyKey(task, idempotencyTasks);
      return;
    }

    unawaited(
      task.executionSettled.whenComplete(
        () => _removeOwnedIdempotencyKey(task, idempotencyTasks),
      ),
    );
  }

  void _releaseCancelledIdempotencyKey(
    NetworkTask task,
    Map<String, NetworkTask> idempotencyTasks,
  ) {
    unawaited(
      task.future.then<void>((_) {}, onError: (_) {
        if (!task.isCancelled) {
          return;
        }

        unawaited(() async {
          var timedOut = false;
          await task.executionSettled.timeout(
            _config.maximumNetworkTimeout,
            onTimeout: () {
              timedOut = true;
            },
          );

          if (timedOut && !task.isExecutionSettled) {
            _log.warning(
              'Releasing cancelled idempotency key after '
              '${_config.maximumNetworkTimeout.inMilliseconds}ms without '
              'execution settlement: ${task.idempotencyKey}',
            );
          }

          _removeOwnedIdempotencyKey(task, idempotencyTasks);
        }());
      }),
    );
  }

  void _removeOwnedIdempotencyKey(
    NetworkTask task,
    Map<String, NetworkTask> idempotencyTasks,
  ) {
    if (identical(idempotencyTasks[task.idempotencyKey], task)) {
      idempotencyTasks.remove(task.idempotencyKey);
    }
  }
}

/// Statistics for a request queue.
class QueueStats {
  /// The total number of tasks that are currently active or pending
  final int activeAndPendingTasks;

  /// The number of tasks that are pending execution
  final int pendingTasks;

  /// Creates a new QueueStats instance
  const QueueStats({
    required this.activeAndPendingTasks,
    required this.pendingTasks,
  });

  @override
  String toString() => 'QueueStats(active+pending: $activeAndPendingTasks, '
      'pending: $pendingTasks)';
}

/// A queue for managing sequential execution of network operations.
///
/// This class wraps the `package:queue` to provide a configurable concurrency
/// for tasks. It ensures that network requests can be processed in a controlled
/// manner, respecting order and concurrency limits.
class RequestQueue {
  final Queue _queue;
  final Logger _log;
  bool _isDisposed = false;

  /// Set to track pending NetworkTask instances for cancellation
  final Set<NetworkTask> _pendingTasks = <NetworkTask>{};

  /// Set to track currently executing NetworkTask instances
  final Set<NetworkTask> _activeTasks = <NetworkTask>{};

  /// Whether this queue has been disposed.
  bool get isDisposed => _isDisposed;

  /// Creates a new [RequestQueue].
  ///
  /// [parallelism] specifies the maximum number of concurrent operations.
  /// Defaults to 1, ensuring sequential execution.
  /// [name] is an optional name for the logger associated with this queue.
  RequestQueue({int parallelism = 1, String? name, Duration? delay})
      : _queue = Queue(parallel: parallelism, delay: delay),
        _log = (() {
          try {
            return SynquillStorage.logger;
          } catch (_) {
            return Logger(name ?? 'RequestQueue');
          }
        })();

  /// Adds a new asynchronous [operation] to the queue.
  ///
  /// The [operation] will be executed when its turn comes according to the
  /// queue's concurrency settings.
  ///
  /// Returns a [Future] that completes with the result of the [operation].
  /// If the [operation] throws an error, the returned [Future] will also
  /// complete with that error.
  ///
  /// [taskName] is an optional descriptive name for the task, used for logging.
  Future<T> addTask<T>(
    Future<T> Function() operation, {
    String? taskName,
  }) async {
    final description = taskName ?? 'Unnamed Task';
    _log.fine('Adding task "$description" to the queue.');
    try {
      // Ensure the operation is properly cast for the queue.
      final result = await _queue.add<T>(operation);

      _log.finer('Task "$description" completed successfully.');
      return result;
    } catch (e, s) {
      _log.warning('Task "$description" failed.', e, s);
      rethrow;
    }
  }

  /// Returns the number of tasks currently active or waiting in the queue.
  int get activeAndPendingTasks {
    final queueCount = _queue.remainingItemCount;
    final trackedCount = _pendingTasks.length;
    return queueCount > trackedCount ? queueCount : trackedCount;
  }

  /// Returns the number of tasks waiting in the queue (not yet executing).
  int get pendingTasks {
    final waiting = activeAndPendingTasks - _activeTasks.length;
    return waiting > 0 ? waiting : 0;
  }

  /// Disposes of the queue.
  ///
  /// Synchronously marks the queue disposed, cancels all pending tasks,
  /// disposes the underlying queue, and awaits in-flight task settlement
  /// with a bounded timeout.
  Future<void> dispose({
    Duration settlementTimeout = const Duration(milliseconds: 200),
  }) async {
    if (_isDisposed) return;
    _isDisposed = true;
    _log.info('Disposing RequestQueue (remaining: $activeAndPendingTasks)...');

    // Synchronously cancel all tracked NetworkTask instances
    final tasksToCancel = List<NetworkTask>.from(_pendingTasks);
    for (final task in tasksToCancel) {
      try {
        task.cancel();
      } catch (e) {
        // Ignore exceptions during individual task cancellation
        _log.fine('Exception during task cancellation: $e');
      }
    }
    _pendingTasks.clear();
    _activeTasks.clear();

    try {
      _queue.dispose();
      _log.info('RequestQueue disposed.');
    } catch (e) {
      if (e is! QueueCancelledException) {
        _log.warning('Error disposing RequestQueue: $e');
        rethrow;
      }
      // QueueCancelledException is expected when cancelling pending tasks
      _log.info('RequestQueue disposed (pending tasks cancelled).');
    }

    if (tasksToCancel.isNotEmpty) {
      await Future.wait(
        tasksToCancel.map((t) => t.executionSettled),
      ).timeout(settlementTimeout, onTimeout: () => <void>[]);
    }
  }

  /// Waits for all currently enqueued tasks to complete.
  Future<void> join() async {
    _log.fine(
      'Waiting for all tasks to complete (join). '
      'Remaining: $activeAndPendingTasks',
    );
    if (activeAndPendingTasks == 0) {
      _log.fine('No tasks to wait for (join).');
      return; // Nothing to wait for
    }
    await _queue.onComplete;
    _log.fine('All tasks completed (join).');
  }
}
