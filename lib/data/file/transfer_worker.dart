import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:dio/dio.dart' show DioException, DioExceptionType;
import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:server_box/core/route/connection.dart';
import 'package:server_box/core/route/failures.dart';
import 'package:server_box/core/route/route_dial_service.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/ssh/auth.dart';
import 'package:server_box/core/ssh/host_keys.dart';
import 'package:server_box/core/ssh/native_crypto.dart';
import 'package:server_box/core/tailscale/bindings.dart';
import 'package:server_box/core/tailscale/engine.dart';
import 'package:server_box/core/transport/dial_cancel.dart';
import 'package:server_box/core/transport/prompt_queue.dart';
import 'package:server_box/data/file/backend/local.dart';
import 'package:server_box/data/file/backend/monitor.dart';
import 'package:server_box/data/file/backend/sftp.dart';
import 'package:server_box/data/file/backend/sftp_timeout.dart';
import 'package:server_box/data/file/backend/ssh.dart';
import 'package:server_box/data/file/backend/transfer_timeout.dart';
import 'package:server_box/data/file/copy_tree.dart';
import 'package:server_box/data/file/transfer.dart';
import 'package:server_box/data/model/app/error.dart'
    show MonitorHttpErr, SSHErr;
import 'package:server_box/data/model/file/file_backend.dart';
import 'package:server_box/data/model/file/file_ref.dart';
import 'package:server_box/data/model/route/node.dart'
    show CloudflareNode, MonitorNode, NodeKind, SshNode;
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/res/default.dart';
import 'package:server_box/src/rust/frb_generated.dart';

const _sftpChunkSize = 32 * 1024;

const _sftpMaxPendingRequests = defaultMaxPendingRequests;

const _sshDisconnectTimeout = Duration(seconds: 2);

var _promptSequence = 0;

final _keyboardInteractiveResponses = <int, Completer<List<String>?>>{};

final _hostKeyResponses = <int, Completer<bool>>{};

/// Sealed protocol for messages sent from the transfer worker isolate back to
/// the main isolate.
sealed class TransferWorkerMessage {
  const TransferWorkerMessage();
}

/// Sealed protocol for messages sent from the main isolate to the transfer
/// worker isolate.
sealed class TransferHostMessage {
  const TransferHostMessage();
}

final class TransferStartJob extends TransferHostMessage {
  final FileTransfer job;

  const TransferStartJob(this.job);
}

final class TransferKeyboardInteractivePrompt extends TransferWorkerMessage {
  final int id;
  final Spi spi;
  final SSHUserInfoRequest request;
  final DateTime expiresAt;

  /// What fills in the password, as the worker's dial bound it
  /// ([KeyboardInteractiveAuth.withPasswordOverride]): nothing once the server
  /// refused the stored one.
  final ({String? password})? override;

  const TransferKeyboardInteractivePrompt({
    required this.id,
    required this.spi,
    required this.request,
    required this.expiresAt,
    this.override,
  });
}

final class TransferKeyboardInteractiveResponse extends TransferHostMessage {
  final int id;
  final List<String>? responses;

  const TransferKeyboardInteractiveResponse({
    required this.id,
    required this.responses,
  });
}

final class TransferHostKeyPrompt extends TransferWorkerMessage {
  final int id;
  final HostKeyPromptInfo info;

  const TransferHostKeyPrompt({required this.id, required this.info});
}

/// The dial that asked prompt `id` ([TransferHostKeyPrompt],
/// [TransferKeyboardInteractivePrompt]) was cancelled.
final class TransferPromptWithdrawn extends TransferWorkerMessage {
  final int id;

  const TransferPromptWithdrawn(this.id);
}

final class TransferHostKeyResponse extends TransferHostMessage {
  final int id;
  final bool accepted;

  const TransferHostKeyResponse({required this.id, required this.accepted});
}

/// Typed notifications delivered from a transfer execution (worker isolate or
/// inline copy) to [FileTransferStatus.onNotify].
sealed class TransferEvent extends TransferWorkerMessage {
  const TransferEvent();
}

/// Lifecycle stage transition (`preparing`, `connected`, `loading`, `finished`).
final class TransferStageEvent extends TransferEvent {
  const TransferStageEvent(this.stage);

  final FileTransferStage stage;

  @override
  bool operator ==(Object other) =>
      other is TransferStageEvent && stage == other.stage;

  @override
  int get hashCode => stage.hashCode;

  @override
  String toString() => 'TransferStageEvent($stage)';
}

/// Incremental byte/percentage progress update.
final class TransferProgressEvent extends TransferEvent {
  const TransferProgressEvent(this.progress);

  final FileTransferProgress progress;
}

/// Total expected transfer byte size.
final class TransferSizeEvent extends TransferEvent {
  const TransferSizeEvent(this.size);

  final int size;
}

/// Elapsed transfer duration emitted upon completion.
final class TransferSpentTimeEvent extends TransferEvent {
  const TransferSpentTimeEvent(this.spentTime);

  final Duration spentTime;
}

/// Terminal failure reported by a transfer execution.
final class TransferFailedEvent extends TransferEvent {
  const TransferFailedEvent(this.error);

  final Object error;

  @override
  String toString() => '$error';
}

/// Where a transfer is parking its bytes until it can rename them into place.
///
/// Sent so that a cancelled transfer — an isolate killed mid-flight, whose own
/// cleanup never runs — leaves nothing behind on this device.
final class TransferStaging extends TransferEvent {
  const TransferStaging(this.path);

  final String path;
}

/// What the tree being copied holds and its copy will not
/// ([CopyPlan.skipped]).
final class TransferLeftOut extends TransferEvent {
  const TransferLeftOut(this.paths);

  final List<String> paths;
}

/// Where a replaced tree is about to wait while its replacement is renamed
/// in (`commitStagedTree`), asked of the main isolate before it moves, so the
/// way back is recorded first and a cancellation can still refuse; empty once
/// the tree is back or gone. [id] is set on the question, which
/// [TransferAsideAnswer] answers.
final class TransferAside extends TransferWorkerMessage {
  const TransferAside(this.aside, this.target, {this.id});

  final String aside;
  final String target;
  final int? id;
}

final class TransferAsideAnswer extends TransferHostMessage {
  const TransferAsideAnswer({required this.id, required this.proceed});

  final int id;
  final bool proceed;
}

final _asideAnswers = <int, Completer<bool>>{};

/// `commitStagedTree`'s [AsideHook] on the worker isolate.
Future<bool> _askAside(SendPort mainSendPort, String aside, String target) async {
  if (aside.isEmpty) {
    mainSendPort.send(const TransferAside('', ''));
    return true;
  }
  final id = _promptSequence++;
  final answer = Completer<bool>();
  _asideAnswers[id] = answer;
  mainSendPort.send(TransferAside(aside, target, id: id));
  try {
    return await answer.future;
  } finally {
    _asideAnswers.remove(id);
  }
}

