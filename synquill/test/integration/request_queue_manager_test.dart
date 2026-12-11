// Tests for RequestQueueManager capacity management and timeout behaviour.
//
// These tests focus specifically on RequestQueueManager internals — per-queue
// capacity limits, per-queue timeouts, idempotency key lifecycle, and queue
// clearing — complementing the coarser capacity test in
// queue_system_integration_test.dart.

import 'dart:async';

import 'package:test/test.dart';
import 'package:synquill/synquill.dart';

import '../common/test_models.dart';
import '../common/mock_test_user_api_adapter.dart';
import '../common/test_user_repository.dart';

// ---------------------------------------------------------------------------
// Shared setUp helpers
// ---------------------------------------------------------------------------

/// Very short timeouts so capacity-wait tests finish quickly.
const _quickConfig = SynquillStorageConfig(
  defaultSavePolicy: DataSavePolicy.localFirst,
  defaultLoadPolicy: DataLoadPolicy.localOnly,
  foregroundQueueConcurrency: 1,
  backgroundQueueConcurrency: 1,
  foregroundQueueCapacityTimeout: Duration(milliseconds: 150),
  loadQueueCapacityTimeout: Duration(milliseconds: 150),
  backgroundQueueCapacityTimeout: Duration(milliseconds: 150),
  queueCapacityCheckInterval: Duration(milliseconds: 10),
  // Small capacity so we can fill it cheaply.
  maxForegroundQueueCapacity: 5,
  maxLoadQueueCapacity: 5,
  maxBackgroundQueueCapacity: 5,
);

Future<void> _initStorage(TestDatabase db) async {
  final mockAdapter = MockApiAdapter();
  SynquillRepositoryProvider.register<TestUser>(
    (database) => TestUserRepository(database as TestDatabase, mockAdapter),
  );
  await SynquillStorage.init(
    database: db,
    config: _quickConfig,
    logger: null,
    enableInternetMonitoring: false,
  );
}

// ---------------------------------------------------------------------------
// Helpers for filling a queue
// ---------------------------------------------------------------------------

/// Enqueues [count] tasks on [queueType] that wait on [release].
List<Future<void>> _fillQueue(
  RequestQueueManager mgr,
  QueueType queueType,
  int count, {
  required Completer<void> release,
  String idPrefix = 'fill',
}) {
  final futures = <Future<void>>[];
  for (var i = 0; i < count; i++) {
    final task = NetworkTask<void>(
      exec: () => release.future,
      idempotencyKey: '$idPrefix-$i',
      operation: SyncOperation.create,
      modelType: 'TestModel',
      modelId: 'model-$i',
    );
    futures.add(mgr.enqueueTask(task, queueType: queueType));
  }
  return futures;
}

