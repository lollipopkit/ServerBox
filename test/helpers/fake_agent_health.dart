import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:server_box/src/rust/api/protocol.dart';

/// Listens on a loopback test [HttpServer], ignoring expected peer disconnects
/// (`SocketException` / `HttpException`) when tests abort in-flight requests or
/// SSE streams during lifecycle transitions and teardown.
StreamSubscription<HttpRequest> listenAgentTestServer(
  HttpServer server,
  Future<void> Function(HttpRequest request) onRequest,
) {
  return server.listen(
    (req) => unawaited(() async {
      try {
        await onRequest(req);
      } on SocketException {
        // Expected when a test aborts an in-flight loopback connection.
      } on HttpException {
        // Expected when the client closes mid-response.
      }
    }()),
    onError: (Object error, StackTrace st) {
      if (error is! SocketException && error is! HttpException) {
        Zone.current.handleUncaughtError(error, st);
      }
    },
  );
}

/// Answers `/api/v1/health` the way a current agent does, which every client
/// asks before signing in; false for any other request, left to the caller.
Future<bool> answerAgentHealth(HttpRequest request) async {
  if (request.uri.path != '/api/v1/health') return false;
  await request.drain<void>();
  request.response
    ..headers.contentType = ContentType.json
    ..write(jsonEncode({
      'status': 'healthy',
      'protocol': monitorProtocol(),
      'min_client_protocol': monitorProtocol(),
    }));
  await request.response.close();
  return true;
}