final class TransferHostKeyAccepted extends TransferWorkerMessage {
  final String storageKey;

  /// OpenSSH-style, `SHA256:<base64-without-padding>` — the same string
  /// `HostKeyPromptInfo.fingerprint` carries. Was `fingerprintHex` back when
  /// it held colon-separated hex, and the name outlived the format.
  final String fingerprint;

  const TransferHostKeyAccepted({
    required this.storageKey,
    required this.fingerprint,
  });
}

Duration _prepareTimeout(FileTransfer job) =>
    sftpOperationTimeout(job.timeoutSeconds);

Duration _idleTimeout(FileTransfer job) {
  final seconds = job.timeoutSeconds;
  final timeout = Duration(seconds: seconds <= 0 ? 60 : seconds);
  return transferStreamTimeout(timeout)!;
}

Duration _connectTimeout(FileTransfer job) =>
    connectTimeoutOf(job.timeoutSeconds);

Future<SSHClient> _connectSsh(
  SshTransferCreds creds,
  SendPort mainSendPort, {
  required Duration timeout,
}) async {
  try {
    final result = await RouteDialService.dialGraph(
      creds.routeGraph,
      allowed: const {NodeKind.ssh},
      mode: creds.dialMode,
      privateKeysByKeyId: creds.privateKeysByKeyId,
      hostCertAuthorities: creds.hostCertAuthorities,
      options: RouteDialOptions(
        timeout: timeout,
        tailscaleStateRoot: creds.tailscaleStateRoot,
        onKeyboardInteractive: (server, request, cancel) =>
            _requestKeyboardInteractive(mainSendPort, server, request, cancel),
        onHostKeyPrompt: (info) => _requestHostKey(mainSendPort, info),
        onHostKeyAccepted: (storageKey, fingerprint) {
          mainSendPort.send(
            TransferHostKeyAccepted(
              storageKey: storageKey,
              fingerprint: fingerprint,
            ),
          );
        },
      ),
    );
    final conn = result.connection as SshConnection;
    unawaited(conn.client.done.catchError((_) {}).whenComplete(conn.release));
    return conn.client;
  } on RouteDialException catch (e) {
    RouteDialService.rethrowSshDialException(e, spi: creds.spi);
  }
}

Future<List<String>?> _requestKeyboardInteractive(
  SendPort mainSendPort,
  Spi spi,
  SSHUserInfoRequest request,
  DialCancel cancel,
) async {
  final id = _promptSequence++;
  final completer = Completer<List<String>?>();
  final expiresAt = DateTime.now().add(KeyboardInteractiveAuth.promptTimeout);
  _keyboardInteractiveResponses[id] = completer;
  mainSendPort.send(
    TransferKeyboardInteractivePrompt(
      id: id,
      spi: spi,
      request: request,
      expiresAt: expiresAt,
      override: KeyboardInteractiveAuth.passwordOverride,
    ),
  );
  final disposeCancel = cancel.listen(() {
    mainSendPort.send(TransferPromptWithdrawn(id));
    if (!completer.isCompleted) completer.complete(null);
  });
  try {
    return await completer.future.timeout(
      KeyboardInteractiveAuth.promptTimeout,
    );
  } on TimeoutException {
    mainSendPort.send(TransferPromptWithdrawn(id));
    return null;
  } finally {
    disposeCancel();
    _keyboardInteractiveResponses.remove(id);
  }
}

Future<bool> _requestHostKey(
  SendPort mainSendPort,
  HostKeyPromptInfo info,
) async {
  final id = _promptSequence++;
  final completer = Completer<bool>();
  _hostKeyResponses[id] = completer;
  // The cancel stays here (it holds closures); the main isolate is told.
  mainSendPort.send(TransferHostKeyPrompt(id: id, info: info.withCancel(null)));
  final disposeCancel = info.cancel?.listen(() {
    mainSendPort.send(TransferPromptWithdrawn(id));
    if (!completer.isCompleted) completer.complete(false);
  });
  try {
    return await completer.future.timeout(
      KeyboardInteractiveAuth.promptTimeout,
    );
  } on TimeoutException {
    mainSendPort.send(TransferPromptWithdrawn(id));
    return false;
  } finally {
    disposeCancel?.call();
    _hostKeyResponses.remove(id);
  }
}

/// An uncaught error reported by the transfer worker isolate's `onError` port.
final class TransferWorkerException implements Exception {
  const TransferWorkerException(this.message);

  final String message;

  @override
  String toString() => 'TransferWorkerException: $message';
}

/// The worker isolate could not load the app's native library, which
/// native-dependent transfers (SCP and local non-replacing/tree commits) need.
final class TransferNativeLibraryMissing implements Exception {
  const TransferNativeLibraryMissing();

  @override
  String toString() => 'TransferNativeLibraryMissing: sbm_ffi did not load';
}

/// The transfer worker isolate exited before reporting completion or an error.
final class TransferWorkerExitedException implements Exception {
  const TransferWorkerExitedException();

  @override
  String toString() =>
      'TransferWorkerExitedException: worker exited unexpectedly';
}

typedef TransferIsolateEntryPoint = void Function(SendPort mainSendPort);

typedef TransferIsolateSpawn =
    Future<Isolate> Function(
      TransferIsolateEntryPoint entryPoint,
      SendPort message, {
      SendPort? onError,
      SendPort? onExit,
    });

Future<Isolate> _defaultSpawn(
  TransferIsolateEntryPoint entryPoint,
  SendPort message, {
  SendPort? onError,
  SendPort? onExit,
}) => Isolate.spawn(
  entryPoint,
  message,
  onError: onError,
  onExit: onExit,
  debugName: 'FileTransferWorker',
);

class FileTransferWorker {
  final void Function(TransferEvent event) onNotify;
  final FileTransfer job;

  /// Answers a [TransferAside]: whether the tree may be moved aside.
  final bool Function(TransferAside aside) onAside;

  final TransferIsolateEntryPoint _entryPoint;
  final TransferIsolateSpawn _spawn;

  Isolate? _isolate;
  ReceivePort? _receivePort;
  ReceivePort? _errorPort;
  ReceivePort? _exitPort;
  SendPort? _isolateSendPort;
  Completer<SendPort?>? _ready;
  final _tailscaleConnIds = <int>{};
  bool _spawning = false;
  bool _disposed = false;
  bool _terminalNotified = false;

