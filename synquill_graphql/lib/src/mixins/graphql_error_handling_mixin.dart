import 'package:meta/meta.dart';
import 'package:logging/logging.dart';
import 'package:synquill/synquill_contracts.dart';
import 'package:synquill/synquill_rest.dart';

/// Mixin for handling GraphQL errors and mapping them to
/// [SynquillStorageException].
mixin GraphQLErrorHandlingMixin<TModel extends SynquillDataModel<TModel>>
    on ApiAdapterBase<TModel> {
  /// Logger for error logging.
  Logger get logger;

  /// Maps a single GraphQL error from the response body to
  /// [SynquillStorageException].
  @protected
  SynquillStorageException mapGraphQLErrorToException(
    Map<String, dynamic> error,
    int? httpStatusCode,
  ) {
    final String message = error['message'] as String? ?? 'GraphQL Error';
    final rawExtensions = error['extensions'];
    final extensions = rawExtensions is Map<String, dynamic>
        ? rawExtensions
        : (rawExtensions is Map
            ? rawExtensions.map((k, v) => MapEntry(k.toString(), v))
            : null);
    final String? code = extensions?['code'] as String?;

    switch (code) {
      case 'UNAUTHENTICATED':
        return AuthenticationException(message);
      case 'FORBIDDEN':
        return AuthorizationException(message);
      case 'NOT_FOUND':
        return ApiExceptionNotFound(message);
      case 'BAD_USER_INPUT':
      case 'VALIDATION_ERROR':
        final rawFieldErrors = extensions?['fieldErrors'];
        Map<String, List<String>>? fieldErrors;
        if (rawFieldErrors is Map) {
          fieldErrors = rawFieldErrors.map((key, val) {
            if (val is List) {
              return MapEntry(
                  key.toString(), val.map((e) => e.toString()).toList());
            } else if (val is String) {
              return MapEntry(key.toString(), [val]);
            } else {
              return MapEntry(key.toString(), [val.toString()]);
            }
          });
        }
        return ValidationException(message, fieldErrors);
      case 'CONFLICT':
        return ConflictException(message);
      case 'INTERNAL_SERVER_ERROR':
        return ServerException(message);
      default:
        if (httpStatusCode == 401) {
          return AuthenticationException(message);
        }
        if (httpStatusCode == 403) {
          return AuthorizationException(message);
        }
        if (httpStatusCode == 404) {
          return ApiExceptionNotFound(message);
        }
        if (httpStatusCode == 409) {
          return ConflictException(message);
        }
        if (httpStatusCode == 410) {
          return ApiExceptionGone(message);
        }
        if (httpStatusCode != null && httpStatusCode >= 500) {
          return ServerException(message);
        }
        return ApiException(message, statusCode: httpStatusCode);
    }
  }

  /// Maps a network-level [DioException] to [SynquillStorageException].
  @protected
  SynquillStorageException mapDioErrorToSynquillStorageException(
    DioException error,
  ) {
    logger.warning(
      'Mapping DioError: ${error.type}',
      error.error,
      error.stackTrace,
    );
    if (error.type == DioExceptionType.badResponse) {
      final responseData = error.response?.data;
      final statusCode = error.response?.statusCode;
      if (responseData is Map<String, dynamic> &&
          responseData['errors'] is List &&
          (responseData['errors'] as List).isNotEmpty) {
        try {
          checkGraphQLErrors(responseData, statusCode);
        } on SynquillStorageException catch (e) {
          return e;
        }
      }
    }
    return mapDioExceptionToSynquillStorageException(error);
  }

  /// Checks the GraphQL response data for any errors and throws if present.
  @protected
  void checkGraphQLErrors(Map<String, dynamic> responseData, int? statusCode) {
    final errors = responseData['errors'];
    if (errors is! List || errors.isEmpty) {
      return;
    }

    final graphQLErrors = <Map<String, dynamic>>[];
    for (final item in errors) {
      if (item is Map<String, dynamic>) {
        graphQLErrors.add(item);
      } else if (item is Map) {
        graphQLErrors.add(item.map((k, v) => MapEntry(k.toString(), v)));
      }
    }
    if (graphQLErrors.isEmpty) return;

    final validationExceptions = <ValidationException>[];
    final otherExceptions = <SynquillStorageException>[];

    for (final error in graphQLErrors) {
      final exc = mapGraphQLErrorToException(error, statusCode);
      if (exc is ValidationException) {
        validationExceptions.add(exc);
      } else {
        otherExceptions.add(exc);
      }
    }

    if (validationExceptions.isNotEmpty) {
      final aggregatedErrors = <String, List<String>>{};
      String? firstMessage;
      for (final valExc in validationExceptions) {
        firstMessage ??= valExc.message;
        final fErrors = valExc.fieldErrors;
        if (fErrors != null) {
          fErrors.forEach((key, list) {
            aggregatedErrors.putIfAbsent(key, () => []).addAll(list);
          });
        }
      }
      throw ValidationException(
          firstMessage ?? 'Validation failed', aggregatedErrors);
    }

    if (otherExceptions.isNotEmpty) {
      throw otherExceptions.first;
    }
  }
}
