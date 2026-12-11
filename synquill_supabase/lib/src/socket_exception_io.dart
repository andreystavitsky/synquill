import 'dart:io';

/// Returns `true` when [error] is a `dart:io` [SocketException].
bool isSocketException(Object? error) => error is SocketException;