  FileTransferWorker({
    required this.onNotify,
    required this.job,
    required this.onAside,
    @visibleForTesting TransferIsolateEntryPoint? entryPoint,
    @visibleForTesting TransferIsolateSpawn? spawn,
  }) : _entryPoint = entryPoint ?? _transferIsolateMain,
       _spawn = spawn ?? _defaultSpawn;

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    final ready = _ready;
    if (ready != null && !ready.isCompleted) {
      ready.complete(null);
    }
    // The isolate that asked is killed before it could withdraw them.
    for (final cancel in List.of(_promptCancels.values)) {
      cancel.cancel();
    }
    _promptCancels.clear();
    _closeTailscaleConns();
    final isolate = _isolate;
    _isolate = null;
    if (isolate != null) {
      isolate.kill(priority: Isolate.immediate);
      // Keep receive/exit ports open until the killed isolate exits so any
      // in-flight `tailscaleConnOpened` handle reported right before kill is
      // drained and closed on exitPort.
    } else if (!_spawning) {
      _closePorts();
    }
  }

  void _closeTailscaleConns() {
    if (_tailscaleConnIds.isEmpty) return;
    final ids = _tailscaleConnIds.toList();
    _tailscaleConnIds.clear();
    final bindings = TailscaleNativeBindings.tryLoad();
    if (bindings == null) return;
    for (final id in ids) {
      bindings.connClose(id);
    }
  }

  void _closePorts() {
    _receivePort?.close();
    _receivePort = null;
    _errorPort?.close();
    _errorPort = null;
    _exitPort?.close();
    _exitPort = null;
    _isolateSendPort = null;
  }

  /// Spawns the worker isolate, waits for its command port, and submits [job].
  Future<void> init() async {
    if (_disposed) return;

    final receivePort = ReceivePort();
    final errorPort = ReceivePort();
    final exitPort = ReceivePort();
    final ready = Completer<SendPort?>();
    _receivePort = receivePort;
    _errorPort = errorPort;
    _exitPort = exitPort;
    _ready = ready;

    receivePort.listen((Object? data) {
      if (data is TailscaleConnLifecycleEvent) {
        switch (data) {
          case TailscaleConnOpened(:final connId):
            if (_disposed) {
              TailscaleNativeBindings.tryLoad()?.connClose(connId);
            } else {
              _tailscaleConnIds.add(connId);
            }
          case TailscaleConnClosed(:final connId):
            _tailscaleConnIds.remove(connId);
        }
        return;
      }
      if (_disposed) return;
      if (!ready.isCompleted && data is SendPort) {
        _isolateSendPort = data;
        ready.complete(data);
        return;
      }
      final sendPort = _isolateSendPort;
      if (sendPort == null) return;
      unawaited(mainMessageHandler(data, sendPort));
    });

    errorPort.listen((Object? message) {
      if (_disposed) return;
      final TransferWorkerException error;
      StackTrace? stackTrace;
      if (message is List && message.isNotEmpty) {
        error = TransferWorkerException(message[0].toString());
        if (message.length > 1 && message[1] != null) {
          stackTrace = StackTrace.fromString(message[1].toString());
        }
      } else {
        error = TransferWorkerException('$message');
      }
      Loggers.app.warning('Transfer worker isolate error', error, stackTrace);
      _terminalNotified = true;
      if (!ready.isCompleted) ready.complete(null);
      onNotify(TransferFailedEvent(error));
    });

    exitPort.listen((Object? _) {
      final wasDisposed = _disposed;
      _isolate = null;
      if (wasDisposed) {
        // Yield one turn so any `tailscaleConnOpened` sent right before
        // `isolate.kill` is processed and closed before ports close.
        unawaited(
          Future<void>.delayed(Duration.zero, () {
            _closeTailscaleConns();
            _closePorts();
          }),
        );
        return;
      }
      _closeTailscaleConns();
      _closePorts();
      if (!ready.isCompleted) ready.complete(null);
      if (!_terminalNotified) {
        _terminalNotified = true;
        onNotify(const TransferFailedEvent(TransferWorkerExitedException()));
      }
    });

    final Isolate isolate;
    _spawning = true;
    try {
      isolate = await _spawn(
        _entryPoint,
        receivePort.sendPort,
        onError: errorPort.sendPort,
        onExit: exitPort.sendPort,
      );
    } catch (_) {
      _spawning = false;
      if (!ready.isCompleted) ready.complete(null);
      _closeTailscaleConns();
      _closePorts();
      rethrow;
    }
    _spawning = false;

    if (_disposed) {
      isolate.kill(priority: Isolate.immediate);
      // Let `exitPort` drain any late conn handles and close the ports.
      return;
    }
    _isolate = isolate;

    final isolateSendPort = await ready.future;
    if (_disposed || isolateSendPort == null) return;
    isolateSendPort.send(TransferStartJob(job));
  }

  /// Questions from the worker still open, by prompt id.
  final _promptCancels = <int, DialCancel>{};

  /// Handles prompts and notifications sent by the worker isolate.
  Future<void> mainMessageHandler(
    Object? data,
    SendPort isolateSendPort,
  ) async {
    if (data is! TransferWorkerMessage) {
      if (data != null) {
        _terminalNotified = true;
        onNotify(
          TransferFailedEvent(
            TransferWorkerException('unexpected worker message: $data'),
          ),
        );
      }
      return;
    }
    switch (data) {
      case TransferPromptWithdrawn(:final id):
        _promptCancels.remove(id)?.cancel();
        return;
      case final TransferKeyboardInteractivePrompt prompt:
        final cancel = _promptCancels[prompt.id] = DialCancel();
        final List<String>? responses;
        try {
          responses = await PromptQueue.shared.add(() async {
            try {
              final timeout = prompt.expiresAt.difference(DateTime.now());
              if (timeout <= Duration.zero) return null;
              FutureOr<List<String>?> ask() => KeyboardInteractiveAuth.handle(
                prompt.spi,
                prompt.request,
                fallbackPassword:
                    SpiRouteQuery.primarySshCredentialOf(prompt.spi)?.pwd,
                timeout: timeout,
                cancel: cancel,
              );
              return await switch (prompt.override) {
                (:final password) =>
                  KeyboardInteractiveAuth.withPasswordOverride(password, ask),
                null => ask(),
              };
            } catch (e, s) {
              Loggers.app.warning('Transfer interactive auth failed', e, s);
              return null;
            }
          }, cancel: cancel);
        } on DialCancelledException {
          return;
        } finally {
          _promptCancels.remove(prompt.id);
        }
        if (_disposed) return;
        isolateSendPort.send(
          TransferKeyboardInteractiveResponse(
            id: prompt.id,
            responses: responses,
          ),
        );
        return;
      case final TransferHostKeyPrompt prompt:
        final cancel = _promptCancels[prompt.id] = DialCancel();
        final bool accepted;
        try {
          accepted = await PromptQueue.shared.add(() async {
            try {
              return await showHostKeyPrompt(prompt.info.withCancel(cancel));
            } catch (e, s) {
              Loggers.app.warning('Transfer host key prompt failed', e, s);
              return false;
            }
          }, cancel: cancel);
        } on DialCancelledException {
          return;
        } finally {
          _promptCancels.remove(prompt.id);
        }
        if (_disposed) return;
        isolateSendPort.send(
          TransferHostKeyResponse(id: prompt.id, accepted: accepted),
        );
        return;
      case final TransferAside aside:
        final proceed = onAside(aside);
        if (aside.id case final id? when !_disposed) {
          isolateSendPort.send(TransferAsideAnswer(id: id, proceed: proceed));
        }
        return;
      case final TransferHostKeyAccepted accepted:
        await persistHostKeyFingerprint(
          accepted.storageKey,
          accepted.fingerprint,
        );
        return;
      case final TransferEvent event:
        if (_isTerminalTransferEvent(event)) {
          _terminalNotified = true;
        }
        onNotify(event);
        return;
    }
  }
}

