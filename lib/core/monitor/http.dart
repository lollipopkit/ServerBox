import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:fl_lib/fl_lib.dart';
import 'package:meta/meta.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/monitor/dial_hooks.dart';
import 'package:server_box/core/monitor/http_admin.dart';
import 'package:server_box/core/monitor/http_fs.dart';
import 'package:server_box/core/monitor/http_overview.dart';
import 'package:server_box/core/monitor/http_plugin.dart';
import 'package:server_box/core/monitor/http_transport.dart';
import 'package:server_box/core/monitor/monitor_login_devices.dart';
import 'package:server_box/core/plugin/plugin_objection.dart';
import 'package:server_box/core/transport/dial_cancel.dart';
import 'package:server_box/core/transport/loopback_bridge.dart';
import 'package:server_box/core/transport/route_transport.dart';
import 'package:server_box/core/transport/transport_errors.dart';
import 'package:server_box/core/utils/cert_fingerprint.dart';
import 'package:server_box/core/utils/late_value.dart';
import 'package:server_box/core/utils/secure_endpoint.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/monitor/monitor_capabilities.dart';
import 'package:server_box/data/model/server/monitor/monitor_exec_output.dart';
import 'package:server_box/data/res/default.dart';
import 'package:server_box/src/rust/api/bmc.dart' show certPinAccepts;
import 'package:server_box/src/rust/api/protocol.dart';

export 'package:server_box/core/monitor/http_admin.dart';
export 'package:server_box/core/monitor/http_fs.dart';
export 'package:server_box/core/monitor/http_overview.dart';
export 'package:server_box/core/monitor/http_plugin.dart';
export 'package:server_box/core/monitor/http_transport.dart';

/// Opens a [RouteTransport] to [uri] for [MonitorHttpClient] when reaching a
/// Monitor through a route hop chain (SSH, proxy, Tailscale, or another
/// Monitor relay) (#2107).
typedef MonitorTransportOpener =
    Future<RouteTransport> Function(
      Uri uri,
      Duration timeout,
      DialCancel? cancel,
    );

