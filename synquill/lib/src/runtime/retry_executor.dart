// ignore_for_file: invalid_use_of_protected_member
import 'dart:async';
import 'dart:convert' as convert;
import 'dart:math' as math;

import 'package:cuid2/cuid2.dart';
import 'package:drift/drift.dart';
import 'package:logging/logging.dart';
import 'package:synquill/src/core/exceptions.dart';
import 'package:synquill/src/core/model_info_registry_provider.dart';
import 'package:synquill/src/core/repository_mixins/repository_types.dart';
import 'package:synquill/src/core/sync_status.dart';
import 'package:synquill/src/core/synquill_data_model.dart';
import 'package:synquill/src/core/synquill_repository.dart';
import 'package:synquill/src/core/synquill_repository_provider.dart';
import 'package:synquill/src/core/synquill_storage.dart';
import 'package:synquill/src/drift/sync_queue_dao.dart';
import 'package:synquill/src/runtime/dependency_resolver.dart';
import 'package:synquill/src/runtime/id_negotiation_service.dart';
import 'package:synquill/src/runtime/network_task.dart';
import 'package:synquill/src/runtime/request_queue.dart';
import 'package:synquill/src/runtime/retry_policy.dart';
import 'package:synquill/src/runtime/server_id_coordinator.dart';

/// Manages retry logic and Single-Writer Outbox execution for sync queue
/// operations with exponential backoff, per-task leasing, and D4 auth-pause.
class RetryExecutor {
  final GeneratedDatabase _db;
  final RequestQueueManager _queueManager;
  final SynquillStorageConfig? _injectedConfig;
  late final SyncQueueDao _syncQueueDao;
  late final Logger _log;

  Timer? _pollTimer;
  bool _isRunning = false;
  bool _isBackgroundMode = false;

  /// Single-flight execution guard.
  Future<void>? _activePass;
  bool _rerunRequested = false;
  bool _rerunForceSync = false;
  DateTime? _rerunDeadline;

  /// Active in-flight network tasks (cancelled on [stop]).
  final Set<NetworkTask<dynamic>> _inFlightTasks = <NetworkTask<dynamic>>{};

  /// D4 Auth-Pause state.
  bool _isAuthPaused = false;
  int _authEpoch = 0;
  int _consecutiveAuthPauseCount = 0;

  /// Cached regex for network error detection (performance optimization).
  static final RegExp _httpServerErrorPattern = RegExp(r'5\d\d');

  /// Network error keywords for faster lookup.
  static const Set<String> _networkErrorKeywords = {
    'timeout',
    'connection',
    'network',
    'socket',
    'refused',
    'unreachable',
    'dns',
    'resolve',
  };

  /// Creates a new [RetryExecutor] with optional DI for [config] and [logger].
  RetryExecutor(
    this._db,
    this._queueManager, {
    SynquillStorageConfig? config,
    Logger? logger,
  }) : _injectedConfig = config {
    _syncQueueDao = SyncQueueDao(_db);
    _log = logger ?? Logger('RetryExecutor');
  }

  SynquillStorageConfig get _effectiveConfig =>
      _injectedConfig ??
      SynquillStorage.config ??
      const SynquillStorageConfig();

  Duration get _leaseDuration =>
      _effectiveConfig.maximumNetworkTimeout + const Duration(seconds: 30);

  /// Whether background sync is currently paused due to an authentication
  /// error (D4) or an explicit [pauseSync] call.
  bool get isAuthPaused => _isAuthPaused;

  /// Pauses background sync until [resumeSync] is called.
  void pauseSync() {
    _authEpoch++;
    _isAuthPaused = true;
  }

  /// Resumes background sync after authentication has been refreshed.
  void resumeSync() {
    _authEpoch++;
    _isAuthPaused = false;
    _activeAttemptedInLoop?.clear();
    notifyWorkAvailable();
  }

  Set<String>? _activeAttemptedInLoop;

  /// Notifies the executor that new outbox work is available.
  ///
  /// Uses a single-flight guard so concurrent notifications coalesce into at
  /// most one follow-up pass.
  void notifyWorkAvailable() {
    if (!_isRunning || _isAuthPaused || _isBackgroundMode) return;
    if (_activePass != null) {
      _rerunRequested = true;
      return;
    }
    unawaited(_runSingleFlightPass());
  }

  /// Starts the retry executor polling.
  void start({bool backgroundMode = false}) {
    if (_isRunning) {
      _log.warning('RetryExecutor is already running');
      return;
    }

    _isRunning = true;
    _isBackgroundMode = backgroundMode;
    final config = _effectiveConfig;
    final pollInterval = backgroundMode
        ? config.backgroundPollInterval
        : config.foregroundPollInterval;

    final mode = backgroundMode ? 'background' : 'foreground';
    _log.info(
      'Starting RetryExecutor in $mode mode '
      'with ${pollInterval.inSeconds}s poll interval',
    );

    // Set up periodic polling with adaptive interval
    _pollTimer = Timer.periodic(
      pollInterval,
      (_) => unawaited(_runSingleFlightPass(fromTimer: true)),
    );
  }

  /// Switches between foreground and background polling modes.
  void setBackgroundMode(bool backgroundMode) {
    if (_isBackgroundMode == backgroundMode) return;

    _log.info(
      'Switching to ${backgroundMode ? 'background' : 'foreground'} mode',
    );

    _isBackgroundMode = backgroundMode;

    if (_isRunning) {
      _restartWithNewInterval();
    }
  }