bool _isTerminalTransferEvent(TransferEvent event) => switch (event) {
  TransferStageEvent(:final stage) => stage == FileTransferStage.finished,
  TransferProgressEvent() ||
  TransferSizeEvent() ||
  TransferSpentTimeEvent() ||
  TransferStaging() ||
  TransferLeftOut() => false,
  TransferDestinationFailure() || TransferFailedEvent() => true,
};

void _transferIsolateMain(SendPort mainSendPort) {
  NativeTailscaleEngine.connLifecyclePort = mainSendPort;
  final workerReceivePort = ReceivePort();
  mainSendPort.send(workerReceivePort.sendPort);
  workerReceivePort.listen((Object? data) {
    unawaited(
      isolateMessageHandler(data, mainSendPort, onJobDone: workerReceivePort.close),
    );
  });
}

/// Runs transfer jobs received from the main isolate.
Future<void> isolateMessageHandler(
  Object? data,
  SendPort mainSendPort, {
  void Function()? onJobDone,
}) async {
  if (data is! TransferHostMessage) {
    throw TransferWorkerException('unknown event: $data');
  }
  switch (data) {
    case TransferStartJob(:final job):
      try {
        // AES-GCM in pointycastle runs at 1.9 MiB/s (lollipopkit/dartssh2#19),
        // and a transfer is this isolate's whole job.
        await installNativeSshCrypto();
        // Said now rather than after the bytes, and only where it is needed.
        if (transferNeedsNativeLibrary(job) && !RustLib.instance.initialized) {
          mainSendPort.send(
            const TransferFailedEvent(TransferNativeLibraryMissing()),
          );
          return;
        }
        // The two pairs that already existed keep their own code: segmented
        // reads, an idle timer and a bounded write window are what make a large
        // file over a slow link finish, and none of that is expressible as
        // `read` piped into `write`. Everything else takes the general path —
        // including an SCP server, whose protocol has no random access to
        // segment and no window to bound.
        switch ((job.from, job.to)) {
          case (final SshFileRef from, final LocalFileRef to)
              when job.isSingleFile && from.transport == SshFileTransport.sftp:
            await _download(job, from, to, mainSendPort);
          case (final LocalFileRef from, final SshFileRef to)
              when job.isSingleFile && to.transport == SshFileTransport.sftp:
            await _upload(job, from, to, mainSendPort);
          default:
            await _copy(job, mainSendPort);
        }
      } finally {
        onJobDone?.call();
      }
    case final TransferKeyboardInteractiveResponse response:
      final completer = _keyboardInteractiveResponses[response.id];
      if (completer != null && !completer.isCompleted) {
        completer.complete(response.responses);
      }
    case final TransferAsideAnswer answer:
      final completer = _asideAnswers[answer.id];
      if (completer != null && !completer.isCompleted) {
        completer.complete(answer.proceed);
      }
    case final TransferHostKeyResponse response:
      final completer = _hostKeyResponses[response.id];
      if (completer != null && !completer.isCompleted) {
        completer.complete(response.accepted);
      }
  }
}

/// Whether any enabled SSH route in [graph] traverses a [MonitorNode] or
/// [CloudflareNode] hop (both of which depend on `sbm_ffi`).
bool _sshRouteGraphUsesNativeHops(RouteGraph graph) {
  for (final route in graph.routes) {
    if (!route.enabled) continue;
    final dest = graph.nodes[route.nodeId];
    if (dest is! SshNode) continue;
    final visited = <String>{dest.id};
    var hopId = dest.via;
    while (hopId != null && visited.add(hopId)) {
      final hop = graph.nodes[hopId];
      if (hop == null) break;
      if (hop is MonitorNode || hop is CloudflareNode) return true;
      hopId = hop.via;
    }
  }
  return false;
}

/// Whether [job] reaches `sbm_ffi`: an SCP end runs its commands, a Monitor
/// endpoint or any enabled SSH route traversing a Monitor/Cloudflare hop uses
/// native protocol/tunnel bindings, and a commit onto this device without
/// replacing (a tree's always is) is its no-replace rename.
@visibleForTesting
bool transferNeedsNativeLibrary(FileTransfer job) =>
    [job.from, job.to].any(
      (ref) => switch (ref) {
        MonitorFileRef() => true,
        SshFileRef() =>
          ref.transport == SshFileTransport.scp ||
              _sshRouteGraphUsesNativeHops(ref.creds.routeGraph),
        LocalFileRef() => false,
      },
    ) ||
    (job.to is LocalFileRef && (!job.replace || job.isDir));