/// Talks to one `MonitorNode`'s agent. Long-lived surfaces (status poll,
/// Monitor tab, settings, terminals, web apps, file browsers, Agent tasks)
/// share one through `RouteDialService.acquireMonitor`; a one-shot task (a
/// sync, a sheet) makes its own through the route layer.
///
/// Connects to [node]'s URL directly, or through [transportOpener] when the
/// route layer reaches it over hops: which address to use, and failing over
/// between them, is the route layer's.
class MonitorHttpClient extends MonitorHttpTransport
    with
        MonitorFsHttp,
        MonitorOverviewHttp,
        MonitorAdminHttp,
        MonitorPluginHttp {
  /// [deviceGeneration] is [node]'s `MonitorLoginDevices.generationOf` when
  /// [node] was read, for one read earlier than this client is made.
  MonitorHttpClient(
    this.node, {
    this.pwd,
    this.transportOpener,
    this.connectTimeout = kConnectTimeout,
    int? deviceGeneration,
  }) : _legacyUser = null,
       _initialDeviceGen =
           deviceGeneration ?? MonitorLoginDevices.generationOf(node.id);

  /// For updating an agent too old for this app, which refuses it otherwise:
  /// signs in without asking its protocol, as [legacyUser] when given. Ask it
  /// only what updating needs.
  ///
  /// TODO: remove once no agent from before the one-account agent is left.
  MonitorHttpClient.toUpdate(
    this.node, {
    this.pwd,
    this._legacyUser,
    this.transportOpener,
  }) : connectTimeout = kConnectTimeout,
       _protocolChecked = true,
       _initialDeviceGen = MonitorLoginDevices.generationOf(node.id);

  static const _sendTimeout = Duration(seconds: 30);
  static const _receiveTimeout = Duration(seconds: 30);
  // `/api/v1/exec` enforces its own server-side timeout (60s default, often
  // configured higher), so Dio's 30s default must not cut off valid runs.
  static const _execReceiveTimeout = Duration(minutes: 5);
  // Uploads stream up to gigabytes; do not cap total send time, instead abort
  // only when body streaming stalls for this long, and allow staging/fsync/
  // rename headroom before the final JSON response.
  static const _uploadIdleTimeout = Duration(seconds: 30);
  static const _uploadReceiveTimeout = Duration(minutes: 10);

  final MonitorNode node;

  /// The password of [node]'s `MonitorCredential`.
  final String? pwd;

  /// The account name an agent from before it had one account signs in with.
  ///
  /// TODO: remove with [MonitorHttpClient.toUpdate].
  final String? _legacyUser;

  /// Generation of [node] when it was read, so a URL edit since (before or
  /// during `_checkProtocol` / `/login` included) stops the stale response
  /// from storing a device token under the edited node.
  final int _initialDeviceGen;

  /// Opens the connection when [node] is reached through hops (#2107).
  final MonitorTransportOpener? transportOpener;

  /// How long opening a connection may take, hops included.
  final Duration connectTimeout;

  /// How long an idle connection is offered to the next request: less than the
  /// agent keeps it (75s; 5s without [MonitorFeature.keepAlive]) and below
  /// common 60s reverse-proxy idle timeouts, or a request can go out as the
  /// agent or proxy closes it, and fail.
  @visibleForTesting
  static ({Duration legacy, Duration current}) idleTimeouts = (
    legacy: const Duration(seconds: 4),
    current: const Duration(seconds: 50),
  );

  Duration get _idleTimeout =>
      _keepsAlive ? idleTimeouts.current : idleTimeouts.legacy;

  Dio? _dio;

  /// The client [_dio] sends through. An upgrade opens one of its own.
  HttpClient? _http;
  String? _token;

  /// Whether `/health` said the two of us understand each other; asked once,
  /// before the first sign-in. An agent replaced later by one that no longer
  /// answers this app says so with `426` instead.
  bool _protocolChecked = false;
  Future<void>? _loginFuture;
  bool _disposed = false;

  /// Completes on [dispose]: a sign-in of this client others wait for stops
  /// holding them (`MonitorLoginDevices.signingIn`).
  final _abandoned = Completer<void>();

  /// [node]'s URL without its trailing slash, as the key device tokens are
  /// kept under.
  String get _addr {
    final addr = node.url.toString().trim();
    return addr.endsWith('/') ? addr.substring(0, addr.length - 1) : addr;
  }

  /// The agent's address, which a proxy without a host of its own shares.
  @override
  Uri get agentUri => Uri.parse(_addr);

  /// [_addr], refused when this connection may not use it in plaintext.
  String _checkedAddr() {
    if (!isSecureRemoteEndpoint(node.url, allowInsecure: node.allowInsecure)) {
      throw MonitorHttpErr(
        type: MonitorHttpErrType.net,
        message: l10n.monitorHttpsRequired,
      );
    }
    return _addr;
  }

  Dio _session() {
    if (_disposed) throw StateError('MonitorHttpClient disposed');
    final existing = _dio;
    if (existing != null) return existing;
    final dio =
        Dio(
            BaseOptions(
              baseUrl: _checkedAddr(),
              connectTimeout: connectTimeout,
              sendTimeout: _sendTimeout,
              // An agent answers where it is asked; a 3xx would take the
              // request, and its token, to an address no route vouches for.
              followRedirects: false,
              receiveTimeout: _receiveTimeout,
              headers: {MonitorProtocol.header: '${MonitorProtocol.current}'},
            ),
          )
          ..httpClientAdapter = IOHttpClientAdapter(
            createHttpClient: () => _http = _httpClient(),
          );
    _dio = dio;
    return dio;
  }

  /// The certificate a handshake refused, for [_certErr]. Kept, not taken:
  /// the pin is fixed for this client's life (a changed credential is a new
  /// client), so a certificate refused once is refused on every connection,
  /// and requests failing together all read it.
  X509Certificate? _refusedCert;

  /// Trusts what the system trusts, and otherwise only the certificate
  /// [MonitorNode.certSha256] names — an agent's own self-signed
  /// one, accepted by the user once (`sbm_redfish`'s `cert_pin_accepts`).
  HttpClient _httpClient() {
    final client = HttpClient()
      ..idleTimeout = _idleTimeout
      ..badCertificateCallback = (cert, _, _) {
        if (certPinAccepts(pin: node.certSha256, der: cert.der)) return true;
        _refusedCert = cert;
        return false;
      };
    if (transportOpener case final opener?) {
      client.findProxy = (_) => 'DIRECT';
      client.connectionFactory = (uri, _, _) async {
        // A test's network ([MonitorDialHooks]) speaks plain HTTP at every
        // address, as it does straight to one.
        final useTls =
            (uri.isScheme('https') || uri.isScheme('wss')) &&
            MonitorDialHooks.current == null;
        if (!useTls) {
          return LoopbackSocketBridge.startConnect(
            (cancel) => opener(uri, connectTimeout, cancel),
            bridgeTimeout: connectTimeout,
          );
        }
        final cancel = DialCancel();
        void Function()? abortTransport;
        SecureSocket? secureSock;
        final secureFuture = () async {
          final transport = await opener(uri, connectTimeout, cancel);
          if (cancel.isCancelled) {
            transport.destroy();
            throw const DialCancelledException();
          }
          final (:socket, :abort) = await LoopbackSocketBridge.bridge(
            transport,
            timeout: connectTimeout,
            cancel: cancel,
          );
          abortTransport = abort;
          if (cancel.isCancelled) {
            abort();
            socket.destroy();
            throw const DialCancelledException();
          }
          final handshake = SecureSocket.secure(
            socket,
            host: uri.host,
            onBadCertificate: (cert) {
              if (certPinAccepts(pin: node.certSha256, der: cert.der)) {
                return true;
              }
              _refusedCert = cert;
              return false;
            },
          );
          unawaited(
            handshake.then<void>(
              (lateSock) {
                if (cancel.isCancelled) lateSock.destroy();
              },
              onError: (Object _) {},
            ),
          );
          try {
            final secure = await handshake.timeout(
              connectTimeout,
              onTimeout: () {
                cancel.cancel();
                abort();
                throw TimeoutException(
                  'Route TLS handshake timed out',
                  connectTimeout,
                );
              },
            );
            secureSock = secure;
            if (cancel.isCancelled) {
              secure.destroy();
              abort();
              throw const DialCancelledException();
            }
            return secure;
          } catch (_) {
            abort();
            rethrow;
          }
        }();
        secureFuture.ignore();
        return ConnectionTask.fromSocket(
          secureFuture,
          () {
            cancel.cancel();
            abortTransport?.call();
            secureSock?.destroy();
          },
        );
      };
      return client;
    }
    if (MonitorDialHooks.current case final hooks?) {
      client.findProxy = (_) => 'DIRECT';
      client.connectionFactory = (uri, _, _) async {
        final socket = await hooks.connect(MonitorDialAttempt(uri: uri));
        return ConnectionTask.fromSocket(Future.value(socket), () {});
      };
    }
    return client;
  }

  /// [cause] as the certificate refusal it is, when the handshake refused one.
  MonitorHttpErr? _certErr(Object? cause) {
    final cert = _refusedCert;
    if (cert == null || cause is! HandshakeException) return null;
    final info = certInfoOf(cert);
    final pin = node.certSha256;
    final changed = pin != null && pin.isNotEmpty;
    return MonitorHttpErr(
      type: changed ? MonitorHttpErrType.certChanged : MonitorHttpErrType.certUnconfirmed,
      message: info.prettyFingerprint,
      cause: cause,
      cert: info,
      previousFingerprint: changed ? pin : null,
      nodeId: node.id,
    );
  }

  /// Performs unauthenticated TCP + TLS + `certSha256` + `/api/v1/health`
  /// verification without sending `/login` credentials — used by `RouteDialer`
  /// so Monitor races verify candidates before authenticating the winner (#2107).
  Future<void> probeHealth({DialCancel? cancel}) async {
    cancel?.throwIfCancelled();
    final cancelToken = CancelToken();
    final disposeCancel = cancel?.listen(() {
      if (!cancelToken.isCancelled) cancelToken.cancel('Dial cancelled');
    });
    try {
      await _checkProtocol(cancelToken: cancelToken);
      cancel?.throwIfCancelled();
    } on DioException catch (e) {
      if (cancel != null && cancel.isCancelled) {
        throw const DialCancelledException();
      }
      _rethrowRouteDialError(e);
      throw _toMonitorHttpErr(e);
    } finally {
      disposeCancel?.call();
    }
  }

  /// Signs into the agent once (called on the winning Monitor candidate after
  /// [probeHealth] succeeds). A client disposed before or during it is not
  /// signed in, and says so.
  Future<void> authenticate() async {
    await _login();
    if (_disposed || _token == null) {
      throw const MonitorHttpErr(type: MonitorHttpErrType.cancelled);
    }
  }

  /// Whether this client has not been disposed and can still serve requests.
  bool get isAlive => !_disposed;

  /// Whether this agent has advertised `stream_half_close` in `/capabilities` (#2117).
  bool get supportsStreamHalfClose => _supportsStreamHalfClose;
  bool _supportsStreamHalfClose = false;

  /// Whether this agent has advertised [MonitorFeature.keepAlive].
  bool _keepsAlive = false;

  bool get supportsTmuxControl => _supportsTmuxControl;
  bool _supportsTmuxControl = false;

  /// [supportsStreamHalfClose] once [capabilities] has answered on this
  /// client, null before: an agent's features do not change under one client.
  bool? get knownStreamHalfClose =>
      _capabilitiesRead ? _supportsStreamHalfClose : null;
  var _capabilitiesRead = false;

  Future<void> _login() {
    final existing = _loginFuture;
    if (existing != null) return existing;
    final future = _loginImpl();
    _loginFuture = future;
    return future.whenComplete(() {
      if (identical(_loginFuture, future)) _loginFuture = null;
    });
  }

  /// What this device is called in the agent's list of signed-in devices.
  @visibleForTesting
  static String get deviceName => 'ServerBox on ${Pfs.type.name} (${Platform.localHostname})';

  Future<void> _loginImpl() async {
    if (_disposed) return;
    // Re-authentication may follow an agent restart or version change; reset
    // keep-alive before sending `/login` so its pooled connection uses the
    // conservative timeout immediately.
    _keepsAlive = false;
    _http?.idleTimeout = _idleTimeout;
    final pwd = this.pwd ?? '';
    try {
      await _checkProtocol();
      if (_disposed) return;
      final resp = await MonitorLoginDevices.signingIn(
        _addr,
        nodeId: node.id,
        generation: _initialDeviceGen,
        abandoned: _abandoned.future,
        (device) async {
          final resp = await _object(
            '/api/v1/login',
            method: 'POST',
            // TODO: drop `username` with [MonitorHttpClient.toUpdate].
            data: {'username': ?_legacyUser, 'password': pwd, 'device': ?device, 'name': deviceName},
          );
          if (resp['device'] case final String issued when issued.isNotEmpty) {
            await MonitorLoginDevices.remember(
              _addr,
              issued,
              nodeId: node.id,
              expectedGeneration: _initialDeviceGen,
            );
          }
          return resp;
        },
      );
      if (_disposed) return;
      final token = resp['token'] as String?;
      if (token == null || token.isEmpty) {
        throw const MonitorHttpErr(
          type: MonitorHttpErrType.loginFailed,
          message: 'Empty token in login response',
        );
      }
      _token = token;
      // Re-authentication may follow an agent restart or version change.
      _capabilitiesRead = false;
      _supportsStreamHalfClose = false;
      _supportsTmuxControl = false;
      _session().options.headers['Authorization'] = 'Bearer $token';
    } on DioException catch (e) {
      if (_disposed) return;
      _rethrowRouteDialError(e);
      // An agent from before it had one account wants a user name, and its
      // JSON extractor refuses a body without one before anything else.
      // TODO: remove with [MonitorHttpClient.toUpdate].
      final status = e.response?.statusCode;
      if ((status == 400 || status == 422) && '${e.response?.data}'.contains('username')) {
        throw MonitorHttpErr(type: MonitorHttpErrType.agentTooOld, message: l10n.monitorAgentTooOld);
      }
      throw _toMonitorHttpErr(e);
    }
  }

  /// Refuses an agent this app cannot talk to, before signing in to it —
  /// `sbm_parser::protocol::compat` on what `/health` says.
  Future<void> _checkProtocol({CancelToken? cancelToken}) async {
    if (_protocolChecked) return;
    Map<String, dynamic> health = const {};
    try {
      health = await _object('/api/v1/health', cancelToken: cancelToken);
    } on DioException catch (e) {
      // An agent from before `/health` has no such route: too old. Anything
      // else — a proxy's error page, a link that failed — is that error, not
      // a reason to update an agent that may be current.
      if (e.response?.statusCode != 404) rethrow;
    }
    final agent = switch (health['protocol']) {
      final int n => n,
      _ => null,
    };
    final minClient = switch (health['min_client_protocol']) {
      final int n => n,
      _ => null,
    };
    switch (monitorProtocolCompat(agent: agent, minClient: minClient)) {
      case ProtocolCompat.ok:
        _protocolChecked = true;
      case ProtocolCompat.agentTooOld:
        throw MonitorHttpErr(type: MonitorHttpErrType.agentTooOld, message: l10n.monitorAgentTooOld);
      case ProtocolCompat.clientTooOld:
        throw MonitorHttpErr(type: MonitorHttpErrType.clientTooOld, message: l10n.monitorClientTooOld);
    }
  }

  /// A JSON object from [path], or a [MonitorHttpErr] saying what came instead.
  ///
  /// Typed as `dynamic` on the way in and checked here rather than asking Dio
  /// to cast the body for us: that cast runs before the status code is looked
  /// at, so an endpoint the agent does not have — a 404 with a line of text —
  /// surfaced as a type-cast error naming two Dart types, which says nothing
  /// about what went wrong.
  Future<Map<String, dynamic>> _object(
    String path, {
    String method = 'GET',
    Object? data,
    Map<String, dynamic>? query,
    CancelToken? cancelToken,
    Duration? sendTimeout,
    Duration? receiveTimeout,
  }) async {
    final resp = await _session().request<dynamic>(
      path,
      data: data,
      queryParameters: query,
      cancelToken: cancelToken,
      options: Options(
        method: method,
        sendTimeout: sendTimeout,
        receiveTimeout: receiveTimeout,
      ),
    );
    final body = resp.data;
    if (body is Map<String, dynamic>) return body;
    throw MonitorHttpErr(
      type: MonitorHttpErrType.invalidResponse,
      message: body == null || (body is String && body.isEmpty)
          ? 'Empty $path response'
          : '$path answered with ${body.runtimeType}, not a JSON object',
    );
  }

  Future<T> _authed<T>(
    Future<T> Function() fn, {
    CancelToken? cancelToken,
  }) async {
    if (_disposed || (cancelToken?.isCancelled ?? false)) {
      throw const MonitorHttpErr(type: MonitorHttpErrType.cancelled);
    }
    if (_token == null) {
      await _login();
    }
    if (_disposed || _token == null || (cancelToken?.isCancelled ?? false)) {
      throw const MonitorHttpErr(type: MonitorHttpErrType.cancelled);
    }
    final used = _token;
    try {
      return await fn();
    } on DioException catch (e) {
      if (e.response?.statusCode == 401) {
        // Token expired/invalid: re-login once if no other caller has already
        // refreshed it, then retry.
        if (identical(_token, used)) _token = null;
        if (_token == null) await _login();
        if (_disposed || _token == null || (cancelToken?.isCancelled ?? false)) {
          throw const MonitorHttpErr(type: MonitorHttpErrType.cancelled);
        }
        try {
          return await fn();
        } on DioException catch (e2) {
          throw _toMonitorHttpErr(e2);
        }
      }
      throw _toMonitorHttpErr(e);
    }
  }

  // ------------------------------------------------ transport primitives

  @override
  Future<Map<String, dynamic>> getObject(
    String path, {
    Map<String, dynamic>? query,
    CancelToken? cancelToken,
    Duration? receiveTimeout,
  }) => _authed(
    () => _object(
      path,
      query: query,
      cancelToken: cancelToken,
      receiveTimeout: receiveTimeout,
    ),
    cancelToken: cancelToken,
  );

  @override
  Future<Map<String, dynamic>> postObject(
    String path, {
    Object? data,
    Map<String, dynamic>? query,
    CancelToken? cancelToken,
    Duration? sendTimeout,
    Duration? receiveTimeout,
  }) => _authed(
    () => _object(
      path,
      method: 'POST',
      data: data,
      query: query,
      cancelToken: cancelToken,
      sendTimeout: sendTimeout,
      receiveTimeout: receiveTimeout,
    ),
    cancelToken: cancelToken,
  );

  @override
  Future<Map<String, dynamic>> putObject(
    String path, {
    Object? data,
    Map<String, dynamic>? query,
    CancelToken? cancelToken,
    Duration? sendTimeout,
    Duration? receiveTimeout,
  }) => _authed(
    () => _object(
      path,
      method: 'PUT',
      data: data,
      query: query,
      cancelToken: cancelToken,
      sendTimeout: sendTimeout,
      receiveTimeout: receiveTimeout,
    ),
    cancelToken: cancelToken,
  );

  @override
  Future<Response<dynamic>> getRaw(
    String path, {
    Map<String, dynamic>? query,
    CancelToken? cancelToken,
    bool Function(int? status)? validateStatus,
  }) => requestRaw(
    'GET',
    path,
    query: query,
    cancelToken: cancelToken,
    validateStatus: validateStatus,
  );

  @override
  Future<Response<dynamic>> requestRaw(
    String method,
    String path, {
    Object? data,
    Map<String, dynamic>? query,
    CancelToken? cancelToken,
    bool Function(int? status)? validateStatus,
  }) => _authed(
    () => _session().request<dynamic>(
      path,
      data: data,
      queryParameters: query,
      cancelToken: cancelToken,
      options: Options(
        method: method,
        validateStatus: validateStatus == null
            ? null
            : (status) =>
                  status != 401 && status != 426 && validateStatus(status),
      ),
    ),
    cancelToken: cancelToken,
  );

  Future<void> _sendVoid(
    String method,
    String path, {
    Object? data,
    Map<String, dynamic>? query,
    CancelToken? cancelToken,
  }) => _authed(
    () async {
      await _session().request<dynamic>(
        path,
        data: data,
        queryParameters: query,
        cancelToken: cancelToken,
        options: Options(method: method),
      );
    },
    cancelToken: cancelToken,
  );

  @override
  Future<void> postVoid(
    String path, {
    Object? data,
    Map<String, dynamic>? query,
    CancelToken? cancelToken,
  }) => _sendVoid(
    'POST',
    path,
    data: data,
    query: query,
    cancelToken: cancelToken,
  );

  @override
  Future<void> putVoid(
    String path, {
    Object? data,
    Map<String, dynamic>? query,
    CancelToken? cancelToken,
  }) => _sendVoid(
    'PUT',
    path,
    data: data,
    query: query,
    cancelToken: cancelToken,
  );

  @override
  Future<void> delete(
    String path, {
    Object? data,
    Map<String, dynamic>? query,
    CancelToken? cancelToken,
  }) => _sendVoid(
    'DELETE',
    path,
    data: data,
    query: query,
    cancelToken: cancelToken,
  );

  @override
  Future<Stream<List<int>>> openByteStream(
    String path, {
    Map<String, dynamic>? query,
    CancelToken? cancelToken,
    Duration? receiveTimeout,
  }) async {
    final body = await _authed(() async {
      final resp = await _session().get<ResponseBody>(
        path,
        queryParameters: query,
        cancelToken: cancelToken,
        options: Options(
          responseType: ResponseType.stream,
          receiveTimeout: receiveTimeout,
        ),
      );
      final body = resp.data;
      if (body == null) {
        throw MonitorHttpErr(
          type: MonitorHttpErrType.invalidResponse,
          message: 'Empty $path response',
        );
      }
      return body;
    }, cancelToken: cancelToken);
    if (cancelToken?.isCancelled ?? false) {
      // Cancelled while the headers arrived: the body still holds the
      // connection until it is cancelled.
      unawaited(body.stream.listen(null).cancel());
      throw const MonitorHttpErr(type: MonitorHttpErrType.cancelled);
    }
    // A body cut short fails as the request would have. Once [cancelToken] has
    // fired, whatever ends the body is that: a last lease's close drops the
    // connection before Dio reports the cancel.
    return body.stream.cast<List<int>>().transform(
      StreamTransformer<List<int>, List<int>>.fromHandlers(
        handleError: (e, s, sink) => sink.addError(switch (e) {
          _ when cancelToken?.isCancelled ?? false => const MonitorHttpErr(
            type: MonitorHttpErrType.cancelled,
          ),
          final DioException e => _toMonitorHttpErr(e),
          _ => _transportErr(e) ?? e,
        }, s),
      ),
    );
  }

  @override
  Future<Object?> uploadStream(
    String method,
    String path,
    Stream<List<int>> Function() open, {
    Map<String, Object?>? query,
    int? size,
    String type = 'application/octet-stream',
    CancelToken? cancelToken,
    Duration? idleTimeout,
  }) => _authed(
    () => _upload(
      method,
      path,
      open(),
      query: query,
      size: size,
      type: type,
      cancel: cancelToken,
      idleTimeout: idleTimeout,
    ),
    cancelToken: cancelToken,
  );

  static void _forwardCancel(CancelToken? source, CancelToken target) {
    if (source == null) return;
    if (source.isCancelled) {
      if (!target.isCancelled) {
        target.cancel(source.cancelError?.error);
      }
      return;
    }
    unawaited(
      source.whenCancel.then((err) {
        if (!target.isCancelled) {
          target.cancel(err.error);
        }
      }),
    );
  }

  /// Sends [body] for as long as it takes, given up only when nothing of it
  /// has gone for [idleTimeout]: how long it may take is up to its size and the
  /// link. Answers what the agent said.
  Future<Object?> _upload(
    String method,
    String path,
    Stream<List<int>> body, {
    Map<String, Object?>? query,
    int? size,
    String type = 'application/octet-stream',
    CancelToken? cancel,
    Duration? idleTimeout,
  }) async {
    final effectiveIdleTimeout = idleTimeout ?? _uploadIdleTimeout;
    final internalCancel = CancelToken();
    var stalled = false;
    var finished = false;
    Timer? idleTimer;
    void armIdleTimer() {
      if (finished || effectiveIdleTimeout <= Duration.zero) return;
      idleTimer?.cancel();
      idleTimer = Timer(effectiveIdleTimeout, () {
        if (finished || internalCancel.isCancelled) return;
        stalled = true;
        internalCancel.cancel('Monitor upload stalled');
      });
    }
    _forwardCancel(cancel, internalCancel);
    final trackedStream = body.transform(
      StreamTransformer<List<int>, List<int>>.fromHandlers(
        handleData: (chunk, sink) {
          if (chunk.isNotEmpty) armIdleTimer();
          sink.add(chunk);
        },
        handleDone: (sink) {
          // Body stream handed off; receiveTimeout now bounds server staging.
          idleTimer?.cancel();
          idleTimer = null;
          sink.close();
        },
      ),
    );
    armIdleTimer();
    try {
      final resp = await _session().request<dynamic>(
        path,
        queryParameters: query,
        data: trackedStream,
        cancelToken: internalCancel,
        options: Options(
          method: method,
          sendTimeout: Duration.zero,
          receiveTimeout: _uploadReceiveTimeout,
          // Dio will not set one for a stream, and the agent needs to know
          // where the body ends. Null sends it chunked, which the agent reads
          // to completion either way.
          headers: {
            Headers.contentTypeHeader: type,
            Headers.contentLengthHeader: ?size,
          },
        ),
      );
      return resp.data;
    } on DioException {
      if (stalled) {
        throw MonitorHttpErr(
          type: MonitorHttpErrType.net,
          message: libL10n.timedOut,
          cause: TimeoutException(
            'Monitor upload stalled',
            effectiveIdleTimeout,
          ),
        );
      }
      rethrow;
    } finally {
      finished = true;
      idleTimer?.cancel();
    }
  }

  /// Whether the agent still takes [token], one of [issueWatchToken]'s: asked
  /// with it alone, no sign-in. Null when the answer does not say.
  Future<bool?> takesWatchToken(String token) async {
    if (_disposed) {
      throw const MonitorHttpErr(type: MonitorHttpErrType.cancelled);
    }
    try {
      final resp = await _session().get<dynamic>(
        '/api/v1/status',
        options: Options(
          headers: {'Authorization': 'Bearer $token'},
          validateStatus: (_) => true,
        ),
      );
      return switch (resp.statusCode) {
        200 => true,
        401 => false,
        _ => null,
      };
    } on DioException catch (e) {
      if (_disposed) {
        throw const MonitorHttpErr(type: MonitorHttpErrType.cancelled);
      }
      _rethrowRouteDialError(e);
      throw _toMonitorHttpErr(e);
    }
  }

  /// Runs one command on the agent's machine and collects what it printed.
  ///
  /// [cmd] is handed to a POSIX shell, so it may be a pipeline or a script.
  /// [stdin] is written before the command's input closes — a sudo password
  /// with no terminal to type it into. The agent caps output and running time
  /// and reports when it had to; see [MonitorExecOutput].
  ///
  /// Answers 403 when the agent refuses this connection (plaintext HTTP
  /// without its `allow_insecure`), which it re-checks per request: what
  /// `/capabilities` said earlier decides what the app *offers*, not what the
  /// agent allows.
  Future<MonitorExecOutput> exec(
    String cmd, {
    String? stdin,
    Map<String, String>? env,
    Duration? receiveTimeout,
  }) {
    return _authed(() async {
      try {
        return MonitorExecOutput.fromJson(
          await _object(
            '/api/v1/exec',
            method: 'POST',
            data: {
              'cmd': cmd,
              'stdin': ?stdin,
              if (env != null && env.isNotEmpty) 'env': env,
            },
            receiveTimeout: receiveTimeout ?? _execReceiveTimeout,
          ),
        );
      } on DioException catch (e) {
        // Both are told apart from a generic failure because they are the ones
        // the user can do something about, and because retrying neither will
        // ever help.
        switch (e.response?.statusCode) {
          case 403:
            // Typed rather than worded: a caller has to tell "the agent said
            // no" from "the agent could not be reached", and only the type
            // survives being wrapped on the way up.
            throw const MonitorHttpErr(
              type: MonitorHttpErrType.notGranted,
              message:
                  'The Monitor refuses to run commands over this '
                  'connection.',
            );
          case 404:
            throw MonitorHttpErr(
              type: MonitorHttpErrType.agentTooOld,
              message:
                  'This Monitor has no command endpoint. It is older '
                  'than this app expects; update the Monitor.\n$e',
              cause: e,
            );
          default:
            rethrow;
        }
      }
    });
  }

  /// What a refusal means, from its status and the agent's
  /// `{"error": code, "message": ...}` body; null for a 401 and for anything
  /// that is not one of these.
  @visibleForTesting
  static MonitorHttpErr? accessErr(int? status, Object? body) {
    final code = body is Map ? body['error'] : null;
    final said = body is Map ? body['message'] : null;
    final type = switch ((status, code)) {
      (403, 'reauth') => MonitorHttpErrType.reauth,
      (403, 'sudo_password') => MonitorHttpErrType.sudoRefused,
      // The agent's transport check (`authz::Why::InsecureTransport`): only
      // the link changes this answer, as for `/exec` and `/ws-ticket`.
      (403, _) when said == 'insecure_transport' => MonitorHttpErrType.notGranted,
      (409, _) => MonitorHttpErrType.conflict,
      (403, _) => MonitorHttpErrType.forbidden,
      (404, _) => MonitorHttpErrType.notFound,
      (400, _) => MonitorHttpErrType.badRequest,
      _ => null,
    };
    if (type == null) return null;
    return MonitorHttpErr(
      type: type,
      message: said is String && said.isNotEmpty
          ? said
          : _objections(body) ?? '$status $code',
    );
  }

  /// Who does not let it be done, from a `guarded` answer: the agent's installed
  /// apps (`apps::guards`).
  static String? _objections(Object? body) {
    if (body case {
      'error': 'guarded',
      'objections': final List<dynamic> objections,
    }) {
      final lines = [
        for (final o in objections)
          if (o case {'title': final String title, 'reason': final String? reason}
              when title.isNotEmpty)
            objectionText(title, reason),
      ];
      return lines.isEmpty ? null : lines.join('\n');
    }
    return null;
  }

  @visibleForTesting
  static MonitorPluginScheduleResponse parseScheduleResponse(
    Response<dynamic> resp, {
    required bool expectSchedules,
  }) => MonitorPluginHttp.parseScheduleResponse(
    resp,
    expectSchedules: expectSchedules,
  );

  /// Opens the agent's terminal endpoint and returns the raw WebSocket.
  ///
  /// The agent runs the shell itself; what travels here is PTY bytes and
  /// control JSON in the clear, so it refuses plaintext links that are not
  /// loopback. See `MonitorShellBackend` for the protocol spoken over it.
  Future<WebSocket> openTerminal({Duration? timeout}) =>
      _openWs(timeout: timeout);

  /// Opens the agent's TCP relay and returns the raw WebSocket.
  ///
  /// The connection itself is asked for over the socket rather than in the URL
  /// — the address is the operator's own network and there is no reason to
  /// write it into every access log between here and the agent. See
  /// `MonitorTunnelChannel` for the protocol spoken over it.
  Future<WebSocket> openStream({Duration? timeout}) =>
      _openWs(timeout: timeout, purpose: 'stream', path: '/api/v1/stream/ws');

  /// Opens the agent's listener endpoint and returns the raw WebSocket: the
  /// control socket of a remote port forward. See `MonitorRemoteListener` for
  /// the protocol spoken over it.
  Future<WebSocket> openListen({Duration? timeout}) =>
      _openWs(timeout: timeout, purpose: 'listen', path: '/api/v1/listen/ws');

  /// What this agent will accept right now, and what it runs on.
  ///
  /// Reports what the agent will *do*, not what its config asks for — the
  /// transport check is already folded into `access`, so a caller can hide an
  /// entry rather than offer one that answers 403.
  Future<MonitorCapabilities> capabilities() {
    return _authed(() async {
      final caps = MonitorCapabilities.fromJson(
        await _object('/api/v1/capabilities'),
      );
      _supportsStreamHalfClose =
          caps.features.contains(MonitorFeature.streamHalfClose);
      _supportsTmuxControl =
          caps.features.contains(MonitorFeature.tmuxControl);
      _keepsAlive = caps.features.contains(MonitorFeature.keepAlive);
      _http?.idleTimeout = _idleTimeout;
      _capabilitiesRead = true;
      return caps;
    });
  }

  /// Takes a single-use ticket, then upgrades.
  ///
  /// Where the terminal upgrade is opened, carrying no ticket.
  ///
  /// Split out, and paired with [terminalWsProtocol], because this is one half
  /// of a contract whose other half is in another language: the agent reads
  /// the ticket in `api/ws/terminal.rs` and the panel sends it from
  /// `frontend/src/lib/terminal.svelte.ts`. The panel's two functions are
  /// shaped this way for the same reason and are tested the same way — this
  /// side had it inline and untested, which is how it went on sending
  /// `?ticket=` for a release after the agent stopped reading it.
  ///
  /// Scheme compared case-insensitively: `Uri.parse` lowercases it, but [addr]
  /// is whatever the user typed, and reading `HTTPS://` as plaintext would
  /// dial `ws://` at a TLS port and hang.
  @visibleForTesting
  static Uri terminalWsUrl(String addr) =>
      _wsUrl(addr, '/api/v1/terminal/ws');

  /// The relay's upgrade URL. Same contract, one endpoint further along.
  @visibleForTesting
  static Uri streamWsUrl(String addr) => _wsUrl(addr, '/api/v1/stream/ws');

  static Uri _wsUrl(String addr, String path) {
    // Rebuilt rather than `.replace`d: an empty `queryParameters` map is a
    // query, so the URL came out with a bare `?` on the end — the same
    // cosmetic half of the bug the empty fragment used to be.
    final base = Uri.parse(addr);
    // Behind a proxy that serves the agent under a path, as `baseUrl` has it.
    final under = base.path.replaceFirst(RegExp(r'/+$'), '');
    return Uri(
      scheme: addr.toLowerCase().startsWith('https') ? 'wss' : 'ws',
      userInfo: base.userInfo,
      host: base.host,
      port: base.hasPort ? base.port : null,
      path: '$under$path',
    );
  }

  /// What the agent reads the ticket out of — `TICKET_PROTOCOL_PREFIX` in
  /// `monitor/src/api/ws/terminal.rs`, and `terminalWsProtocol` in the panel.
  /// All three have to say the same thing.
  @visibleForTesting
  static String terminalWsProtocol(String ticket) => 'sbm-ticket.$ticket';

  /// A browser can't put a bearer token on a WebSocket handshake, so the agent
  /// authorises upgrades with a short-lived, single-use ticket instead.
  ///
  /// [purpose] and [path] are the two halves of which endpoint this is; the
  /// ticket carries the first and the agent checks it against the second, so a
  /// ticket minted for one is refused at the other.
  Future<WebSocket> _openWs({
    Duration? timeout,
    String purpose = 'terminal',
    String path = '/api/v1/terminal/ws',
  }) {
    return _authed(() async {
      final Map<String, dynamic> resp;
      try {
        resp = await _object(
          '/api/v1/ws-ticket',
          method: 'POST',
          data: {'purpose': purpose},
        );
      } on DioException catch (e) {
        // The agent mints a ticket only over a connection it serves, so a 403
        // here is its transport check speaking — what a caller that has not
        // read `/capabilities` yet learns instead, and must be able to tell
        // from a link that failed.
        if (e.response?.statusCode != 403) rethrow;
        final body = e.response?.data;
        final said = body is Map ? body['error'] : null;
        throw MonitorHttpErr(
          type: MonitorHttpErrType.notGranted,
          message: said is String && said.isNotEmpty
              ? 'The Monitor refused: $said'
              : 'The Monitor refused the $purpose endpoint',
        );
      }
      final ticket = resp['ticket'] as String?;
      if (ticket == null || ticket.isEmpty) {
        throw const MonitorHttpErr(
          type: MonitorHttpErrType.invalidResponse,
          message: 'Empty ticket in /api/v1/ws-ticket response',
        );
      }

      final effectiveTimeout = timeout ?? const Duration(seconds: 15);
      final WebSocket socket;
      final client = _httpClient();
      var connected = false;
      try {
        socket = await WebSocket.connect(
            _wsUrl(_checkedAddr(), path).toString(),
            // The ticket rides the subprotocol, not the query string. A URL is
            // what every access log, proxy and error message writes down, and
            // this one authorises a shell — the agent stopped reading
            // `?ticket=` for that reason and answers 401 to anything that
            // still sends it that way.
            protocols: [terminalWsProtocol(ticket)],
            headers: {MonitorProtocol.header: '${MonitorProtocol.current}'},
            // The same endpoint the status poll uses, so it trusts the same
            // certificate.
            customClient: client,
          ).timeoutDisposing(
            effectiveTimeout,
            // Upgraded just past the limit: closed, or it holds a session the
            // agent keeps for it.
            dispose: (stale) => stale.close(),
            onTimeout: () => throw MonitorHttpErr(
              type: MonitorHttpErrType.net,
              message: 'Timed out opening the monitor $purpose',
              cause: TimeoutException(
                'Timed out opening the monitor $purpose',
                effectiveTimeout,
              ),
            ),
          );
        connected = true;
      } on WebSocketException catch (e) {
        throw MonitorHttpErr(
          type: MonitorHttpErrType.net,
          message: '$e',
          cause: e,
        );
      } on MonitorHttpErr {
        rethrow;
      } on NodeDialFailure {
        // A hop's own failure, typed, for the route layer to act on.
        rethrow;
      } catch (e) {
        if (_transportErr(e) case final err?) throw err;
        rethrow;
      } finally {
        client.close(force: !connected);
      }
      return socket;
    });
  }

  void dispose() {
    _disposed = true;
    if (!_abandoned.isCompleted) _abandoned.complete();
    _dio?.close(force: true);
    _dio = null;
    _http = null;
    _token = null;
    _loginFuture = null;
  }

  static void _rethrowRouteDialError(DioException e) {
    final err = e.error;
    if (err is NodeDialFailure ||
        err is RouteConfigurationException ||
        err is ProxyDenialException ||
        err is DialCancelledException) {
      Error.throwWithStackTrace(err!, e.stackTrace);
    }
  }

  /// [cause] as the link failing, when opening or keeping a connection is
  /// what failed: a refused certificate, a socket, a handshake or a timeout.
  MonitorHttpErr? _transportErr(Object? cause) => _certErr(cause) ?? switch (cause) {
    SocketException() ||
    TimeoutException() ||
    HandshakeException() ||
    HttpException() => MonitorHttpErr(
      type: MonitorHttpErrType.net,
      message: '$cause',
      cause: cause,
    ),
    _ => null,
  };

  MonitorHttpErr _toMonitorHttpErr(DioException e) {
    if (e.type == DioExceptionType.cancel) {
      return const MonitorHttpErr(type: MonitorHttpErrType.cancelled);
    }
    if (_transportErr(e.error) case final err?) return err;
    // A hop of the route ([transportOpener]) that stopped carrying a
    // connection this client already signed in over.
    if (e.error case NodeDialFailure(:final error)) {
      return MonitorHttpErr(
        type: MonitorHttpErrType.net,
        message: '$error',
        cause: error,
      );
    }
    if (e.type == DioExceptionType.connectionError ||
        e.type == DioExceptionType.connectionTimeout ||
        e.type == DioExceptionType.sendTimeout ||
        e.type == DioExceptionType.receiveTimeout) {
      // The cause, never Dio's paragraph about it, which is advice to the
      // developer: a timeout has no cause of its own.
      return MonitorHttpErr(
        type: MonitorHttpErrType.net,
        message: switch (e) {
          DioException(error: final cause?) => '$cause',
          DioException(type: DioExceptionType.connectionError) => libL10n.fail,
          _ => libL10n.timedOut,
        },
        cause: e,
      );
    }
    final status = e.response?.statusCode;
    final data = e.response?.data;
    final said = data is Map ? data['message'] ?? data['reason'] ?? data['error'] : null;
    final message = [
      if (status != null) 'HTTP $status',
      if (said is String && said.isNotEmpty) said else ?e.message,
    ].join(': ');
    if (status == 401) {
      return MonitorHttpErr(type: MonitorHttpErrType.auth, message: message);
    }
    if (status == 426) {
      return MonitorHttpErr(type: MonitorHttpErrType.clientTooOld, message: message);
    }
    if (status == 409 && data is Map && data['error'] == 'modified') {
      return MonitorHttpErr(type: MonitorHttpErrType.modified, message: message);
    }
    // Every endpoint maps a refusal the same way.
    return accessErr(status, data) ??
        MonitorHttpErr(
          type: MonitorHttpErrType.unknown,
          message: message,
          cause: e,
        );
  }
}

/// `sbm_parser::protocol` as this app speaks it, read once.
abstract final class MonitorProtocol {
  static final header = monitorProtocolHeader();
  static final current = monitorProtocol();
}
