import 'package:logging/logging.dart';
import 'package:synquill/src/core/model_info_registry_provider.dart';
import 'package:synquill/src/core/synquill_data_model.dart';

/// Status of ID negotiation process for server-generated IDs.
enum IdNegotiationStatus {
  /// Negotiation is pending - waiting for server response
  pending,

  /// Negotiation is in progress - awaiting server assignment
  inprogress,

  /// Negotiation encountered a conflict - server and client IDs differ
  conflict,

  /// Negotiation completed successfully - server ID assigned
  completed,

  /// Negotiation failed - will retry or use fallback
  failed,

  /// Negotiation cancelled - operation aborted
  @Deprecated('Unused in v1; will be removed in v2.')
  cancelled,
}

/// Metadata for tracking server ID negotiation process
class ServerIdMetadata {
  /// Temporary client-generated ID used before server assigns real ID
  final String temporaryClientId;

  /// Current negotiation status
  final IdNegotiationStatus status;

  /// When the negotiation was initiated
  @Deprecated('Unused in v1; will be removed in v2.')
  final DateTime initiatedAt;

  /// Number of retry attempts
  @Deprecated('Unused in v1; will be removed in v2.')
  final int retryCount;

  /// Creates a [ServerIdMetadata] instance to track the server ID
  /// negotiation process.
  const ServerIdMetadata({
    required this.temporaryClientId,
    required this.status,
    @Deprecated('Unused in v1; will be removed in v2.')
    required this.initiatedAt,
    @Deprecated('Unused in v1; will be removed in v2.')
    this.retryCount = 0,
  });

  /// Create a copy with updated fields
  ServerIdMetadata copyWith({
    String? temporaryClientId,
    IdNegotiationStatus? status,
    DateTime? initiatedAt,
    int? retryCount,
  }) {
    return ServerIdMetadata(
      temporaryClientId: temporaryClientId ?? this.temporaryClientId,
      status: status ?? this.status,
      // ignore: deprecated_member_use_from_same_package
      initiatedAt: initiatedAt ?? this.initiatedAt,
      // ignore: deprecated_member_use_from_same_package
      retryCount: retryCount ?? this.retryCount,
    );
  }
}

/// Service for managing server ID negotiation without modifying user models
class IdNegotiationService<T extends SynquillDataModel<T>> {
  /// Metadata for models undergoing ID negotiation
  final Map<String, ServerIdMetadata> _serverIdMetadata = {};

  /// Maximum number of `tempId -> serverId` mappings retained in FIFO order.
  static const int maxTemporaryIdMappings = 1000;

  /// Bounded FIFO mapping from temporary client IDs to assigned server IDs.
  static final Map<String, String> _temporaryIdMappings = {};

  /// Records a `tempId -> serverId` mapping in bounded FIFO order.
  static void recordTemporaryIdMapping(String tempId, String serverId) {
    if (tempId.isEmpty || serverId.isEmpty || tempId == serverId) return;
    _temporaryIdMappings.remove(tempId);
    _temporaryIdMappings[tempId] = serverId;
    while (_temporaryIdMappings.length > maxTemporaryIdMappings) {
      _temporaryIdMappings.remove(_temporaryIdMappings.keys.first);
    }
  }

  /// Resolves [id] to its assigned server ID if a mapping exists, else `null`.
  static String? resolveTemporaryId(String id) {
    var current = _temporaryIdMappings[id];
    if (current == null) return null;
    final visited = <String>{id};
    while (_temporaryIdMappings.containsKey(current) && visited.add(current!)) {
      current = _temporaryIdMappings[current];
    }
    return current;
  }

  /// Clears all recorded `tempId -> serverId` mappings.
  static void clearTemporaryIdMappings() {
    _temporaryIdMappings.clear();
  }

  /// Logger for this service
  static final Logger _log = Logger('IdNegotiationService');

  /// Whether this model type uses server-generated IDs
  final bool usesServerGeneratedId;

  /// JSON key that represents [SynquillDataModel.id] in API payloads.
  final String idJsonKey;

  /// Constructor
  IdNegotiationService({
    required this.usesServerGeneratedId,
    String? idJsonKey,
  }) : idJsonKey = idJsonKey ?? ModelInfoRegistryProvider.getIdJsonKey('$T') {
    if (this.idJsonKey.isEmpty) {
      throw ArgumentError.value(
        this.idJsonKey,
        'idJsonKey',
        'ID JSON key cannot be empty',
      );
    }
  }

  /// Check if a model uses server-generated IDs
  bool modelUsesServerGeneratedId(T model) {
    return usesServerGeneratedId;
  }

  /// Check if a model has a temporary ID (awaiting server assignment)
  bool hasTemporaryId(T model) {
    if (!usesServerGeneratedId) {
      return false;
    }
    final metadata = _serverIdMetadata[model.id];

    final result =
        metadata != null && metadata.status == IdNegotiationStatus.pending;

    return result;
  }

  /// Get the temporary client ID for a model (if any)
  String? getTemporaryClientId(T model) {
    if (!usesServerGeneratedId) return null;
    return _serverIdMetadata[model.id]?.temporaryClientId;
  }

  /// Mark a model as having a temporary ID before server assignment
  void markAsTemporary(T model, String temporaryClientId) {
    if (!usesServerGeneratedId) return;

    _serverIdMetadata[model.id] = ServerIdMetadata(
      temporaryClientId: temporaryClientId,
      status: IdNegotiationStatus.pending,
      // ignore: deprecated_member_use_from_same_package
      initiatedAt: DateTime.now(),
    );

    _log.fine('Marked model ${model.id} as temporary with client ID: '
        '$temporaryClientId');
  }

  /// Marks ID negotiation as completed for [temporaryId] -> [serverId],
  /// including when the server accepts [temporaryId] unchanged.
  void completeIdNegotiation(String temporaryId, String serverId) {
    final existing = _serverIdMetadata.remove(temporaryId);
    if (existing != null) {
      _serverIdMetadata[serverId] = existing.copyWith(
        status: IdNegotiationStatus.completed,
      );
    }
    if (temporaryId != serverId) {
      recordTemporaryIdMapping(temporaryId, serverId);
    }
  }

  /// Create a new model instance with a different ID
  /// This is used during ID negotiation when server assigns a different ID
  T replaceIdEverywhere(T model, String newId) {
    if (!usesServerGeneratedId) {
      throw StateError('Cannot replace ID for client-generated ID model');
    }

    // Get the temporary client ID before creating new instance
    final tempClientId = getTemporaryClientId(model);

    // Create new instance with server-assigned ID
    final json = Map<String, dynamic>.from(model.toJson());
    json[idJsonKey] = newId;
    final newModel = model.fromJson(json);

    recordTemporaryIdMapping(model.id, newId);
    if (tempClientId != null && tempClientId != model.id) {
      recordTemporaryIdMapping(tempClientId, newId);
    }

    // Transfer metadata to new ID if we had temporary metadata
    // Mark the negotiation as completed, so hasTemporaryId returns false
    if (tempClientId != null && _serverIdMetadata.containsKey(model.id)) {
      final metadata = _serverIdMetadata.remove(model.id)!;
      _serverIdMetadata[newId] = metadata.copyWith(
        status: IdNegotiationStatus.completed,
      );

      _log.info('Replaced ID everywhere: ${model.id} -> $newId '
          '(temp: $tempClientId)');
    }

    return newModel;
  }
}