/// A server to this device.
Future<void> _download(
  FileTransfer job,
  SshFileRef from,
  LocalFileRef to,
  SendPort mainSendPort,
) async {
  SSHClient? client;
  SftpClient? sftp;
  SftpFile? remoteFile;
  File? staging;
  Object? error;
  StackTrace? stackTrace;
  Duration? spentTime;

  try {
    requireValidFileTargetPath(to.path, windows: Platform.isWindows);

    mainSendPort.send(const TransferStageEvent(FileTransferStage.preparing));
    final watch = Stopwatch()..start();
    client = await _connectSsh(
      from.creds,
      mainSendPort,
      timeout: _connectTimeout(job),
    );
    mainSendPort.send(const TransferStageEvent(FileTransferStage.connected));

    await File(LocalFileBackend.nativePath(to.path)).parent.create(
      recursive: true,
    );

    final openedSftp = await withSftpSessionOpenTimeout(
      'open download session',
      client.sftp(),
      _prepareTimeout(job),
    );
    sftp = openedSftp;

    final openedRemoteFile = await withSftpLateCleanupTimeout(
      'open remote file for download',
      openedSftp.open(from.path),
      _prepareTimeout(job),
      cleanup: (file) => file.close(),
    );
    remoteFile = openedRemoteFile;
    final initialAttrs = await withSftpOpTimeout(
      'stat remote file',
      openedRemoteFile.stat(),
      _prepareTimeout(job),
    );
    final size = initialAttrs.size;
    if (size == null) {
      throw FileSystemException('The server reported no size', from.path);
    }

    mainSendPort.send(TransferSizeEvent(size));
    mainSendPort.send(const TransferStageEvent(FileTransferStage.loading));
    Loggers.app.info(
      'Transfer download started: ${from.path} (size=$size, '
      'chunk=$_sftpChunkSize, pending=$_sftpMaxPendingRequests)',
    );

    // Beside the destination, not under its name: a download that dies
    // halfway used to leave a truncated file where a whole one was expected,
    // and nothing about it said so.
    staging = File(stagingNameFor(to.path));
    mainSendPort.send(TransferStaging(staging.path));
    final localFile = await staging.open(mode: FileMode.write);
    var linkLost = false;

    try {
      final progressUpdateIntervalMs = Duration(
        seconds: job.progressUpdateIntervalSeconds,
      ).inMilliseconds;
      var transferred = 0;
      var lastProgressUpdateMs = -progressUpdateIntervalMs;
      final dlWatch = Stopwatch()..start();

      void emitProgress(int bytes) {
        transferred = bytes;
        final elapsedMs = dlWatch.elapsedMilliseconds;
        final shouldUpdate =
            elapsedMs - lastProgressUpdateMs >= progressUpdateIntervalMs ||
            (size > 0 && bytes >= size);
        if (!shouldUpdate) return;
        lastProgressUpdateMs = elapsedMs;
        final percent = size == 0 ? 0 : min(100, bytes / size * 100);
        mainSendPort.send(
          TransferProgressEvent(
            FileTransferProgress(
              percent: (percent * 10).roundToDouble() / 10,
              transferredBytes: bytes,
            ),
          ),
        );
      }

      final watchdog = SftpIdleWatchdog('download', _idleTimeout(job));
      final lost = _connectionLost(client, onLost: () => linkLost = true);
      final Future<int> pending;
      if (size > 0) {
        // One call for the whole file with the already-stated [size] so
        // `downloadToRandomAccess` skips a second un-timed `stat()` RTT.
        pending = openedRemoteFile.downloadToRandomAccess(
          localFile,
          length: size,
          chunkSize: _sftpChunkSize,
          maxPendingRequests: _sftpMaxPendingRequests,
          onProgress: (bytes) {
            watchdog.beat();
            emitProgress(bytes);
          },
        );
      } else {
        // Zero-length files include `/proc` pseudo-files whose reported size is
        // 0. Pass explicit offset/length per chunk so `read()` skips a second
        // un-timed `stat()` RTT (which would also short-circuit at length 0)
        // and streams until EOF.
        pending = () async {
          var total = 0;
          while (true) {
            var got = 0;
            await for (final chunk in openedRemoteFile.read(
              offset: total,
              length: _sftpChunkSize,
              chunkSize: _sftpChunkSize,
              maxPendingRequests: 1,
            )) {
              watchdog.beat();
              if (chunk.isNotEmpty) {
                await localFile.writeFrom(chunk);
                got += chunk.length;
                total += chunk.length;
                emitProgress(total);
              }
            }
            if (got == 0) break;
          }
          return total;
        }();
      }
      final int totalBytes;
      try {
        totalBytes = await watchdog.guard(Future.any([pending, lost]));
      } on TimeoutException {
        pending.ignore();
        remoteFile = null;
        if (!linkLost && !client.isClosed) {
          await _closeRemoteFile(openedRemoteFile, _prepareTimeout(job));
        }
        throw SftpError('Download timed out at offset=$transferred');
      } catch (_) {
        pending.ignore();
        rethrow;
      }

      Loggers.app.info(
        'Transfer download done total=$totalBytes '
        'time=${dlWatch.elapsedMilliseconds}ms',
      );
    } catch (_) {
      if (linkLost || client.isClosed) {
        remoteFile = null;
      } else if (remoteFile != null) {
        final f = remoteFile;
        remoteFile = null;
        await _closeRemoteFile(f, _prepareTimeout(job));
      }
      await _closeLocalFileBestEffort(localFile);
      rethrow;
    }
    await localFile.close();

    await const LocalFileBackend().rename(
      staging.path,
      to.path,
      replace: job.replace,
    );
    staging = null;
    mainSendPort.send(const TransferStaging(''));
    if (job.move) {
      remoteFile = null;
      await _closeRemoteFile(openedRemoteFile, _prepareTimeout(job));
      final currentAttrs = await withSftpOpTimeout(
        're-stat moved source',
        openedSftp.stat(from.path),
        _prepareTimeout(job),
      );
      final unchanged =
          currentAttrs.isFile == initialAttrs.isFile &&
          currentAttrs.size == initialAttrs.size &&
          currentAttrs.modifyTime == initialAttrs.modifyTime &&
          // `SftpFileMode` has no `==`.
          currentAttrs.mode?.value == initialAttrs.mode?.value;
      if (!unchanged) {
        throw MoveConflictException(from.path);
      }
      await withSftpOpTimeout(
        'remove moved source',
        openedSftp.remove(from.path),
        _prepareTimeout(job),
      );
    }

    spentTime = watch.elapsed;
  } catch (e, s) {
    error = e;
    stackTrace = s;
  } finally {
    await _discard(staging);
    await closeSftpResources(
      remoteFile: remoteFile,
      sftp: sftp,
      client: client,
      graceful: error == null,
      timeout: _prepareTimeout(job),
    );
  }

  if (error != null) {
    Loggers.app.warning(
      'Transfer download failed: ${from.path}',
      error,
      stackTrace,
    );
    _sendTransferFailure(mainSendPort, error);
  } else if (spentTime != null) {
    mainSendPort.send(TransferSpentTimeEvent(spentTime));
    mainSendPort.send(const TransferStageEvent(FileTransferStage.finished));
  }
}

/// Renames [staging] over [path], moving what is there out of the way if the
/// server will not replace it itself. See `SftpFileBackend._replace`, which
/// faces the same `SSH_FXP_RENAME` rule and does the same thing.
Future<void> _replaceRemote(
  SftpClient sftp,
  String staging,
  String path,
  Duration timeout,
) async {
  await replaceSftpPath(
    staging: staging,
    destination: path,
    aside: stagingNameFor(path),
    rename: (from, to, {required replace}) => withSftpOpTimeout(
      'rename',
      sftp.rename(from, to, replace: replace),
      timeout,
    ),
    remove: (target) =>
        withSftpOpTimeout('remove', sftp.remove(target), timeout),
  );
}