Future<void> _expectParallelStarts(
  RequestQueueManager mgr,
  QueueType queueType,
  int taskCount, {
  required String idPrefix,
}) async {
  final release = Completer<void>();
  final allStarted = Completer<void>();
  var started = 0;

  final futures = [
    for (var i = 0; i < taskCount; i++)
      mgr.enqueueTask(
        NetworkTask<void>(
          exec: () async {
            started++;
            if (started == taskCount) {
              allStarted.complete();
            }
            await release.future;
          },
          idempotencyKey: '$idPrefix-$i',
          operation: SyncOperation.create,
          modelType: 'ParallelModel',
          modelId: '$idPrefix-$i',
        ),
        queueType: queueType,
      ),
  ];

  try {
    await allStarted.future.timeout(const Duration(seconds: 1));
  } finally {
    if (!release.isCompleted) {
      release.complete();
    }
    await Future.wait(futures.map((future) => future.catchError((_) {})));
  }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

void main() {
  late TestDatabase database;

  setUp(() async {
    database = TestDatabase(NativeDatabase.memory());
    await _initStorage(database);
  });

  tearDown(() async {
    try {
      await SynquillStorage.close();
    } catch (_) {}
    TestUserRepository.clearLocal();
  });

  // ─────────────────────────────────────────────────────────────────────────
  group('Initialization', () {
    test('getQueueStats returns three queues all at zero', () {
      final stats = SynquillStorage.queueManager.getQueueStats();
      expect(stats, hasLength(3));
      expect(stats[QueueType.foreground]!.activeAndPendingTasks, equals(0));
      expect(stats[QueueType.load]!.activeAndPendingTasks, equals(0));
      expect(stats[QueueType.background]!.activeAndPendingTasks, equals(0));
    });
  });

  group('Configured concurrency', () {
    const config = SynquillStorageConfig(
      foregroundQueueConcurrency: 3,
      backgroundQueueConcurrency: 2,
    );

    test('starts configured foreground tasks in parallel', () async {
      final mgr = RequestQueueManager(config: config);
      try {
        await _expectParallelStarts(
          mgr,
          QueueType.foreground,
          3,
          idPrefix: 'foreground-parallel',
        );
      } finally {
        await mgr.dispose();
      }
    });

    test('starts configured background tasks in parallel', () async {
      final mgr = RequestQueueManager(config: config);
      try {
        await _expectParallelStarts(
          mgr,
          QueueType.background,
          2,
          idPrefix: 'background-parallel',
        );
      } finally {
        await mgr.dispose();
      }
    });

    test('recreated queues keep configured foreground parallelism', () async {
      final mgr = RequestQueueManager(config: config);
      try {
        await mgr.clearQueuesOnDisconnect();
        await _expectParallelStarts(
          mgr,
          QueueType.foreground,
          3,
          idPrefix: 'foreground-recreated',
        );
      } finally {
        await mgr.dispose();
      }
    });
  });

  // ─────────────────────────────────────────────────────────────────────────
  group('Capacity management – background queue', () {
    test(
        'throws SynquillStorageException when background queue is full '
        'and timeout expires', () async {
      final mgr = SynquillStorage.queueManager;
      final release = Completer<void>();
      // Fill the queue (capacity = 5) with blocked tasks.
      final futures = _fillQueue(
        mgr,
        QueueType.background,
        5,
        release: release,
        idPrefix: 'bg-cap',
      );
      await pumpEventQueue();

      try {
        // Next task should timeout (backgroundQueueCapacityTimeout = 150 ms).
        final overflow = NetworkTask<void>(
          exec: () => Future.value(),
          idempotencyKey: 'bg-overflow',
          operation: SyncOperation.create,
          modelType: 'TestModel',
          modelId: 'overflow',
        );

        await expectLater(
          mgr.enqueueTask(overflow, queueType: QueueType.background),
          throwsA(isA<SynquillStorageException>()),
        );
      } finally {
        if (!release.isCompleted) {
          release.complete();
        }
        // Drain the fill tasks to avoid interference with tearDown.
        for (final f in futures) {
          await f.catchError((_) {});
        }
      }
    });
  });

  // ─────────────────────────────────────────────────────────────────────────
  group('Capacity management – foreground queue', () {
    test(
        'throws SynquillStorageException when foreground queue is full '
        'and timeout expires', () async {
      final mgr = SynquillStorage.queueManager;
      final release = Completer<void>();
      final futures = _fillQueue(
        mgr,
        QueueType.foreground,
        5,
        release: release,
        idPrefix: 'fg-cap',
      );
      await pumpEventQueue();

      try {
        final overflow = NetworkTask<void>(
          exec: () => Future.value(),
          idempotencyKey: 'fg-overflow',
          operation: SyncOperation.create,
          modelType: 'TestModel',
          modelId: 'fg-overflow',
        );

        await expectLater(
          mgr.enqueueTask(overflow, queueType: QueueType.foreground),
          throwsA(isA<SynquillStorageException>()),
        );
      } finally {
        if (!release.isCompleted) {
          release.complete();
        }
        for (final f in futures) {
          await f.catchError((_) {});
        }
      }
    });
  });

  // ─────────────────────────────────────────────────────────────────────────
  group('Capacity management – load queue', () {
    test(
        'throws SynquillStorageException when load queue is full '
        'and timeout expires', () async {
      final mgr = SynquillStorage.queueManager;
      final release = Completer<void>();
      final futures = _fillQueue(
        mgr,
        QueueType.load,
        5,
        release: release,
        idPrefix: 'load-cap',
      );
      await pumpEventQueue();

      try {
        final overflow = NetworkTask<void>(
          exec: () => Future.value(),
          idempotencyKey: 'load-overflow',
          operation: SyncOperation.read,
          modelType: 'TestModel',
          modelId: 'load-overflow',
        );

        await expectLater(
          mgr.enqueueTask(overflow, queueType: QueueType.load),
          throwsA(isA<SynquillStorageException>()),
        );
      } finally {
        if (!release.isCompleted) {
          release.complete();
        }
        for (final f in futures) {
          await f.catchError((_) {});
        }
      }
    });
  });

  // ─────────────────────────────────────────────────────────────────────────
  group('Capacity freed before timeout', () {
    test('enqueue succeeds when a slot opens before the timeout', () async {
      final mgr = SynquillStorage.queueManager;
      final release = Completer<void>();

      final futures = _fillQueue(
        mgr,
        QueueType.background,
        5,
        release: release,
        idPrefix: 'free-cap',
      );

      // Let the queue fill.
      await pumpEventQueue();

      // This task starts waiting for capacity.
      final lateTask = NetworkTask<void>(
        exec: () => Future.value(),
        idempotencyKey: 'late-task',
        operation: SyncOperation.create,
        modelType: 'TestModel',
        modelId: 'late',
      );

      final lateFuture = mgr.enqueueTask(
        lateTask,
        queueType: QueueType.background,
      );
      await pumpEventQueue();

      // Release the blocked tasks so capacity frees up before timeout.
      release.complete();

      await expectLater(lateFuture, completes);

      await Future.wait(futures.map((f) => f.catchError((_) {})));
    });
  });

  // ─────────────────────────────────────────────────────────────────────────
  group('Idempotency key tracking', () {
    test(
        'duplicate idempotency key throws SynquillStorageException immediately',
        () async {
      final mgr = SynquillStorage.queueManager;
      final release = Completer<void>();

      final task1 = NetworkTask<void>(
        exec: () => release.future,
        idempotencyKey: 'dup-key',
        operation: SyncOperation.create,
        modelType: 'TestModel',
        modelId: 'dup-model',
      );

      final task2 = NetworkTask<void>(
        exec: () => Future.value(),
        idempotencyKey: 'dup-key', // same key
        operation: SyncOperation.create,
        modelType: 'TestModel',
        modelId: 'dup-model-2',
      );

      final f1 = mgr.enqueueTask(task1, queueType: QueueType.background);

      try {
        expect(
          () => mgr.enqueueTask(task2, queueType: QueueType.background),
          throwsA(isA<SynquillStorageException>()),
        );
      } finally {
        if (!release.isCompleted) {
          release.complete();
        }
        await f1.catchError((_) {});
      }
    });

    test('idempotency key is released after task completes successfully',
        () async {
      final mgr = SynquillStorage.queueManager;

      final task1 = NetworkTask<void>(
        exec: () => Future.value(),
        idempotencyKey: 'release-key',
        operation: SyncOperation.create,
        modelType: 'TestModel',
        modelId: 'release-model',
      );

      await mgr.enqueueTask(task1, queueType: QueueType.background);

      // Same key should now be usable.
      final task2 = NetworkTask<void>(
        exec: () => Future.value(),
        idempotencyKey: 'release-key',
        operation: SyncOperation.create,
        modelType: 'TestModel',
        modelId: 'release-model-2',
      );

      await expectLater(
        mgr.enqueueTask(task2, queueType: QueueType.background),
        completes,
      );
    });

    test('idempotency key is released after task throws', () async {
      final mgr = SynquillStorage.queueManager;

      final failingTask = NetworkTask<void>(
        exec: () => throw Exception('task failed'),
        idempotencyKey: 'fail-key',
        operation: SyncOperation.create,
        modelType: 'TestModel',
        modelId: 'fail-model',
      );

      await mgr
          .enqueueTask(failingTask, queueType: QueueType.background)
          .catchError((_) {});

      // Key must be released so the same key can be reused.
      final retryTask = NetworkTask<void>(
        exec: () => Future.value(),
        idempotencyKey: 'fail-key',
        operation: SyncOperation.create,
        modelType: 'TestModel',
        modelId: 'fail-model-retry',
      );

      await expectLater(
        mgr.enqueueTask(retryTask, queueType: QueueType.background),
        completes,
      );
    });
  });

  // ─────────────────────────────────────────────────────────────────────────
  group('clearQueuesOnDisconnect', () {
    test('clears all queues — all counters drop to zero', () async {
      // Run the entire test body in a zone so we can catch the async
      // QueueCancelledException that fires from the cancelled task's future
      // regardless of which microtask it arrives on.
      final capturedErrors = <dynamic>[];
      await runZonedGuarded(() async {
        final mgr = SynquillStorage.queueManager;

        final started = Completer<void>();
        final release = Completer<void>();

        // Enqueue a blocked task; we don't care if it completes or is
        // cancelled.
        mgr
            .enqueueTask(
              NetworkTask<void>(
                exec: () {
                  if (!started.isCompleted) {
                    started.complete();
                  }
                  return release.future;
                },
                idempotencyKey: 'clr-1',
                operation: SyncOperation.create,
                modelType: 'TestModel',
                modelId: 'clr-1',
              ),
              queueType: QueueType.background,
            )
            .ignore();

        try {
          await started.future;
          await mgr.clearQueuesOnDisconnect();
          await pumpEventQueue();

          final stats = mgr.getQueueStats();
          expect(stats[QueueType.foreground]!.activeAndPendingTasks, equals(0));
          expect(stats[QueueType.load]!.activeAndPendingTasks, equals(0));
          expect(stats[QueueType.background]!.activeAndPendingTasks, equals(0));
        } finally {
          if (!release.isCompleted) {
            release.complete();
          }
        }
      }, (e, _) => capturedErrors.add(e));

      // Only fail if we got an unexpected error type
      // (not QueueCancelledException).
      expect(
        capturedErrors,
        isEmpty,
        reason: 'Unexpected errors: $capturedErrors',
      );
    });

    test('new tasks can be enqueued immediately after clearing', () async {
      final mgr = SynquillStorage.queueManager;

      await runZonedGuarded(
        () => mgr.clearQueuesOnDisconnect(),
        (_, _) {},
      );

      final task = NetworkTask<void>(
        exec: () => Future.value(),
        idempotencyKey: 'post-clear',
        operation: SyncOperation.create,
        modelType: 'TestModel',
        modelId: 'post-clear',
      );

      await expectLater(
        mgr.enqueueTask(task, queueType: QueueType.background),
        completes,
      );
    });

    test('active opaque task keeps idempotency key until exec settles',
        () async {
      final capturedErrors = <dynamic>[];

      await runZonedGuarded(() async {
        final mgr = SynquillStorage.queueManager;
        final taskStarted = Completer<void>();
        final releaseTask = Completer<void>();

        final taskFuture = mgr.enqueueTask(
          NetworkTask<void>(
            exec: () async {
              taskStarted.complete();
              await releaseTask.future;
            },
            idempotencyKey: 'held-key',
            operation: SyncOperation.create,
            modelType: 'TestModel',
            modelId: 'held-model',
          ),
          queueType: QueueType.background,
        );

        await taskStarted.future;
        final clearFuture = mgr.clearQueuesOnDisconnect();
        await pumpEventQueue();

        try {
          final sameKeyTask = NetworkTask<void>(
            exec: () => Future.value(),
            idempotencyKey: 'held-key',
            operation: SyncOperation.create,
            modelType: 'TestModel',
            modelId: 'held-model-2',
          );

          await expectLater(
            mgr.enqueueTask(sameKeyTask, queueType: QueueType.background),
            throwsA(isA<SynquillStorageException>()),
          );
        } finally {
          if (!releaseTask.isCompleted) {
            releaseTask.complete();
          }
          await taskFuture.catchError((_) {});
          await clearFuture.catchError((_) {});
        }

        final settledTask = NetworkTask<void>(
          exec: () => Future.value(),
          idempotencyKey: 'held-key',
          operation: SyncOperation.create,
          modelType: 'TestModel',
          modelId: 'held-model-settled',
        );

        await expectLater(
          mgr.enqueueTask(settledTask, queueType: QueueType.background),
          completes,
        );
      }, (e, _) => capturedErrors.add(e));

      expect(
        capturedErrors,
        isEmpty,
        reason: 'Unexpected errors: $capturedErrors',
      );
    });

    test('cancelled opaque task releases idempotency key after timeout',
        () async {
      final capturedErrors = <dynamic>[];
      Object? bodyError;
      StackTrace? bodyStackTrace;

      await runZonedGuarded(() async {
        try {
          final mgr = RequestQueueManager(
            config: const SynquillStorageConfig(
              backgroundQueueConcurrency: 1,
              maximumNetworkTimeout: Duration(milliseconds: 50),
            ),
          );
          addTearDown(mgr.dispose);

          final firstStarted = Completer<void>();
          final releaseFirst = Completer<void>();
          final firstFuture = mgr.enqueueTask(
            NetworkTask<void>(
              exec: () async {
                firstStarted.complete();
                await releaseFirst.future;
              },
              idempotencyKey: 'timed-held-key',
              operation: SyncOperation.create,
              modelType: 'TestModel',
              modelId: 'timed-held-model',
            ),
            queueType: QueueType.background,
          );
          unawaited(firstFuture.catchError((_) {}));

          final retryStarted = Completer<void>();
          final releaseRetry = Completer<void>();
          Future<void>? retryFuture;

          try {
            await firstStarted.future;
            await mgr.clearQueuesOnDisconnect();
            await Future<void>.delayed(const Duration(milliseconds: 80));

            retryFuture = mgr.enqueueTask(
              NetworkTask<void>(
                exec: () async {
                  retryStarted.complete();
                  await releaseRetry.future;
                },
                idempotencyKey: 'timed-held-key',
                operation: SyncOperation.create,
                modelType: 'TestModel',
                modelId: 'timed-held-model-retry',
              ),
              queueType: QueueType.background,
            );
            unawaited(retryFuture.catchError((_) {}));

            await retryStarted.future.timeout(const Duration(seconds: 1));

            releaseFirst.complete();
            await firstFuture.catchError((_) {});

            final duplicateRetry = NetworkTask<void>(
              exec: () => Future.value(),
              idempotencyKey: 'timed-held-key',
              operation: SyncOperation.create,
              modelType: 'TestModel',
              modelId: 'timed-held-model-duplicate',
            );

            await expectLater(
              mgr.enqueueTask(duplicateRetry, queueType: QueueType.background),
              throwsA(isA<SynquillStorageException>()),
            );
          } finally {
            if (!releaseFirst.isCompleted) {
              releaseFirst.complete();
            }
            if (!releaseRetry.isCompleted) {
              releaseRetry.complete();
            }
            await firstFuture.catchError((_) {});
            await retryFuture?.catchError((_) {});
          }
        } catch (error, stackTrace) {
          bodyError = error;
          bodyStackTrace = stackTrace;
        }
      }, (error, stackTrace) {
        capturedErrors.add(error);
        bodyStackTrace ??= stackTrace;
      });

      if (bodyError != null) {
        Error.throwWithStackTrace(
          bodyError!,
          bodyStackTrace ?? StackTrace.current,
        );
      }

      expect(capturedErrors, isEmpty, reason: 'Unexpected errors in zone');
    });
  });

  // ─────────────────────────────────────────────────────────────────────────
  group('Default queue routing', () {
    test('create operation is routed to foreground queue', () async {
      final mgr = SynquillStorage.queueManager;
      final started = Completer<void>();
      final finish = Completer<void>();

      final task = NetworkTask<void>(
        exec: () {
          started.complete();
          return finish.future;
        },
        idempotencyKey: 'route-create',
        operation: SyncOperation.create,
        modelType: 'TestModel',
        modelId: 'route-create',
        // No explicit queueType — let routing decide.
      );

      final future = mgr.enqueueTask(task); // no queueType
      await started.future.timeout(const Duration(seconds: 2));

      final stats = mgr.getQueueStats();
      expect(
        stats[QueueType.foreground]!.activeAndPendingTasks,
        equals(1),
        reason: 'A create operation must be routed to the foreground queue',
      );
      expect(
        stats[QueueType.load]!.activeAndPendingTasks,
        equals(0),
        reason: 'A create operation must not be routed to the load queue',
      );

      finish.complete();
      await expectLater(future, completes);
    });

    test('read operation is routed to load queue', () async {
      final mgr = SynquillStorage.queueManager;
      final started = Completer<void>();
      final finish = Completer<void>();

      final task = NetworkTask<void>(
        exec: () {
          started.complete();
          return finish.future;
        },
        idempotencyKey: 'route-read',
        operation: SyncOperation.read,
        modelType: 'TestModel',
        modelId: 'route-read',
      );

      // Read ops go to the load queue via _getDefaultQueueType.
      final future = mgr.enqueueTask(task); // no queueType
      await started.future.timeout(const Duration(seconds: 2));

      final stats = mgr.getQueueStats();
      expect(
        stats[QueueType.load]!.activeAndPendingTasks,
        equals(1),
        reason: 'A read operation must be routed to the load queue',
      );
      expect(
        stats[QueueType.foreground]!.activeAndPendingTasks,
        equals(0),
        reason: 'A read operation must not be routed to the foreground queue',
      );

      finish.complete();
      await expectLater(future, completes);
    });

    test('StateError from task.exec() is not masked as QueueCancelledException '
        '(H-6)', () async {
      final mgr = SynquillStorage.queueManager;

      final task = NetworkTask<void>(
        exec: () => throw StateError('terminal task state error'),
        idempotencyKey: 'state-error-task',
        operation: SyncOperation.create,
        modelType: 'TestModel',
        modelId: 'state-error-model',
      );

      await expectLater(
        mgr.enqueueTask(task, queueType: QueueType.background),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('terminal task state error'),
          ),
        ),
      );
    });

    test(
      'connectivity drop mid-flight request does not leak unhandled '
      'QueueCancelledException',
      () async {
        final zoneAErrors = <Object>[];
        final connectivityController = StreamController<bool>.broadcast();
        addTearDown(connectivityController.close);

        await SynquillStorage.close();
        final db = TestDatabase(NativeDatabase.memory());
        addTearDown(() async {
          await SynquillStorage.close();
          await db.close();
        });

        await runZonedGuarded(() async {
          await SynquillStorage.init(
            database: db,
            config: const SynquillStorageConfig(
              defaultSavePolicy: DataSavePolicy.localFirst,
              defaultLoadPolicy: DataLoadPolicy.localOnly,
              foregroundPollInterval: Duration(minutes: 10),
            ),
            connectivityStream: connectivityController.stream,
            enableInternetMonitoring: true,
          );

          connectivityController.add(true);
          await pumpEventQueue();

          final requestStarted = Completer<void>();
          final releaseRequest = Completer<void>();
          final mgr = SynquillStorage.queueManager;

          final taskFuture = mgr
              .enqueueTask(
                NetworkTask<void>(
                  exec: () async {
                    if (!requestStarted.isCompleted) {
                      requestStarted.complete();
                    }
                    await releaseRequest.future;
                  },
                  idempotencyKey: 'disconnect-mid-flight',
                  operation: SyncOperation.create,
                  modelType: 'Contact',
                  modelId: 'c-disconnect',
                ),
                queueType: QueueType.background,
              )
              .catchError((_) {});

          try {
            await requestStarted.future;

            // Simulate connectivity drop mid-flight -> triggers
            // _SynquillRuntime._handleConnectivityChange ->
            // RequestQueueManager.clearQueuesOnDisconnect().
            connectivityController.add(false);
            await Future<void>.delayed(const Duration(milliseconds: 50));
          } finally {
            if (!releaseRequest.isCompleted) {
              releaseRequest.complete();
            }
            await taskFuture;
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
        }, (error, _) {
          zoneAErrors.add(error);
        });

        expect(
          zoneAErrors,
          isEmpty,
          reason: 'Unhandled async errors leaked to Zone A: $zoneAErrors',
        );
      },
    );

    test(
      'cross-zone task.cancel() from another runZonedGuarded does not leak '
      'unhandled QueueCancelledException',
      () async {
        final zoneAErrors = <Object>[];
        final zoneBErrors = <Object>[];

        await runZonedGuarded(() async {
          final mgr = RequestQueueManager();
          final started = Completer<void>();
          final release = Completer<void>();

          final task = NetworkTask<void>(
            exec: () async {
              if (!started.isCompleted) started.complete();
              await release.future;
            },
            idempotencyKey: 'cross-zone-cancel',
            operation: SyncOperation.create,
            modelType: 'Contact',
            modelId: 'c-cross-zone',
          );

          final future = mgr
              .enqueueTask(task, queueType: QueueType.background)
              .catchError((_) {});

          try {
            await started.future;

            await runZonedGuarded(() async {
              task.cancel('cross-zone cancel');
              await mgr.clearQueuesOnDisconnect();
            }, (error, _) {
              zoneBErrors.add(error);
            });
          } finally {
            if (!release.isCompleted) release.complete();
            await future;
            await mgr.dispose();
            await Future<void>.delayed(const Duration(milliseconds: 30));
          }
        }, (error, _) {
          zoneAErrors.add(error);
        });

        expect(
          zoneAErrors,
          isEmpty,
          reason: 'Unhandled async errors leaked to Zone A: $zoneAErrors',
        );
        expect(
          zoneBErrors,
          isEmpty,
          reason: 'Unhandled async errors leaked to Zone B: $zoneBErrors',
        );
      },
    );
  });
}