  void _restartWithNewInterval() {
    _pollTimer?.cancel();

    final config = _effectiveConfig;
    final pollInterval = _isBackgroundMode
        ? config.backgroundPollInterval
        : config.foregroundPollInterval;

    _pollTimer = Timer.periodic(
      pollInterval,
      (_) => unawaited(_runSingleFlightPass(fromTimer: true)),
    );
  }

  /// Stops the retry executor, cancelling the poll timer and any active
  /// in-flight [NetworkTask]s, then waiting for the active pass to settle.
  Future<void> stop() async {
    _isRunning = false;
    _rerunRequested = false;
    _pollTimer?.cancel();
    _pollTimer = null;

    for (final task in _inFlightTasks.toList()) {
      task.cancel();
    }

    final active = _activePass;
    if (active != null) {
      _log.info('Waiting for active RetryExecutor pass to complete...');
      try {
        await active;
      } catch (e) {
        _log.fine('Error during RetryExecutor shutdown: $e');
      }
    }

    _log.info('RetryExecutor stopped');
  }

  Future<void> _runSingleFlightPass({
    bool forceSync = false,
    DateTime? deadline,
    bool allowWhenStopped = false,
    bool fromTimer = false,
  }) {
    if (_activePass != null) {
      _rerunRequested = true;
      if (forceSync) _rerunForceSync = true;
      if (deadline != null) {
        if (_rerunDeadline == null || deadline.isBefore(_rerunDeadline!)) {
          _rerunDeadline = deadline;
        }
      }
      return _activePass!;
    }

    final passFuture = _executeSingleFlightLoop(
      initialForceSync: forceSync,
      initialDeadline: deadline,
      allowWhenStopped: allowWhenStopped,
      fromTimer: fromTimer,
    );
    _activePass = passFuture;
    return passFuture.whenComplete(() {
      if (identical(_activePass, passFuture)) {
        _activePass = null;
      }
    });
  }

  Future<void> _executeSingleFlightLoop({
    required bool initialForceSync,
    required DateTime? initialDeadline,
    required bool allowWhenStopped,
    bool fromTimer = false,
  }) async {
    var currentForceSync = initialForceSync;
    var currentDeadline = initialDeadline;
    final attemptedInThisLoop = <String>{};
    _activeAttemptedInLoop = attemptedInThisLoop;

    try {
      do {
        _rerunRequested = false;
        _rerunForceSync = false;
        _rerunDeadline = null;

        if (!allowWhenStopped && !_isRunning) break;
        if (_isAuthPaused) break;
        if (_isBackgroundMode && !currentForceSync && !fromTimer) break;
        if (currentDeadline != null &&
            DateTime.now().isAfter(currentDeadline)) {
          break;
        }

        await _processDueTasksPass(
          forceSync: currentForceSync,
          deadline: currentDeadline,
          allowWhenStopped: allowWhenStopped,
          fromTimer: fromTimer,
          attemptedInThisLoop: attemptedInThisLoop,
        );

        currentForceSync = _rerunForceSync;
        currentDeadline = _rerunDeadline;
      } while (_rerunRequested &&
          !_isAuthPaused &&
          (allowWhenStopped || _isRunning));
    } finally {
      if (identical(_activeAttemptedInLoop, attemptedInThisLoop)) {
        _activeAttemptedInLoop = null;
      }
    }
  }

  /// Processes all tasks that are due for retry in a single pass.
  Future<void> _processDueTasksPass({
    bool forceSync = false,
    DateTime? deadline,
    bool allowWhenStopped = false,
    bool fromTimer = false,
    Set<String>? attemptedInThisLoop,
  }) async {
    if (!allowWhenStopped && !_isRunning) return;
    if (_isAuthPaused) return;

    try {
      final isConnected = await SynquillStorage.isConnected;
      if (!isConnected) {
        _log.fine('Device is offline, skipping sync queue processing');
        return;
      }
      if (_isBackgroundMode && !forceSync && !fromTimer) return;

      // 1. Reclaim any expired leases before reading due tasks.
      final nowUtcMs = DateTime.now().toUtc().millisecondsSinceEpoch;
      await _syncQueueDao.reclaimExpiredLeases(nowUtcMs);

      // 2. Fetch due pending tasks without claiming leases yet.
      final dueTasks = await _fetchDueTasks(forceSync);
      if (dueTasks.isEmpty) {
        _log.fine('No due tasks found in sync queue');
        return;
      }

      _log.info('Found ${dueTasks.length} due tasks in sync queue');

      // 3. Order mixed batch (creates/updates ascending, deletes descending).
      final prioritizedTasks = _prioritizeAndOrderTasks(dueTasks);
      await _processTaskList(
        prioritizedTasks,
        deadline: deadline,
        allowWhenStopped: allowWhenStopped,
        attemptedInThisLoop: attemptedInThisLoop,
      );
    } catch (e, stackTrace) {
      _log.severe('Error processing due tasks', e, stackTrace);
    }
  }

  /// Fetches due tasks based on [forceSync] mode.
  Future<List<Map<String, dynamic>>> _fetchDueTasks(bool forceSync) async {
    if (forceSync) {
      _log.info(
        'Force sync enabled - processing all pending tasks',
      );
      final allTasks = await _syncQueueDao.getAllItems();
      return allTasks.where((task) {
        final status = task['status'] as String? ?? SyncStatus.pending.name;
        return status == SyncStatus.pending.name;
      }).toList();
    } else {
      _log.fine('Polling sync queue for due tasks');
      return await _syncQueueDao.getDueTasks();
    }
  }