/// Each step of a transfer's clean-up waits [timeout] at most: the failure is
/// only reported after it, and what failed may be the connection.
Future<void> _discardRemote(
  SftpClient? sftp,
  String? staging,
  Duration timeout,
) async {
  if (sftp == null || staging == null) return;
  try {
    await sftp.remove(staging).timeout(timeout);
  } catch (e, s) {
    Loggers.app.warning('Failed to remove a staged upload', e, s);
  }
}

Future<void> _discard(File? staging) async {
  if (staging == null) return;
  try {
    if (await staging.exists()) await staging.delete();
  } catch (e, s) {
    Loggers.app.warning('Failed to remove a staged download', e, s);
  }
}

/// This device to a server.
Future<void> _upload(
  FileTransfer job,
  LocalFileRef from,
  SshFileRef to,
  SendPort mainSendPort,
) async {
  SSHClient? client;
  SftpClient? sftp;
  SftpFile? remoteFile;
  String? staging;
  var replacementOutcomeUnknown = false;
  Object? error;
  StackTrace? stackTrace;
  Duration? spentTime;

  try {
    requireValidFileTargetPath(to.path, windows: false);

    mainSendPort.send(const TransferStageEvent(FileTransferStage.preparing));
    final watch = Stopwatch()..start();
    client = await _connectSsh(
      to.creds,
      mainSendPort,
      timeout: _connectTimeout(job),
    );
    mainSendPort.send(const TransferStageEvent(FileTransferStage.connected));

    final local = File(from.path);
    final initialStat = await local.stat();
    if (initialStat.type == FileSystemEntityType.notFound) {
      mainSendPort.send(
        TransferFailedEvent(Exception('local file not exists')),
      );
      return;
    }
    final localLen = initialStat.size;
    mainSendPort.send(TransferSizeEvent(localLen));
    final localFile = local.openRead().cast<Uint8List>();
    final openedSftp = await withSftpSessionOpenTimeout(
      'open upload session',
      client.sftp(),
      _prepareTimeout(job),
    );
    sftp = openedSftp;
    // Beside the destination rather than onto it. Truncating first meant a
    // failed upload replaced a good remote file with a partial one.
    staging = stagingNameFor(to.path);
    final openedRemoteFile = await withSftpLateCleanupTimeout(
      'open remote file for upload',
      openedSftp.open(
        staging,
        mode:
            SftpFileOpenMode.truncate |
            SftpFileOpenMode.create |
            SftpFileOpenMode.write,
      ),
      _prepareTimeout(job),
      cleanup: (file) async {
        await file.close();
        try {
          await openedSftp.remove(staging!);
        } catch (_) {}
      },
    );
    remoteFile = openedRemoteFile;
    mainSendPort.send(const TransferStageEvent(FileTransferStage.loading));
    Loggers.app.info(
      'Transfer upload started: ${to.path} '
      '(chunk=$_sftpChunkSize, pending=$_sftpMaxPendingRequests)',
    );
    var lastProgress = -1;
    // The download beside this one has been bounded by the gap between its
    // chunks all along; the upload was not, so a server that accepted the
    // channel and then stopped acknowledging left `done` pending forever and
    // no configured timeout ever reached it — the isolate stayed alive, and
    // the staged file with it.
    //
    // Through [SftpIdleWatchdog] rather than a third hand-rolled timer, since
    // `SftpFileBackend.write` needs the same bound and the download's own copy
    // is what this was written from.
    final watchdog = SftpIdleWatchdog('upload', _idleTimeout(job));
    final writer = openedRemoteFile.write(
      localFile,
      onProgress: (total) {
        watchdog.beat();
        if (localLen == 0) return;
        final progress = (total / localLen * 100).round();
        if (progress != lastProgress) {
          lastProgress = progress;
          mainSendPort.send(
            TransferProgressEvent(
              FileTransferProgress(
                percent: progress.toDouble(),
                transferredBytes: total,
              ),
            ),
          );
        }
      },
      chunkSize: _sftpChunkSize,
      maxPendingRequests: _sftpMaxPendingRequests,
    );
    var linkLost = false;
    final lost = _connectionLost(client, onLost: () => linkLost = true);
    try {
      await watchdog.guard(Future.any([writer.done, lost]));
    } on TimeoutException {
      writer.done.ignore();
      await writer.abort().catchError((_) {});
      remoteFile = null;
      if (!linkLost && !client.isClosed) {
        await _closeRemoteFile(openedRemoteFile, _prepareTimeout(job));
      }
      // Named like the download's, rather than passed through as a bare
      // `TimeoutException`: both are the same failure and the list shows the
      // message.
      throw SftpError('Upload timed out without progress');
    } catch (_) {
      writer.done.ignore();
      await writer.abort().catchError((_) {});
      if (linkLost || client.isClosed) {
        remoteFile = null;
        staging = null;
      } else {
        remoteFile = null;
        await _closeRemoteFile(openedRemoteFile, _prepareTimeout(job));
      }
      rethrow;
    }
    // Closed before the rename: a server need not see a handle to a path that
    // is about to stop existing.
    remoteFile = null;
    await withSftpOpTimeout(
      'close uploaded file',
      openedRemoteFile.close(),
      _prepareTimeout(job),
    );
    // Through a backend over the channel this already has, rather than another
    // copy of the stat-and-chmod: this is the path the editor's save-back
    // takes, so it is exactly where a 0755 script must not come back 0644, and
    // two hand-written versions of that are two chances to differ.
    await carryModeToStaging(
      SftpFileBackend(openedSftp, timeout: _prepareTimeout(job)),
      staging,
      to.path,
    );
    try {
      if (job.replace) {
        await _replaceRemote(
          openedSftp,
          staging,
          to.path,
          _prepareTimeout(job),
        );
      } else {
        await SftpFileBackend(
          openedSftp,
          timeout: _prepareTimeout(job),
        ).rename(staging, to.path, replace: false);
      }
    } on TimeoutException {
      replacementOutcomeUnknown = true;
      rethrow;
    }
    staging = null;
    if (job.move) {
      final currentStat = await File(from.path).stat();
      final unchanged =
          currentStat.type == initialStat.type &&
          currentStat.size == initialStat.size &&
          currentStat.modified == initialStat.modified &&
          currentStat.changed == initialStat.changed &&
          currentStat.mode == initialStat.mode;
      if (!unchanged) {
        throw MoveConflictException(from.path);
      }
      await File(from.path).delete();
    }

    spentTime = watch.elapsed;
  } catch (e, s) {
    error = e;
    stackTrace = s;
  } finally {
    // Close the remote file handle before unlinking staging so servers that
    // forbid removing an open file (e.g. Windows OpenSSH) can clean it up.
    if (remoteFile != null) {
      final f = remoteFile;
      remoteFile = null;
      if (!(client?.isClosed ?? false)) {
        await _closeRemoteFile(f, _prepareTimeout(job));
      }
    }
    if (!replacementOutcomeUnknown && !(client?.isClosed ?? false)) {
      await _discardRemote(sftp, staging, _prepareTimeout(job));
    }
    await closeSftpResources(
      sftp: sftp,
      client: client,
      graceful: error == null,
      timeout: _prepareTimeout(job),
    );
  }

  if (error != null) {
    Loggers.app.warning(
      'Transfer upload failed: ${to.path}',
      error,
      stackTrace,
    );
    _sendTransferFailure(mainSendPort, error);
  } else if (spentTime != null) {
    mainSendPort.send(TransferSpentTimeEvent(spentTime));
    mainSendPort.send(const TransferStageEvent(FileTransferStage.finished));
  }
}

