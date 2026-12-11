import 'package:dio/dio.dart';
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:synquill/src/adapters/api_adapter.dart';
import 'package:synquill/src/core/sensitive_headers.dart';
import 'package:synquill/src/core/synquill_data_model.dart';
import 'package:synquill/src/core/synquill_storage.dart';

/// {@template dio_client_mixin}
/// Mixin that provides Dio client management functionality for API adapters.
///
/// Handles:
/// - Lazy initialization of Dio client
/// - Default configuration setup
/// - Redacted logging and error interceptors
/// - Lifecycle disposal of owned Dio instances
/// {@endtemplate}
mixin DioClientMixin<TModel extends SynquillDataModel<TModel>>
    on ApiAdapterBase<TModel> {
  Dio? _dio;
  bool _ownsDio = false;

  /// Logger instance for this adapter.
  Logger get logger => Logger('BasicApiAdapter');

  /// Access to the underlying Dio client (lazily initialized on first access).
  @protected
  Dio get dio {
    final existing = _dio;
    if (existing != null) return existing;
    final externalDio = SynquillStorage.config?.dio;
    if (externalDio != null) {
      _dio = externalDio;
      _ownsDio = false;
      return externalDio;
    }
    final created = _createDioClient();
    _dio = created;
    _ownsDio = true;
    return created;
  }

  /// Disposes the owned [Dio] client if this adapter created it.
  ///
  /// Never closes an externally injected `SynquillStorageConfig.dio`.
  @override
  void dispose() {
    if (_ownsDio && _dio != null) {
      _dio!.close(force: false);
      _dio = null;
      _ownsDio = false;
    }
  }

  Dio _createDioClient() {
    final dio = Dio();
    final config = SynquillStorage.config;

    final networkTimeout =
        config?.maximumNetworkTimeout ?? const Duration(seconds: 20);

    dio.options = BaseOptions(
      connectTimeout: networkTimeout,
      receiveTimeout: networkTimeout,
      sendTimeout: networkTimeout,
      responseType: ResponseType.json,
      followRedirects: true,
      maxRedirects: 3,
    );

    final recordRequestBody = config?.recordRequestBody ?? false;
    final recordResponseBody = config?.recordResponseBody ?? false;
    final recordRequestHeaders = config?.recordRequestHeaders ?? false;
    final recordResponseHeaders = config?.recordResponseHeaders ?? false;

    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          final buffer = StringBuffer('${options.method} ${options.uri}');
          if (recordRequestHeaders) {
            final redacted = redactHeadersForLog(options.headers);
            buffer.write(' headers=$redacted');
          }
          if (recordRequestBody && options.data != null) {
            buffer.write(' body=${options.data}');
          }
          logger.info(buffer.toString());
          return handler.next(options);
        },
        onResponse: (response, handler) {
          final buffer = StringBuffer(
            '${response.statusCode} ${response.requestOptions.uri}',
          );
          if (recordResponseHeaders) {
            final redacted = redactHeadersForLog(
              response.headers.map.map((k, v) => MapEntry(k, v.join(', '))),
            );
            buffer.write(' headers=$redacted');
          }
          if (recordResponseBody && response.data != null) {
            buffer.write(' body=${response.data}');
          }
          logger.info(buffer.toString());
          return handler.next(response);
        },
        onError: (DioException e, handler) {
          logger.severe(
            'DioError in Interceptor: ${e.type}',
            e.error,
            e.stackTrace,
          );
          return handler.next(e);
        },
      ),
    );

    return dio;
  }
}