  /// Orders mixed batches: all `create`/`update` tasks first (strictly
  /// ascending by dependency level, prioritizing network-error tasks within
  /// the same dependency level, then FIFO by `created_at` / `id`), then all
  /// `delete` tasks (strictly descending by dependency level, then FIFO).
  List<Map<String, dynamic>> _prioritizeAndOrderTasks(
    List<Map<String, dynamic>> dueTasks,
  ) {
    final writeTasks = <Map<String, dynamic>>[];
    final deleteTasks = <Map<String, dynamic>>[];

    for (final task in dueTasks) {
      if (task['op'] == SyncOperation.delete.name) {
        deleteTasks.add(task);
      } else {
        writeTasks.add(task);
      }
    }

    final networkErrorCount =
        writeTasks.where((task) => _hasNetworkError(task)).length;

    writeTasks.sort((a, b) {
      final levelA = DependencyResolver.getDependencyLevel(
        a['model_type'] as String,
      );
      final levelB = DependencyResolver.getDependencyLevel(
        b['model_type'] as String,
      );
      final levelCmp = levelA.compareTo(levelB);
      if (levelCmp != 0) return levelCmp;

      final netA = _hasNetworkError(a) ? 0 : 1;
      final netB = _hasNetworkError(b) ? 0 : 1;
      final netCmp = netA.compareTo(netB);
      if (netCmp != 0) return netCmp;

      return _compareTasksFifo(a, b);
    });

    final orderedDeletes = DependencyResolver.sortTasksByDependencyOrder(
      deleteTasks,
      descending: true,
    );

    _logPrioritizationInfo(
      networkErrorCount,
      (writeTasks.length - networkErrorCount) + deleteTasks.length,
    );

    return [
      ...writeTasks,
      ...orderedDeletes,
    ];
  }

  int _compareTasksFifo(Map<String, dynamic> a, Map<String, dynamic> b) {
    final createdAtA = _parseTaskCreatedAt(a['created_at']);
    final createdAtB = _parseTaskCreatedAt(b['created_at']);
    int cmp;
    if (createdAtA == null && createdAtB == null) {
      cmp = 0;
    } else if (createdAtA == null) {
      cmp = 1;
    } else if (createdAtB == null) {
      cmp = -1;
    } else {
      cmp = createdAtA.compareTo(createdAtB);
    }
    if (cmp != 0) return cmp;

    final idA = a['id'];
    final idB = b['id'];
    if (idA == null && idB == null) return 0;
    if (idA == null) return 1;
    if (idB == null) return -1;
    if (idA is num && idB is num) {
      return idA.compareTo(idB);
    }
    return idA.toString().compareTo(idB.toString());
  }

  DateTime? _parseTaskCreatedAt(Object? raw) {
    if (raw is DateTime) return raw;
    if (raw is int) return DateTime.fromMillisecondsSinceEpoch(raw);
    if (raw is String) return DateTime.tryParse(raw);
    return null;
  }

  bool _hasNetworkError(Map<String, dynamic> task) {
    final lastError = task['last_error'] as String?;
    return lastError != null && _isNetworkError(lastError);
  }

  void _logPrioritizationInfo(int networkErrorCount, int otherTasksCount) {
    if (networkErrorCount > 0) {
      _log.info(
        'Processing $networkErrorCount network error tasks '
        'with dependency ordering',
      );
    }
    if (otherTasksCount > 0) {
      _log.info(
        'Processing $otherTasksCount other tasks '
        'with dependency ordering',
      );
    }
  }

  /// Processes a list of prioritized tasks sequentially, claiming each task's
  /// lease individually right before dispatch.
  Future<void> _processTaskList(
    List<Map<String, dynamic>> tasks, {
    DateTime? deadline,
    bool allowWhenStopped = false,
    Set<String>? attemptedInThisLoop,
  }) async {
    final unsyncedCreateKeys = await _syncQueueDao.getUnsyncedCreateKeys();
    final hasDeletes =
        tasks.any((task) => task['op'] == SyncOperation.delete.name);
    final unsyncedDeleteTasksById = hasDeletes
        ? await _syncQueueDao.getUnsyncedDeleteTasks()
        : <int, Map<String, dynamic>>{};
    var skippedDueToDependency = false;
    var anyTaskSucceeded = false;
    var authPausedThisPass = false;

    for (final candidate in tasks) {
      if (!allowWhenStopped && !_isRunning) break;
      if (_isAuthPaused || authPausedThisPass) break;
      if (deadline != null && DateTime.now().isAfter(deadline)) {
        _log.info('Reached background sync deadline; stopping pass');
        break;
      }

      final candidateId = candidate['id'] as int;
      final candidateRev = candidate['revision'] as int? ?? 1;
      final loopKey = '$candidateId:$candidateRev';
      if (attemptedInThisLoop != null &&
          attemptedInThisLoop.contains(loopKey)) {
        continue;
      }

      // Mid-batch offline abort check.
      final isConnected = await SynquillStorage.isConnected;
      if (!isConnected) {
        _log.info(
          'Lost connectivity during task processing - stopping task execution',
        );
        break;
      }

      // Defer tasks whose FK dependency is still unsynced in SQLite (whether
      // pending on backoff, processing in another worker, or dead) without
      // claiming their lease.
      final candidateOp = candidate['op'] as String;
      if (candidateOp == SyncOperation.delete.name) {
        if (_hasUnsyncedChildDelete(candidate, unsyncedDeleteTasksById)) {
          _log.fine(
            'Deferring delete task $candidateId because a dependent child '
            'delete is still unsynced in the sync queue',
          );
          skippedDueToDependency = true;
          continue;
        }
      } else if (_hasUnsyncedParentCreate(candidate, unsyncedCreateKeys)) {
        _log.fine(
          'Deferring task $candidateId because a referenced parent create '
          'is still unsynced in the sync queue',
        );
        skippedDueToDependency = true;
        continue;
      }

      final claimedRow = await _syncQueueDao.claimTaskForProcessing(
        candidateId,
        leaseDuration: _leaseDuration,
      );
      if (claimedRow == null) {
        // Already claimed by another worker or deleted.
        continue;
      }
      attemptedInThisLoop?.add(loopKey);

      final outcome = await _processClaimedTask(claimedRow);
      if (outcome == _TaskOutcome.staleAuthRecovery) {
        attemptedInThisLoop?.remove(loopKey);
        continue;
      }
      if (outcome == _TaskOutcome.authPaused) {
        authPausedThisPass = true;
        break;
      }
      if (outcome == _TaskOutcome.succeeded) {
        anyTaskSucceeded = true;
        final completedOp = claimedRow['op'] as String;
        if (completedOp == SyncOperation.create.name) {
          final completedType = claimedRow['model_type'] as String;
          final completedModelId = claimedRow['model_id'] as String;
          unsyncedCreateKeys.remove('$completedType::$completedModelId');
          final tempId = claimedRow['temporary_client_id'] as String?;
          if (tempId != null && tempId.isNotEmpty) {
            unsyncedCreateKeys.remove('$completedType::$tempId');
          }
        } else if (completedOp == SyncOperation.delete.name) {
          unsyncedDeleteTasksById.remove(claimedRow['id'] as int);
        }
      }
    }

    if (skippedDueToDependency &&
        anyTaskSucceeded &&
        !_isAuthPaused &&
        !authPausedThisPass) {
      _rerunRequested = true;
    }
  }