/// Wraps a connection failure from opening the transfer's destination end in
/// [_copy], so the main isolate reports the original error directly instead of
/// pointlessly switching a healthy source endpoint to Monitor and retrying.
final class TransferDestinationFailure extends TransferEvent {
  const TransferDestinationFailure(this.error);

  final Object error;

  @override
  String toString() => '$error';
}

/// Any other pair: server to server, and this device to itself.
///
/// [FileBackend.read] into [FileBackend.write], which is the whole of a
/// transfer once neither end is privileged. Slower than the two above over a
/// fast link — no segmenting, no pipelining — and the pairs it serves are the
/// ones that could not be expressed at all before.
Future<void> _copy(FileTransfer job, SendPort mainSendPort) async {
  final closing = <Future<void> Function()>[];
  Object? error;
  StackTrace? stackTrace;
  Duration? spentTime;

  try {
    mainSendPort.send(const TransferStageEvent(FileTransferStage.preparing));
    final watch = Stopwatch()..start();

    final source = await _openBackend(
      job,
      job.from,
      mainSendPort,
      closing,
      graceful: () => error == null,
    );
    final FileBackend dest;
    try {
      dest = await _openBackend(
        job,
        job.to,
        mainSendPort,
        closing,
        graceful: () => error == null,
      );
    } catch (e) {
      throw TransferDestinationFailure(e);
    }
    mainSendPort.send(const TransferStageEvent(FileTransferStage.connected));

    Future<void> executeWorkerCopy(
      FileBackend copySource,
      FileBackend copyDest,
    ) async {
      final moveSnapshot = job.move
          ? await snapshotSourceTree(copySource, job.from.path)
          : null;
      final plan = await planCopy(
        copySource,
        job.from.path,
        job.to.path,
        isDir: job.isDir,
        windowsDest: copyDest.traits.windowsPaths,
      );
      if (job.move) plan.requireWhole();
      mainSendPort.send(TransferLeftOut(plan.skipped));
      mainSendPort.send(TransferSizeEvent(plan.totalBytes));
      mainSendPort.send(const TransferStageEvent(FileTransferStage.loading));

      final intervalMs = Duration(
        seconds: job.progressUpdateIntervalSeconds,
      ).inMilliseconds;
      var lastUpdateMs = -intervalMs;
      final progressWatch = Stopwatch()..start();
      final total = plan.totalBytes;

      await runCopy(
        plan,
        copySource,
        copyDest,
        replace: job.replace,
        // Reported per file, so a transfer killed mid-write leaves a name this
        // side can sweep. `write` cleans up after its own failures; being killed
        // is not one of them.
        onStaging: (path) => mainSendPort.send(TransferStaging(path)),
        onAside: (aside, target) => _askAside(mainSendPort, aside, target),
        approved: job.approved,
        onProgress: (transferred) {
          final elapsedMs = progressWatch.elapsedMilliseconds;
          final done = total > 0 && transferred >= total;
          if (elapsedMs - lastUpdateMs < intervalMs && !done) return;
          lastUpdateMs = elapsedMs;
          mainSendPort.send(
            TransferProgressEvent(
              FileTransferProgress(
                // Without a total there is no percentage, only bytes. Reported as
                // zero rather than as a guess that would run past 100.
                percent: total == 0
                    ? 0
                    : ((transferred / total * 100 * 10).roundToDouble() / 10)
                          .clamp(0, 100)
                          .toDouble(),
                transferredBytes: transferred,
              ),
            ),
          );
        },
      );
      if (moveSnapshot != null) {
        await removeMovedSource(
          copySource,
          job.from.path,
          snapshot: moveSnapshot,
        );
      }
    }

    await source.runPinned(
      (pinnedSource) => executeWorkerCopy(pinnedSource, dest),
    );

    spentTime = watch.elapsed;
  } catch (e, s) {
    error = e;
    stackTrace = s;
  } finally {
    for (final close in closing.reversed) {
      try {
        await close();
      } catch (e, s) {
        Loggers.app.warning('Failed to close a transfer end', e, s);
      }
    }
  }

  if (error != null) {
    Loggers.app.warning(
      'Transfer failed: ${job.from} -> ${job.to}',
      error,
      stackTrace,
    );
    _sendTransferFailure(mainSendPort, error);
  } else if (spentTime != null) {
    mainSendPort.send(TransferSpentTimeEvent(spentTime));
    mainSendPort.send(const TransferStageEvent(FileTransferStage.finished));
  }
}

/// Strips unsendable payloads (notably [DioException], which captures
/// `RequestOptions` closures and `CancelToken`s) before sending an error across
/// a worker [SendPort], preserving typed [MonitorHttpErr]/[SSHErr] and
/// [TimeoutException] causes so failover and error classifiers remain accurate.
Object _sanitizeErrorForIsolate(Object error, {int depth = 0}) {
  if (depth > 8) return Exception('$error');
  return switch (error) {
    MonitorHttpErr(
      :final type,
      :final message,
      :final cert,
      :final previousFingerprint,
      :final nodeId,
      :final cause,
    ) =>
      MonitorHttpErr(
        type: type,
        message: message,
        cert: cert,
        previousFingerprint: previousFingerprint,
        nodeId: nodeId,
        cause: cause == null
            ? null
            : _sanitizeCauseForIsolate(cause, depth: depth + 1),
      ),
    SSHErr(:final type, :final message, :final cause) => SSHErr(
      type: type,
      message: message,
      cause: cause == null
          ? null
          : _sanitizeCauseForIsolate(cause, depth: depth + 1),
    ),
    DioException() =>
      _sanitizeCauseForIsolate(error, depth: depth + 1) ?? Exception('$error'),
    _ => error,
  };
}

Object? _sanitizeCauseForIsolate(Object cause, {required int depth}) {
  if (cause is DioException) {
    if (cause.type == DioExceptionType.connectionTimeout ||
        cause.type == DioExceptionType.sendTimeout ||
        cause.type == DioExceptionType.receiveTimeout) {
      return TimeoutException(cause.message ?? 'Timed out');
    }
    final inner = cause.error;
    if (inner != null) {
      return _sanitizeErrorForIsolate(inner, depth: depth + 1);
    }
    return null;
  }
  return _sanitizeErrorForIsolate(cause, depth: depth + 1);
}

