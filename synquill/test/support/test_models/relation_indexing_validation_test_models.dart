// ignore_for_file: public_member_api_docs

import 'index.dart';

import 'package:synquill/synquill.dart';

/// Test model with a ManyToOne relation that should be automatically indexed
@SynquillRepository(
  relations: [
    ManyToOne(target: IndexingTestCategory, foreignKeyColumn: 'categoryId'),
  ],
)
class IndexingTestProduct extends SynquillDataModel<IndexingTestProduct> {
  @override
  final String id;
  final String name;

  /// This field should be automatically indexed since it's a foreign key
  /// for ManyToOne relation defined at repository level
  final String categoryId;

  IndexingTestProduct({
    required this.id,
    required this.name,
    required this.categoryId,
  });

  /// Required constructor for Drift integration
  IndexingTestProduct.fromDb({
    required this.id,
    required this.name,
    required this.categoryId,
    DateTime? createdAt,
    DateTime? updatedAt,
    DateTime? lastSyncedAt,
    SyncStatus? syncStatus,
  }) {
    this.syncStatus = syncStatus ?? SyncStatus.synced;
    this.createdAt = createdAt;
    this.updatedAt = updatedAt;
    this.lastSyncedAt = lastSyncedAt;
  }

  factory IndexingTestProduct.fromJson(Map<String, dynamic> json) {
    return IndexingTestProduct(
      id: json['id'] as String,
      name: json['name'] as String,
      categoryId: json['categoryId'] as String,
    );
  }

  @override
  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'name': name,
      'categoryId': categoryId,
    };
  }
}

/// Test model with OneToMany relation
@SynquillRepository(
  relations: [
    OneToMany(target: IndexingTestProduct, mappedBy: 'categoryId'),
  ],
)
class IndexingTestCategory extends SynquillDataModel<IndexingTestCategory> {
  @override
  final String id;
  final String name;

  IndexingTestCategory({
    required this.id,
    required this.name,
  });

  /// Required constructor for Drift integration
  IndexingTestCategory.fromDb({
    required this.id,
    required this.name,
    DateTime? createdAt,
    DateTime? updatedAt,
    DateTime? lastSyncedAt,
  }) {
    this.createdAt = createdAt;
    this.updatedAt = updatedAt;
    this.lastSyncedAt = lastSyncedAt;
  }

  factory IndexingTestCategory.fromJson(Map<String, dynamic> json) {
    return IndexingTestCategory(
      id: json['id'] as String,
      name: json['name'] as String,
    );
  }

  @override
  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'name': name,
    };
  }
}