  Map<String, dynamic>? _tryDecodePayloadMap(String? payloadStr) {
    if (payloadStr == null || payloadStr.isEmpty) return null;
    try {
      final decoded = convert.jsonDecode(payloadStr);
      if (decoded is Map<String, dynamic>) return decoded;
    } catch (_) {
      // Malformed payload is handled fail-closed in _createNetworkTaskFromQueue
    }
    return null;
  }

  String? _extractForeignKeyValue(
    Map<String, dynamic> payload,
    ForeignKeyRelation relation,
  ) {
    final primaryKey =
        relation.jsonKey.isNotEmpty ? relation.jsonKey : relation.fieldName;
    var raw = payload[primaryKey];
    if (raw == null &&
        relation.jsonKey.isNotEmpty &&
        relation.jsonKey != relation.fieldName) {
      raw = payload[relation.fieldName];
    }
    if (raw == null) return null;
    final value = raw.toString();
    return value.isEmpty ? null : value;
  }

  bool _hasUnsyncedParentCreate(
    Map<String, dynamic> task,
    Set<String> unsyncedCreateKeys,
  ) {
    if (unsyncedCreateKeys.isEmpty) return false;
    final modelType = task['model_type'] as String;
    final modelId = task['model_id'] as String;
    final outgoingRelations =
        ModelInfoRegistryProvider.getOutgoingForeignKeyRelations(modelType);
    if (outgoingRelations.isEmpty) return false;

    final payload = _tryDecodePayloadMap(task['payload'] as String?);
    if (payload == null) return false;

    for (final relation in outgoingRelations) {
      final fkValue = _extractForeignKeyValue(payload, relation);
      if (fkValue == null) continue;
      // Never block a row on itself.
      if (relation.targetType == modelType && fkValue == modelId) continue;
      if (unsyncedCreateKeys.contains('${relation.targetType}::$fkValue')) {
        return true;
      }
    }
    return false;
  }

  bool _hasUnsyncedChildDelete(
    Map<String, dynamic> task,
    Map<int, Map<String, dynamic>> unsyncedDeleteTasksById,
  ) {
    if (unsyncedDeleteTasksById.isEmpty) return false;
    final parentType = task['model_type'] as String;
    final parentId = task['model_id'] as String;
    final parentTaskId = task['id'] as int;

    for (final childTask in unsyncedDeleteTasksById.values) {
      final childTaskId = childTask['id'] as int;
      if (childTaskId == parentTaskId) continue;
      final childType = childTask['model_type'] as String;
      final childModelId = childTask['model_id'] as String;
      if (childType == parentType && childModelId == parentId) continue;

      final relations =
          ModelInfoRegistryProvider.getForeignKeyRelationsBetween(
        parentType: parentType,
        childType: childType,
      );
      if (relations.isEmpty) continue;

      final payload = _tryDecodePayloadMap(childTask['payload'] as String?);
      if (payload == null) continue;

      for (final relation in relations) {
        final fkValue = _extractForeignKeyValue(payload, relation);
        if (fkValue == parentId) {
          return true;
        }
      }
    }
    return false;
  }

