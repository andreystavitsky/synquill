import 'dart:async';
import 'dart:convert' as convert;
import 'package:drift/drift.dart';
import 'package:logging/logging.dart';
import 'package:synquill/src/adapters/api_adapter.dart';
import 'package:synquill/src/core/query_parameters.dart';
import 'package:synquill/src/core/repository_mixins/repository_types.dart';
import 'package:synquill/src/core/synquill_data_model.dart';
import 'package:synquill/src/drift/sync_queue_dao.dart';

/// Base mixin for common DAO operations to reduce code duplication
mixin BaseDaoMixin<T> {
  /// Retrieves a model by its unique identifier as a typed model object.
  ///
  /// [id] The unique identifier of the model to fetch.
  /// [queryParams] Optional query parameters for filtering or
  /// customizing the fetch.
  /// Returns the model if found, or null otherwise.
  Future<T?> getByIdTyped(String id, {QueryParams? queryParams});

  /// Retrieves all models as typed model objects.
  ///
  /// [queryParams] Optional query parameters for filtering, sorting,
  /// or pagination.
  /// Returns a list of all models matching the query.
  Future<List<T>> getAllTyped({QueryParams? queryParams});

  /// Watches a model by its unique identifier as a typed stream.
  ///
  /// [id] The unique identifier of the model to watch.
  /// [queryParams] Optional query parameters for filtering or
  /// customizing the stream.
  /// Returns a stream that emits the model when it changes.
  Stream<T?> watchByIdTyped(String id, {QueryParams? queryParams});

  /// Watches all models as a typed stream.
  ///
  /// [queryParams] Optional query parameters for filtering, sorting,
  /// or pagination.
  /// Returns a stream that emits the list of models when any change occurs.
  Stream<List<T>> watchAllTyped({QueryParams? queryParams});

  /// Saves (inserts or updates) the given model in local storage.
  ///
  /// Returns the saved model instance.
  Future<T> saveModel(T item);

  /// Deletes the model with the given [id] from local storage.
  ///
  /// Returns the number of rows affected.
  Future<int> deleteById(String id);

  /// Deletes all models of this type from local storage.
  ///
  /// Returns the number of rows affected.
  Future<int> deleteAll();

  /// Retrieves all models whose IDs are NOT in [excludedIds],
  /// applying [queryParams] (filters, sorting, pagination) at the SQL level.
  ///
  /// This is used by
  /// [RepositoryHelpersMixin.fetchAllFromLocalWithoutPendingSyncOps]
  /// to perform a single query instead of N+1 per-item checks.
  /// When [excludedIds] is empty, this is equivalent to [getAllTyped].
  Future<List<T>> getAllExcludingIds(
    Set<String> excludedIds, {
    QueryParams? queryParams,
  });

  /// Optionally retrieves all models that do not have pending sync operations
  /// in a single SQL query (e.g. via `NOT EXISTS`).
  ///
  /// Returns `null` by default so custom DAOs that do not override this method
  /// automatically fall back to `getModelIdsWithPendingOps` +
  /// [getAllExcludingIds].
  Future<List<T>>? tryGetAllWithoutPendingSyncOps({
    QueryParams? queryParams,
  }) =>
      null;
}

