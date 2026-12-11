import 'dart:io';

/// Returns `true` if [error] is a `dart:io` [SocketException] or
/// [WebSocketException].
bool isIoNetworkException(Object error) =>
    error is SocketException || error is WebSocketException;