  Future<_TaskOutcome> _processClaimedTask(
    Map<String, dynamic> taskData,
  ) async {
    final taskId = taskData['id'] as int;
    final modelType = taskData['model_type'] as String;
    final operation = taskData['op'] as String;
    final attemptCount = taskData['attempt_count'] as int? ?? 0;
    final idempotencyKey = taskData['idempotency_key'] as String?;
    final claimedRevision = taskData['revision'] as int? ?? 1;
    final claimedLeaseExpiresAtMs = taskData['lease_expires_at'] as int;
    final syncOperation = _tryParseSyncOperation(operation);
    final taskAuthEpoch = _authEpoch;

    _log.fine('Processing sync queue task $taskId: $operation $modelType');

    SynquillDataModel<dynamic>? createdServerItem;
    SynquillRepositoryBase<SynquillDataModel<dynamic>>? createRepository;
    final temporaryClientId = taskData['temporary_client_id'] as String?;
    final queueModelId = taskData['model_id'] as String;

    NetworkTask<void>? networkTask;
    try {
      networkTask = await _createNetworkTaskFromQueue(
        taskData,
        idempotencyKey ?? '${cuid()}-$attemptCount',
        claimedLeaseExpiresAtMs,
        onCreateResult: (repo, serverItem) {
          createRepository = repo;
          createdServerItem = serverItem;
        },
      );
    } catch (parseError, parseStackTrace) {
      // Fail-closed on corrupt JSON / invalid task metadata.
      await _handleTaskFailure(
        taskId: taskId,
        modelType: modelType,
        attemptCount: attemptCount,
        claimedRevision: claimedRevision,
        claimedLeaseExpiresAtMs: claimedLeaseExpiresAtMs,
        taskAuthEpoch: taskAuthEpoch,
        error: parseError,
        stackTrace: parseStackTrace,
        operation: syncOperation,
      );
      return _TaskOutcome.terminalFailure;
    }

    final queueType = _getQueueTypeForOperation(operation);
    final timeout = _effectiveConfig.maximumNetworkTimeout;
    _inFlightTasks.add(networkTask);

    try {
      await _queueManager
          .enqueueTask(networkTask, queueType: queueType)
          .timeout(
        timeout,
        onTimeout: () {
          _log.warning(
            'Network task $taskId timed out after ${timeout.inSeconds}s: '
            '$operation $modelType',
          );
          networkTask!.cancel();
          throw TimeoutException(
            'Network operation exceeded ${timeout.inSeconds}s timeout',
            timeout,
          );
        },
      );
    } catch (networkError, networkStackTrace) {
      _inFlightTasks.remove(networkTask);
      return _handleTaskFailure(
        taskId: taskId,
        modelType: modelType,
        attemptCount: attemptCount,
        claimedRevision: claimedRevision,
        claimedLeaseExpiresAtMs: claimedLeaseExpiresAtMs,
        taskAuthEpoch: taskAuthEpoch,
        error: networkError,
        stackTrace: networkStackTrace,
        operation: syncOperation,
      );
    } finally {
      _inFlightTasks.remove(networkTask);
    }

    // Local CAS completion runs OUTSIDE the network try/catch so a local DB
    // error never retries an already-succeeded remote write.
    _consecutiveAuthPauseCount = 0;
    try {
      if (syncOperation == SyncOperation.create &&
          createdServerItem != null &&
          createRepository != null &&
          (createdServerItem!.id != queueModelId ||
              temporaryClientId != null)) {
        final coordinator = ServerIdCoordinator(
          _db,
          syncQueueDao: _syncQueueDao,
          logger: _log,
        );
        final coordResult = await coordinator.completeQueuedCreate(
          repository: createRepository!,
          taskId: taskId,
          temporaryId: queueModelId,
          serverItem: createdServerItem!,
          modelType: modelType,
          expectedRevision: claimedRevision,
          expectedLeaseExpiresAtMs: claimedLeaseExpiresAtMs,
        );
        if (coordResult.needsRerun) {
          _rerunRequested = true;
        }
        _log.info('Successfully synced task $taskId: $operation $modelType');
        return _TaskOutcome.succeeded;
      }

      final needsRerun = await _syncQueueDao.completeTaskIfRevisionMatches(
        taskId,
        claimedRevision,
        claimedLeaseExpiresAtMs,
        isCreate: syncOperation == SyncOperation.create,
      );
      if (needsRerun) {
        _rerunRequested = true;
      }
      _log.info('Successfully synced task $taskId: $operation $modelType');
      return _TaskOutcome.succeeded;
    } on IdConflictException catch (conflictError, conflictStack) {
      _log.severe(
        'ID conflict during local completion of task $taskId '
        '($operation $modelType); parking row as dead/conflict',
        conflictError,
        conflictStack,
      );
      await _syncQueueDao.markTaskAsDead(
        taskId,
        conflictError.toString(),
        idNegotiationStatus: IdNegotiationStatus.conflict.name,
      );
      return _TaskOutcome.terminalFailure;
    } catch (localError, localStack) {
      _log.severe(
        'Unexpected local completion error for task $taskId '
        '($operation $modelType); parking row as dead',
        localError,
        localStack,
      );
      await _syncQueueDao.markTaskAsDead(taskId, localError.toString());
      return _TaskOutcome.terminalFailure;
    }
  }

  /// Creates a [NetworkTask] from sync queue data (fail-closed on corrupt
  /// JSON).
  Future<NetworkTask<void>> _createNetworkTaskFromQueue(
    Map<String, dynamic> taskData,
    String idempotencyKey,
    int claimedLeaseExpiresAtMs, {
    void Function(
      SynquillRepositoryBase<SynquillDataModel<dynamic>> repository,
      SynquillDataModel<dynamic>? serverItem,
    )? onCreateResult,
  }) async {
    final modelType = taskData['model_type'] as String;
    final payload = taskData['payload'] as String;
    final operation = taskData['op'] as String;
    final taskId = taskData['id'] as int;
    final queueModelId = taskData['model_id'];

    final headers = _parseJsonField<Map<String, String>>(
      taskData['headers'] as String?,
      'headers',
      (decoded) => (decoded as Map<String, dynamic>).cast<String, String>(),
    );

    final extra = _parseJsonField<Map<String, dynamic>>(
      taskData['extra'] as String?,
      'extra',
      (decoded) => decoded as Map<String, dynamic>,
    );

    final syncOp = _parseSyncOperation(operation);
    final modelData = _parseModelData(payload);
    final modelId = _extractModelId(
      modelData,
      modelType,
      queueModelId,
      operation: syncOp,
    );

    return NetworkTask<void>(
      exec: () => _executeApiOperation(
        syncOp,
        modelType,
        modelId,
        modelData,
        headers,
        extra,
        taskId,
        claimedLeaseExpiresAtMs,
        onCreateResult: onCreateResult,
      ),
      idempotencyKey: idempotencyKey,
      operation: syncOp,
      modelType: modelType,
      modelId: modelId,
      taskName: 'SyncQueue-$taskId-${syncOp.name}',
    );
  }