/// Mixin that provides common repository operations to reduce code duplication
mixin RepositoryHelpersMixin<T extends SynquillDataModel<T>> {
  /// The DAO instance for this repository.
  ///
  /// Provides access to database operations for the model type [T].
  /// Must be implemented by concrete repository classes to enable
  /// local storage and query operations.
  DatabaseAccessor get dao;

  /// The logger instance for this repository.
  ///
  /// Used for logging repository operations, errors, and debug
  /// information. Should be used for all actions and error reporting
  /// related to repository logic.
  Logger get log;

  /// The generated database instance for this repository.
  ///
  /// Provides access to the underlying Drift database for advanced
  /// queries and sync queue management.
  GeneratedDatabase get db;

  /// The API adapter for this repository.
  ///
  /// Handles communication with the remote REST API for CRUD operations
  /// and model serialization/deserialization for type [T].
  ApiAdapterBase<T> get apiAdapter;

  /// The stream controller for repository change events.
  ///
  /// Used to emit notifications about data changes such as updates from
  /// remote cache refreshes. Must be implemented by concrete repository
  /// classes.
  StreamController<RepositoryChange<T>> get changeController;

  /// Fetches a model from local storage by its unique identifier.
  ///
  /// [id] The unique identifier of the model to fetch.
  /// [queryParams] Optional query parameters for filtering or
  /// customizing the fetch.
  /// Returns the model if found, or throws an error
  /// if the DAO is not implemented.
  Future<T?> fetchFromLocal(String id, {QueryParams? queryParams}) async {
    if (dao is BaseDaoMixin<T>) {
      return await (dao as BaseDaoMixin<T>).getByIdTyped(
        id,
        queryParams: queryParams,
      );
    }
    throw UnimplementedError(
      'DAO must implement BaseDaoMixin<${T.toString()}>',
    );
  }

  /// Fetches all models from local storage.
  ///
  /// [queryParams] Optional query parameters for filtering, sorting,
  /// or pagination.
  /// Returns a list of all models matching the query, or throws an error
  /// if the DAO is not implemented.
  Future<List<T>> fetchAllFromLocal({QueryParams? queryParams}) async {
    if (dao is BaseDaoMixin<T>) {
      return await (dao as BaseDaoMixin<T>).getAllTyped(
        queryParams: queryParams,
      );
    }
    throw UnimplementedError(
      'DAO must implement BaseDaoMixin<${T.toString()}>',
    );
  }

  /// Fetches all items from local storage, excluding items with pending
  /// sync operations.
  ///
  /// This method is used when we want to get local data but filter out
  /// items that have local changes that haven't been synced to remote yet.
  /// [queryParams] Query parameters for filtering, sorting, and pagination.
  ///
  /// Implementation uses 2 queries at most:
  /// 1. `SELECT DISTINCT model_id FROM sync_queue_items WHERE …` — get IDs
  ///    of items with pending operations (fast path: 0 queries for the model
  ///    table when there are no pending ops).
  /// 2. `SELECT … FROM model_table WHERE id NOT IN (…)` — get items,
  ///    with [queryParams] applied at the SQL level, so pagination is correct.
  Future<List<T>> fetchAllFromLocalWithoutPendingSyncOps({
    QueryParams? queryParams,
  }) async {
    if (dao is BaseDaoMixin<T>) {
      final singleQueryResult =
          (dao as BaseDaoMixin<T>).tryGetAllWithoutPendingSyncOps(
        queryParams: queryParams,
      );
      if (singleQueryResult != null) {
        return await singleQueryResult;
      }
    }

    final syncQueueDao = SyncQueueDao(db);
    final pendingIds = await syncQueueDao.getModelIdsWithPendingOps(
      T.toString(),
    );

    // Fast path: nothing pending → return all items (1 query total)
    if (pendingIds.isEmpty) {
      return fetchAllFromLocal(queryParams: queryParams);
    }

    // Slow path: exclude pending IDs via a single NOT IN SQL query (2 queries)
    return (dao as BaseDaoMixin<T>).getAllExcludingIds(
      pendingIds,
      queryParams: queryParams,
    );
  }

  /// Watches a model from local storage by its unique identifier.
  ///
  /// [id] The unique identifier of the model to watch.
  /// [queryParams] Optional query parameters for filtering or
  /// customizing the stream.
  /// Returns a stream that emits the model when it changes, or throws
  /// an error if the DAO is not implemented.
  Stream<T?> watchFromLocal(String id, {QueryParams? queryParams}) {
    if (dao is BaseDaoMixin<T>) {
      return (dao as BaseDaoMixin<T>).watchByIdTyped(
        id,
        queryParams: queryParams,
      );
    }
    throw UnimplementedError(
      'DAO must implement BaseDaoMixin<${T.toString()}>',
    );
  }

  /// Watches all models from local storage as a stream.
  ///
  /// [queryParams] Optional query parameters for filtering, sorting,
  /// or pagination.
  /// Returns a stream that emits the list of models when any change occurs,
  /// or throws an error if the DAO is not implemented.
  Stream<List<T>> watchAllFromLocal({QueryParams? queryParams}) {
    if (dao is BaseDaoMixin<T>) {
      return (dao as BaseDaoMixin<T>).watchAllTyped(queryParams: queryParams);
    }
    throw UnimplementedError(
      'DAO must implement BaseDaoMixin<${T.toString()}>',
    );
  }

  /// Saves a model to local storage.
  ///
  /// [item] The model to save.
  /// [extra] Optional extra data to associate with the save operation.
  Future<void> saveToLocal(T item, {Map<String, dynamic>? extra}) async {
    await (dao as BaseDaoMixin<T>).saveModel(item);
  }

  /// Removes a model from local storage if it exists.
  ///
  /// [id] The unique identifier of the model to remove.
  Future<void> removeFromLocalIfExists(String id) async {
    final existing = await fetchFromLocal(id, queryParams: null);
    if (existing != null) {
      await (dao as BaseDaoMixin<T>).deleteById(id);
    }
  }

  /// Truncates all data in local storage.
  ///
  /// Deletes all records from the table associated with the model type [T]
  /// without firing a remote sync operations.
  Future<void> truncateLocalStorage() async {
    await (dao as BaseDaoMixin<T>).deleteAll();
  }

  /// Checks if a model exists in local storage.
  ///
  /// [item] The model to check for existence.
  /// Returns true if the model exists, false otherwise.
  Future<bool> isExistingItem(T item) async {
    final existing = await fetchFromLocal(item.id, queryParams: null);
    return existing != null;
  }

  /// Updates the local cache with a list of models.
  ///
  /// [items] The list of models to update the cache with.
  /// This method skips updating models that have pending sync operations
  /// to avoid overwriting local changes.
  /// Emits RepositoryChange.updated events for items that are updated.
  Future<void> updateLocalCache(List<T> items) async {
    final syncQueueDao = SyncQueueDao(db);
    final updatedItems = <T>[];
    final recreatedItems = <T>[];

    await db.transaction(() async {
      final pendingIds = await syncQueueDao.getModelIdsWithPendingOps(
        T.toString(),
      );

      for (final item in items) {
        // Skip updating local cache for items that have ANY pending sync
        // operations (create, update, or delete).
        if (pendingIds.contains(item.id)) {
          continue;
        }

        // No pending operations, safe to update local cache with remote data
        await saveToLocal(item);
        updatedItems.add(item);
      }

      // After processing remote items, check for active CREATE/UPDATE
      // operations in sync queue and recreate those models from their stored
      // payload. Skip dead tasks so server-rejected records are not restored.
      final allQueueTasks = await syncQueueDao.getItemsByModelType(
        T.toString(),
      );

      for (final task in allQueueTasks) {
        final status = task['status'] as String?;
        if (status == 'dead') {
          continue;
        }

        final operation = task['op'] as String;
        final modelId = task['model_id'] as String;

        // Only recreate for CREATE and UPDATE operations
        if (operation == 'create' || operation == 'update') {
          final existing = await fetchFromLocal(modelId);
          if (existing == null) {
            try {
              final payload = task['payload'] as String;
              final modelData =
                  convert.jsonDecode(payload) as Map<String, dynamic>;
              final recreatedModel = apiAdapter.fromJson(modelData);
              await saveToLocal(recreatedModel);
              recreatedItems.add(recreatedModel);
            } catch (e) {
              log.warning(
                'Failed to recreate model $modelId from sync queue: $e',
              );
            }
          }
        }
      }
    });

    // Emit change events for updated items
    if (!changeController.isClosed) {
      for (final item in updatedItems) {
        changeController.add(RepositoryChange.updated(item));
      }

      // Emit change events for recreated items
      for (final item in recreatedItems) {
        changeController.add(RepositoryChange.created(item));
      }
    }
  }
}
