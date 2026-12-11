## 0.10.0

### Breaking Changes
- Raised minimum Dart SDK constraint to `>=3.10.0 <4.0.0`.

### Changed
- Synchronized version with core packages.

### Fixed
- `PluralizationUtils.capitalize('')` now returns `''` instead of throwing
  `RangeError`, and removed duplicate `case 'todo'` while preserving existing
  SQLite table naming.

## 0.9.0

- Added `@SynquillIdKey` for mapping `SynquillDataModel.id` to a custom API
  JSON key.
- Documented that `json_serializable` models can usually rely on
  `@JsonKey(name: ...)`, while `@SynquillIdKey` remains available as an
  explicit override or for manual serializers.

## 0.8.0

- Synchronized version with core packages.
- Fixed typo in annotation

## 0.7.0

- Synchronized version with `synquill` and `synquill_gen`.

## 0.5.0

- Initial version.