  /// Parses an optional JSON field fail-closed: throws
  /// [InvalidSyncQueueTaskException] on malformed JSON or wrong shape.
  T? _parseJsonField<T>(
    String? jsonString,
    String fieldName,
    T Function(dynamic) converter,
  ) {
    if (jsonString == null) return null;

    try {
      final decoded = convert.jsonDecode(jsonString);
      return converter(decoded);
    } catch (e) {
      throw InvalidSyncQueueTaskException(
        'Failed to parse $fieldName from sync queue: $e',
      );
    }
  }

  SyncOperation _parseSyncOperation(String operation) {
    try {
      return SyncOperation.values.firstWhere((op) => op.name == operation);
    } catch (e) {
      throw InvalidSyncQueueTaskException(
        'Unknown sync operation: $operation',
      );
    }
  }

  SyncOperation? _tryParseSyncOperation(String operation) {
    try {
      return _parseSyncOperation(operation);
    } catch (_) {
      return null;
    }
  }

  Map<String, dynamic> _parseModelData(String payload) {
    try {
      final decoded = convert.jsonDecode(payload);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Payload is not a JSON object');
      }
      return decoded;
    } catch (e) {
      throw InvalidSyncQueueTaskException('Failed to parse task payload: $e');
    }
  }

  /// Extracts model ID from queue row / model data.
  ///
  /// For [SyncOperation.delete], prioritizes `queueModelId` over `payload` so
  /// a renamed or minimal delete payload always targets the right remote ID.
  String _extractModelId(
    Map<String, dynamic> modelData,
    String modelType,
    Object? queueModelId, {
    SyncOperation? operation,
  }) {
    if (operation == SyncOperation.delete &&
        queueModelId is String &&
        queueModelId.isNotEmpty) {
      return queueModelId;
    }

    final idJsonKey = ModelInfoRegistryProvider.getIdJsonKey(modelType);
    if (idJsonKey != 'id') {
      final customModelId = modelData[idJsonKey];
      if (customModelId is String && customModelId.isNotEmpty) {
        return customModelId;
      }
    }

    final modelId = modelData['id'];
    if (modelId is String && modelId.isNotEmpty) {
      return modelId;
    }

    if (queueModelId is String && queueModelId.isNotEmpty) {
      return queueModelId;
    }

    throw InvalidSyncQueueTaskException('Model data missing ID');
  }

  Future<void> _executeApiOperation(
    SyncOperation operation,
    String modelType,
    String modelId,
    Map<String, dynamic> modelData,
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
    int taskId,
    int claimedLeaseExpiresAtMs, {
    void Function(
      SynquillRepositoryBase<SynquillDataModel<dynamic>> repository,
      SynquillDataModel<dynamic>? serverItem,
    )? onCreateResult,
  }) async {
    _log.info('Executing API operation: ${operation.name} for $modelType');

    try {
      final repository = _getRepository(modelType);
      await _performSyncOperation(
        operation,
        repository,
        modelId,
        modelData,
        headers,
        extra,
        taskId,
        claimedLeaseExpiresAtMs,
        onCreateResult: onCreateResult,
      );

      _log.info(
        'API operation ${operation.name} completed successfully for $modelType',
      );
    } catch (e, stackTrace) {
      _log.severe(
        'API operation ${operation.name} failed for $modelType: $e',
        e,
        stackTrace,
      );
      rethrow;
    }
  }

  SynquillRepositoryBase<SynquillDataModel<dynamic>> _getRepository(
    String modelType,
  ) {
    final repository = SynquillRepositoryProvider.getByTypeNameFrom(
      modelType,
      _db,
    );

    if (repository == null) {
      throw SyncQueueConfigurationException(
        'No registered repository found for model type: $modelType',
      );
    }

    _log.fine('Found repository for $modelType: ${repository.runtimeType}');
    return repository;
  }

  Future<void> _performSyncOperation(
    SyncOperation operation,
    SynquillRepositoryBase<SynquillDataModel<dynamic>> repository,
    String modelId,
    Map<String, dynamic> modelData,
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
    int taskId,
    int claimedLeaseExpiresAtMs, {
    void Function(
      SynquillRepositoryBase<SynquillDataModel<dynamic>> repository,
      SynquillDataModel<dynamic>? serverItem,
    )? onCreateResult,
  }) async {
    switch (operation) {
      case SyncOperation.create:
        final created = await _performCreateOperation(
          repository,
          modelId,
          modelData,
          headers,
          extra,
          taskId,
          claimedLeaseExpiresAtMs,
        );
        onCreateResult?.call(repository, created);
        break;

      case SyncOperation.update:
        await _performUpdateOperation(
          repository,
          modelId,
          modelData,
          headers,
          extra,
          taskId,
        );
        break;

      case SyncOperation.delete:
        await _performDeleteOperation(repository, modelId, headers, extra);
        break;

      case SyncOperation.read:
        throw StateError(
          'Read operations should not be processed through retry executor',
        );
    }
  }

  Future<SynquillDataModel<dynamic>?> _performCreateOperation(
    SynquillRepositoryBase<SynquillDataModel<dynamic>> repository,
    String modelId,
    Map<String, dynamic> modelData,
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
    int taskId,
    int claimedLeaseExpiresAtMs,
  ) async {
    if (repository.localOnly == true) {
      _log.fine(
        'Repository ${repository.runtimeType} is local-only, '
        'operation will not be performed',
      );
      return null;
    }

    final existingModel = await repository.fetchFromLocal(modelId);
    if (existingModel == null) {
      _log.warning(
        'Model ${repository.runtimeType} $modelId no longer exists locally, '
        'skipping create sync operation',
      );
      throw ModelNoLongerExistsException(
        'Model ${repository.runtimeType} $modelId was deleted locally '
        'before sync could complete',
      );
    }

    final modelObject = repository.apiAdapter.fromJson(modelData);
    return repository.apiAdapter.createOne(
      modelObject,
      headers: headers,
      extra: extra,
    );
  }

  Future<void> _performUpdateOperation(
    SynquillRepositoryBase<SynquillDataModel<dynamic>> repository,
    String modelId,
    Map<String, dynamic> modelData,
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
    int taskId,
  ) async {
    if (repository.localOnly == true) {
      _log.fine(
        'Repository ${repository.runtimeType} is local-only, '
        'operation will not be performed',
      );
      return;
    }

    final existingModel = await repository.fetchFromLocal(modelId);
    if (existingModel == null) {
      _log.warning(
        'Model ${repository.runtimeType} $modelId no longer exists locally, '
        'skipping update sync operation',
      );
      throw ModelNoLongerExistsException(
        'Model ${repository.runtimeType} $modelId was deleted locally '
        'before sync could complete',
      );
    }

    try {
      final modelObject = repository.apiAdapter.fromJson(modelData);
      await repository.apiAdapter.updateOne(
        modelObject,
        headers: headers,
        extra: extra,
      );
    } on ApiExceptionNotFound catch (originalError) {
      await _handleUpdateNotFoundFallback(
        repository,
        modelId,
        modelData,
        headers,
        extra,
        taskId,
        originalError,
      );
    }
  }

  Future<void> _handleUpdateNotFoundFallback(
    SynquillRepositoryBase<SynquillDataModel<dynamic>> repository,
    String modelId,
    Map<String, dynamic> modelData,
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
    int taskId,
    ApiExceptionNotFound originalError,
  ) async {
    if (repository.localOnly == true) {
      _log.fine(
        'Repository ${repository.runtimeType} is local-only, '
        'operation will not be performed',
      );
      return;
    }

    _log.info(
      'Update operation for ${repository.runtimeType} $modelId failed '
      'with 404, attempting create fallback',
    );

    try {
      final modelObject = repository.apiAdapter.fromJson(modelData);
      await repository.apiAdapter.createOne(
        modelObject,
        headers: headers,
        extra: extra,
      );

      await _syncQueueDao.updateItem(
        id: taskId,
        operation: SyncOperation.create.name,
        clearLastError: true,
      );

      _log.info(
        'Successfully created ${repository.runtimeType} $modelId '
        'after update fallback',
      );
    } on ApiExceptionNotFound catch (createError) {
      await _handleDoubleFallbackFailure(
        taskId,
        originalError,
        createError,
        modelId,
      );
    }
  }

  Future<void> _handleDoubleFallbackFailure(
    int taskId,
    ApiExceptionNotFound originalError,
    ApiExceptionNotFound createError,
    String modelId,
  ) async {
    _log.severe(
      'Both update and create operations for model $modelId '
      'failed with 404. This indicates an API or URL '
      'configuration issue. Original update error: $originalError, '
      'Create error: $createError',
    );

    await _syncQueueDao.updateItem(
      id: taskId,
      operation: SyncOperation.update.name,
      clearNextRetryAt: true,
      lastError: 'Fallback failed: Both update and create '
          'returned 404. Update error: ${originalError.message}, '
          'Create error: ${createError.message}',
    );

    throw DoubleFallbackException(
      'Both update and create operations failed with 404 for model $modelId',
      originalError: originalError,
      createError: createError,
    );
  }

  Future<void> _performDeleteOperation(
    SynquillRepositoryBase<SynquillDataModel<dynamic>> repository,
    String id,
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
  ) async {
    if (repository.localOnly == true) {
      _log.fine(
        'Repository ${repository.runtimeType} is local-only, '
        'deletion operation will not be performed',
      );
      return;
    }
    await repository.apiAdapter.deleteOne(id, headers: headers, extra: extra);
  }

  QueueType _getQueueTypeForOperation(String operation) {
    return QueueType.background;
  }

  Future<_TaskOutcome> _handleTaskFailure({
    required int taskId,
    required String modelType,
    required int attemptCount,
    required int claimedRevision,
    required int claimedLeaseExpiresAtMs,
    required int taskAuthEpoch,
    required Object error,
    required StackTrace stackTrace,
    required SyncOperation? operation,
  }) async {
    // D4 Auth-Pause handling for HTTP 401 / AuthenticationException.
    if (RetryPolicy.isAuthenticationFailure(error) &&
        _effectiveConfig.effectivePauseSyncOnAuthError) {
      if (taskAuthEpoch < _authEpoch) {
        // Auth was already refreshed while this task was in flight; release
        // lease to pending without pausing or calling onAuthRequired again.
        await _syncQueueDao.releaseLeaseToPendingIfRevisionMatches(
          taskId,
          claimedRevision,
          claimedLeaseExpiresAtMs,
        );
        _rerunRequested = true;
        return _TaskOutcome.staleAuthRecovery;
      }

      _consecutiveAuthPauseCount++;
      final DateTime? nextRetryAt;
      if (_consecutiveAuthPauseCount == 1) {
        nextRetryAt = null;
      } else {
        final shift = (_consecutiveAuthPauseCount - 2).clamp(0, 5);
        final backoffSeconds = math.min(30, 1 << shift);
        nextRetryAt =
            DateTime.now().toUtc().add(Duration(seconds: backoffSeconds));
      }

      await _syncQueueDao.releaseLeaseToPendingIfRevisionMatches(
        taskId,
        claimedRevision,
        claimedLeaseExpiresAtMs,
        lastError: error.toString(),
        nextRetryAt: nextRetryAt,
      );

      // Re-check auth epoch after awaiting DB write in case resumeSync() or
      // pauseSync() ran concurrently while releasing the lease.
      if (taskAuthEpoch < _authEpoch) {
        _rerunRequested = true;
        return _TaskOutcome.staleAuthRecovery;
      }

      _isAuthPaused = true;
      final onAuthRequired = _effectiveConfig.onAuthRequired;
      if (onAuthRequired != null) {
        scheduleMicrotask(() {
          try {
            onAuthRequired(error, modelType: modelType);
          } catch (cbError, cbStack) {
            _log.warning(
              'onAuthRequired callback threw an exception',
              cbError,
              cbStack,
            );
          }
        });
      }
      return _TaskOutcome.authPaused;
    }

    final decision = RetryPolicy.evaluate(error, operation: operation);

    switch (decision.action) {
      case RetryDecisionAction.retry:
        final nextAttempt = attemptCount + 1;
        final config = _effectiveConfig;
        if (nextAttempt > config.maxRetryAttempts) {
          _log.warning(
            'Task $taskId has exceeded maximum retry attempts '
            '(${config.maxRetryAttempts}). Marking as dead',
          );
          final needsRerun = await _syncQueueDao.failTaskIfRevisionMatches(
            taskId,
            claimedRevision,
            claimedLeaseExpiresAtMs,
            markDead: true,
            lastError: error.toString(),
            attemptCount: nextAttempt,
          );
          if (needsRerun) _rerunRequested = true;
          return _TaskOutcome.terminalFailure;
        }

        final retryDelay = _calculateRetryDelay(nextAttempt);
        final nextRetryAt = DateTime.now().toUtc().add(retryDelay);
        final needsRerun = await _syncQueueDao.failTaskIfRevisionMatches(
          taskId,
          claimedRevision,
          claimedLeaseExpiresAtMs,
          markDead: false,
          lastError: error.toString(),
          nextRetryAt: nextRetryAt,
          attemptCount: nextAttempt,
        );
        if (needsRerun) _rerunRequested = true;
        _log.warning(
          'Retryable sync queue task failure for task $taskId '
          '(${decision.reason}); scheduled retry $nextAttempt/'
          '${config.maxRetryAttempts} at $nextRetryAt',
          error,
          stackTrace,
        );
        return _TaskOutcome.transientFailure;

      case RetryDecisionAction.markDead:
        _log.severe(
          'Non-retryable sync queue task failure for task $taskId '
          '(${decision.reason}); marking dead',
          error,
          stackTrace,
        );
        final needsRerun = await _syncQueueDao.failTaskIfRevisionMatches(
          taskId,
          claimedRevision,
          claimedLeaseExpiresAtMs,
          markDead: true,
          lastError: _formatTerminalError(error),
        );
        if (needsRerun) _rerunRequested = true;
        return _TaskOutcome.terminalFailure;

      case RetryDecisionAction.discard:
        final needsRerun = await _syncQueueDao.completeTaskIfRevisionMatches(
          taskId,
          claimedRevision,
          claimedLeaseExpiresAtMs,
          isCreate: operation == SyncOperation.create,
        );
        if (needsRerun) _rerunRequested = true;
        _log.info(
          'Discarded sync queue task $taskId after non-retryable '
          'completion condition (${decision.reason})',
        );
        return _TaskOutcome.succeeded;
    }
  }

  String _formatTerminalError(Object error) {
    if (error is DoubleFallbackException) {
      return 'Fallback failed: ${error.toString()}';
    }
    return error.toString();
  }

  /// Calculates retry delay with exponential backoff and jitter via
  /// [RetryPolicy.calculateBackoffDelay].
  Duration _calculateRetryDelay(int attemptNumber) {
    final config = _effectiveConfig;
    return RetryPolicy.calculateBackoffDelay(
      attempt: attemptNumber - 1,
      initialDelay: config.initialRetryDelay,
      maxDelay: config.maxRetryDelay,
      minDelay: config.minRetryDelay,
      backoffMultiplier: config.backoffMultiplier,
      jitterPercent: config.jitterPercent,
    );
  }

  /// Manually triggers processing of due tasks.
  Future<void> processDueTasksNow({
    bool forceSync = false,
    DateTime? deadline,
  }) async {
    if (_isAuthPaused) {
      _log.fine('Sync is auth-paused; skipping processDueTasksNow');
      return;
    }
    _log.info('Processing due tasks immediately (triggered externally)');
    await _runSingleFlightPass(
      forceSync: forceSync,
      deadline: deadline,
      allowWhenStopped: true,
    );
  }

  bool _isNetworkError(String errorMessage) {
    if (_httpServerErrorPattern.hasMatch(errorMessage)) return true;
    final lowerError = errorMessage.toLowerCase();
    return _networkErrorKeywords.any((keyword) => lowerError.contains(keyword));
  }
}

enum _TaskOutcome {
  succeeded,
  transientFailure,
  terminalFailure,
  authPaused,
  staleAuthRecovery,
}