void _sendTransferFailure(SendPort port, Object error) {
  final TransferEvent event = error is TransferDestinationFailure
      ? TransferDestinationFailure(_sanitizeErrorForIsolate(error.error))
      : TransferFailedEvent(_sanitizeErrorForIsolate(error));
  try {
    port.send(event);
  } on ArgumentError {
    final fallback = error is TransferDestinationFailure
        ? TransferDestinationFailure(Exception('${error.error}'))
        : TransferFailedEvent(Exception('$error'));
    port.send(fallback);
  }
}

Future<FileBackend> _openBackend(
  FileTransfer job,
  FileRef ref,
  SendPort mainSendPort,
  List<Future<void> Function()> closing, {
  required bool Function() graceful,
}) async {
  switch (ref) {
    case LocalFileRef():
      return const LocalFileBackend();
    case MonitorFileRef(:final dialMode):
      final MonitorFileBackend backend;
      {
        final graph = ref.effectiveRouteGraph;
        final effectiveGraph = ref.pinnedNodeId == null
            ? graph
            : graph.copyWith(
                routes: [
                  for (final r in graph.routes)
                    if (r.nodeId == ref.pinnedNodeId) r,
                ],
              );
        try {
          final result = await RouteDialService.dialGraph(
            effectiveGraph,
            allowed: const {NodeKind.monitor},
            mode: dialMode,
            privateKeysByKeyId: ref.privateKeysByKeyId,
            hostCertAuthorities: ref.hostCertAuthorities,
            options: RouteDialOptions(
              timeout: _connectTimeout(job),
              tailscaleStateRoot: ref.tailscaleStateRoot,
              onKeyboardInteractive: (server, request, cancel) =>
                  _requestKeyboardInteractive(
                    mainSendPort,
                    server,
                    request,
                    cancel,
                  ),
              onHostKeyPrompt: (info) => _requestHostKey(mainSendPort, info),
              onHostKeyAccepted: (storageKey, fingerprint) {
                mainSendPort.send(
                  TransferHostKeyAccepted(
                    storageKey: storageKey,
                    fingerprint: fingerprint,
                  ),
                );
              },
            ),
          );
          backend = MonitorFileBackend.fromConnection(
            result.connection as MonitorConnection,
          );
        } on RouteDialException catch (e) {
          Error.throwWithStackTrace(e.primaryError, e.primaryStackTrace);
        }
      }
      closing.add(backend.close);
      return backend;
    case SshFileRef(:final creds, :final transport):
      SSHClient? client;
      try {
        client = await _connectSsh(
          creds,
          mainSendPort,
          timeout: _connectTimeout(job),
        );
        // No escalation: there is nobody on this isolate to ask for a password,
        // and a refusal is a refusal.
        final backend = await openSshFileBackend(
          client,
          transport: transport,
          timeout: _prepareTimeout(job),
        );
        final openedClient = client;
        closing.add(
          () => closeTransferClient(
            openedClient,
            graceful:
                graceful() && !(backend is SftpFileBackend && backend.isFenced),
            timeout: _prepareTimeout(job),
          ),
        );
        closing.add(backend.close);
        return backend;
      } catch (_) {
        try {
          client?.close();
        } catch (_) {}
        rethrow;
      }
  }
}

/// Fails once the connection of [client] has ended: a read or a write that was
/// not answered is tried again, and what is asked of an ended session never is.
Future<Never> _connectionLost(
  SSHClient client, {
  void Function()? onLost,
}) async {
  try {
    await client.done;
  } catch (_) {
    // How it ended is not what the user is told.
  }
  onLost?.call();
  throw SftpError('Connection lost');
}

/// Closes [file] after a failed download, retrying briefly if a pending async
/// write was still draining so Windows does not reject deleting the staging
/// file immediately afterward.
Future<void> _closeLocalFileBestEffort(RandomAccessFile file) async {
  const delaysMs = [20, 40, 80];
  for (var attempt = 0; attempt <= delaysMs.length; attempt++) {
    try {
      await file.close();
      return;
    } on FileSystemException {
      if (attempt == delaysMs.length) return;
      await Future<void>.delayed(Duration(milliseconds: delaysMs[attempt]));
    } catch (_) {
      return;
    }
  }
}

/// As [_discardRemote] for the handle of a file.
Future<void> _closeRemoteFile(SftpFile file, Duration timeout) async {
  if (file.isClosed) return;
  try {
    await file.close().timeout(timeout);
  } catch (e, s) {
    Loggers.app.warning('Failed to close SFTP remote file', e, s);
  }
}

@visibleForTesting
Future<void> closeTransferClient(
  SSHClient client, {
  required bool graceful,
  required Duration timeout,
}) async {
  if (!graceful || client.isClosed || timeout <= Duration.zero) {
    try {
      client.close();
    } catch (e, s) {
      Loggers.app.warning('Failed to close SSH client', e, s);
    }
    return;
  }
  final limit =
      timeout < _sshDisconnectTimeout ? timeout : _sshDisconnectTimeout;
  try {
    await client.disconnect().timeout(limit, onTimeout: client.close);
  } catch (e, s) {
    Loggers.app.warning('Failed to disconnect SSH client', e, s);
    try {
      client.close();
    } catch (_) {}
  }
}

@visibleForTesting
Future<void> closeSftpResources({
  SftpFile? remoteFile,
  required SftpClient? sftp,
  required SSHClient? client,
  required bool graceful,
  required Duration timeout,
}) async {
  if (remoteFile != null && !(client?.isClosed ?? false)) {
    await _closeRemoteFile(remoteFile, timeout);
  }

  var canDisconnect = graceful;
  if (sftp != null) {
    final closing = sftp.close();
    if (canDisconnect &&
        client != null &&
        !client.isClosed &&
        timeout > Duration.zero) {
      final limit =
          timeout < _sshDisconnectTimeout ? timeout : _sshDisconnectTimeout;
      try {
        await closing.timeout(limit);
      } catch (e, s) {
        canDisconnect = false;
        closing.ignore();
        Loggers.app.warning('Failed to close SFTP session', e, s);
      }
    } else {
      // Not awaited: it completes only once the server closes the channel, and
      // the client is closed right after anyway.
      unawaited(
        closing.catchError((Object e, StackTrace s) {
          Loggers.app.warning('Failed to close SFTP session', e, s);
        }),
      );
    }
  }

  if (client != null) {
    await closeTransferClient(
      client,
      graceful: canDisconnect,
      timeout: timeout,
    );
  }
}
