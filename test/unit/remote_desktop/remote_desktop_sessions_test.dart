import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/ssh/local_tunnel.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/server/remote_desktop.dart';
import 'package:server_box/data/provider/remote_desktop.dart';
import 'package:server_box/src/rust/api/remote_desktop.dart' as ffi;

import '../../helpers/test_db.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  RemoteDesktopProfile profile(String id) => RemoteDesktopProfile.defaults(
    id: id,
    serverId: 'server',
    name: id,
    protocol: RemoteDesktopProtocol.vnc,
  );

  test('session state selects and removes sessions deterministically', () {
    var state = const RemoteDesktopSessionsState();
    state = state.put(RemoteDesktopSessionView(profile: profile('one')));
    state = state.put(RemoteDesktopSessionView(profile: profile('two')));
    state = state.select('one');
    expect(state.activeId, 'one');

    state = state.remove('one');
    expect(state.activeId, 'two');
    expect(state.sessions.keys, ['two']);
  });

  test('a console accepts input like a tab session', () {
    // A virtual machine's graphical console lives in `consoles`; resolving
    // input through `sessions` alone dropped every key and pointer event.
    var state = const RemoteDesktopSessionsState();
    state = state.put(RemoteDesktopSessionView(profile: profile('tab')));
    state = state.putConsole(RemoteDesktopSessionView(profile: profile('vm')));
    expect(state.acceptsInput('tab'), isTrue);
    expect(state.acceptsInput('vm'), isTrue);
    expect(state.acceptsInput('missing'), isFalse);

    state = state.put(state.byId('vm')!.copyWith(viewOnly: true));
    expect(state.consoles['vm']!.viewOnly, isTrue);
    expect(state.acceptsInput('vm'), isFalse);
  });

  test('session diagnostics never include frame or saved credentials', () {
    final secret = profile('one').copyWith(password: 'secret');
    final view = RemoteDesktopSessionView(
      profile: secret,
      connectionState: ffi.RemoteDesktopConnectionState.connected,
      frameBgra: Uint8List.fromList([1, 2, 3, 4]),
      error: 'failed',
    );
    final text = view.toString();
    expect(text, isNot(contains('secret')));
    expect(text, isNot(contains('[1, 2, 3, 4]')));
    expect(text, contains('hasFrame: true'));
  });

  test('cursor bitmap can be cleared when the server restores default', () {
    final cursor = RemoteDesktopCursor(
      useDefault: false,
      rgba: Uint8List.fromList([0, 0, 0, 0]),
      width: 1,
      height: 1,
    );
    final cleared = cursor.copyWith(useDefault: true, clearBitmap: true);
    expect(cleared.useDefault, isTrue);
    expect(cleared.rgba, isNull);
  });

  // #1835: a failure the server named is the same on every attempt, and a
  // session taken over by another connection would take it back.
  test('a named failure is not retried, an unnamed disconnect is', () {
    const retries = RemoteDesktopSessions.retriesAfter;
    expect(
      retries(
        ffi.RemoteDesktopEndReason.serverDisconnected,
        null,
        lastErrorRetryable: false,
      ),
      isTrue,
    );
    expect(
      retries(
        ffi.RemoteDesktopEndReason.serverDisconnected,
        ffi.RemoteDesktopFailure.replacedByOtherConnection,
        lastErrorRetryable: false,
      ),
      isFalse,
    );
    expect(
      retries(
        ffi.RemoteDesktopEndReason.configurationError,
        ffi.RemoteDesktopFailure.standardRdpSecurityOnly,
        lastErrorRetryable: true,
      ),
      isFalse,
    );
  });

  test('a failure is set and cleared with the end reason', () {
    final ended = RemoteDesktopSessionView(profile: profile('one')).copyWith(
      endReason: ffi.RemoteDesktopEndReason.serverDisconnected,
      failure: ffi.RemoteDesktopFailure.idleTimeout,
    );
    expect(ended.failure, ffi.RemoteDesktopFailure.idleTimeout);
    expect(ended.copyWith(viewOnly: true).failure, ended.failure);
    final unnamed = ended.copyWith(
      endReason: ffi.RemoteDesktopEndReason.transportError,
    );
    expect(unnamed.failure, isNull);
    expect(ended.copyWith(clearEndReason: true).failure, isNull);
  });

  test('classifyConnectError stops auto-retry on typed InvalidConfig errors', () {
    final invalid = RemoteDesktopSessions.classifyConnectError(
      const ffi.RemoteDesktopBridgeError.invalidConfig(
        message: 'RDP username is empty',
      ),
    );
    expect(invalid.reason, ffi.RemoteDesktopEndReason.configurationError);
    expect(invalid.message, 'RDP username is empty');
    expect(invalid.retryable, isFalse);

    final spawnFailed = RemoteDesktopSessions.classifyConnectError(
      const ffi.RemoteDesktopBridgeError.workerSpawnFailed(
        message: 'thread spawn failed',
      ),
    );
    expect(spawnFailed.reason, ffi.RemoteDesktopEndReason.transportError);
    expect(spawnFailed.message, 'thread spawn failed');
    expect(spawnFailed.retryable, isTrue);

    final closed = RemoteDesktopSessions.classifyConnectError(
      const ffi.RemoteDesktopBridgeError.sessionClosed(),
    );
    expect(closed.reason, ffi.RemoteDesktopEndReason.transportError);
    expect(closed.retryable, isTrue);

    final queueFull = RemoteDesktopSessions.classifyConnectError(
      const ffi.RemoteDesktopBridgeError.queueFull(),
    );
    expect(queueFull.reason, ffi.RemoteDesktopEndReason.transportError);
    expect(queueFull.retryable, isTrue);

    final internal = RemoteDesktopSessions.classifyConnectError(
      const ffi.RemoteDesktopBridgeError.internal(
        message: 'remote desktop command queue lock poisoned',
      ),
    );
    expect(internal.reason, ffi.RemoteDesktopEndReason.transportError);
    expect(internal.message, 'remote desktop command queue lock poisoned');
    expect(internal.retryable, isTrue);

    final nonRetryableSsh = RemoteDesktopSessions.classifyConnectError(
      const SSHErr(type: SSHErrType.connect, message: 'config error'),
    );
    expect(nonRetryableSsh.retryable, isFalse);
  });

  test('a frame or a cursor move leaves the outline equal; a state change does not', () {
    var state = const RemoteDesktopSessionsState();
    state = state.put(RemoteDesktopSessionView(profile: profile('one')));
    final before = state.outline;

    final framed = state.put(
      state.byId('one')!.copyWith(
        frameBgra: Uint8List(4),
        frameSequence: BigInt.one,
        cursor: const RemoteDesktopCursor(x: 3, y: 4),
      ),
    );
    expect(framed.outline, before);

    final connected = framed.put(
      framed.byId('one')!.copyWith(
        connectionState: ffi.RemoteDesktopConnectionState.connected,
      ),
    );
    expect(connected.outline, isNot(before));
    expect(connected.select('one').outline, isNot(connected.outline));
  });

  group('lifecycle & reconnect guards', () {
    setUp(() async {
      await openTestDb();
    });

    tearDown(() async {
      await closeTestDb();
    });

    RemoteDesktopProfile directProfile(String id) => RemoteDesktopProfile(
      id: id,
      name: id,
      protocol: RemoteDesktopProtocol.vnc,
      host: '127.0.0.1',
      port: 5900,
      password: 'pw',
    );

    test('resets lastErrorRetryable on connected and on fresh _connect', () async {
      final handles = <_FakeRemoteDesktopHandle>[];
      final container = ProviderContainer(
        overrides: [
          remoteDesktopSessionsProvider.overrideWith(
            () => _FakeSessions((_) {
              final h = _FakeRemoteDesktopHandle();
              handles.add(h);
              return h;
            }),
          ),
        ],
      );
      addTearDown(container.dispose);

      final sessions = container.read(remoteDesktopSessionsProvider.notifier);
      final p = directProfile('sticky-1');
      sessions.open(p, sessionPassword: 'pw');
      await pumpEventQueue();
      expect(handles, hasLength(1));

      // Retryable error followed by connected must clear lastErrorRetryable so
      // a subsequent non-retryable end does not trigger reconnect.
      handles[0].emit(
        const ffi.RemoteDesktopEvent.error(
          message: 'transient glitch',
          retryable: true,
        ),
      );
      handles[0].emit(
        const ffi.RemoteDesktopEvent.connectionState(
          state: ffi.RemoteDesktopConnectionState.connected,
          attempt: 0,
        ),
      );
      handles[0].emit(
        const ffi.RemoteDesktopEvent.ended(
          reason: ffi.RemoteDesktopEndReason.configurationError,
          message: 'fatal config',
        ),
      );
      await pumpEventQueue();

      final afterConnectedReset = container
          .read(remoteDesktopSessionsProvider)
          .byId(p.id)!;
      expect(
        afterConnectedReset.connectionState,
        ffi.RemoteDesktopConnectionState.disconnected,
      );
      expect(afterConnectedReset.reconnectAttempt, 0);
      expect(handles, hasLength(1));

      // Retryable error before reconnect must not leak into the next _connect.
      await sessions.reconnect(p.id);
      await pumpEventQueue();
      expect(handles, hasLength(2));
      handles[1].emit(
        const ffi.RemoteDesktopEvent.error(
          message: 'transient before manual reconnect',
          retryable: true,
        ),
      );
      await pumpEventQueue();

      await sessions.reconnect(p.id);
      await pumpEventQueue();
      expect(handles, hasLength(3));
      handles[2].emit(
        const ffi.RemoteDesktopEvent.ended(
          reason: ffi.RemoteDesktopEndReason.configurationError,
          message: 'bad config on fresh connect',
        ),
      );
      await pumpEventQueue();

      final afterConnectReset = container
          .read(remoteDesktopSessionsProvider)
          .byId(p.id)!;
      expect(
        afterConnectReset.connectionState,
        ffi.RemoteDesktopConnectionState.disconnected,
      );
      expect(afterConnectReset.reconnectAttempt, 0);
      expect(handles, hasLength(3));
    });

    test(
      'stale _connectionEnded after slow _disposeConnection does not clobber newer generation',
      () async {
        final handles = <_FakeRemoteDesktopHandle>[];
        final firstCloseEntered = Completer<void>();
        final releaseFirstClose = Completer<void>();
        var tunnelCount = 0;

        final container = ProviderContainer(
          overrides: [
            remoteDesktopSessionsProvider.overrideWith(
              () => _FakeSessions((_) {
                final h = _FakeRemoteDesktopHandle();
                handles.add(h);
                return h;
              }),
            ),
          ],
        );
        addTearDown(container.dispose);

        final sessions = container.read(remoteDesktopSessionsProvider.notifier);
        final p = directProfile('stale-end');
        sessions.openConsole(
          p,
          target: () async {
            final idx = tunnelCount++;
            final tunnel = idx == 0
                ? _SlowCloseTunnel(
                    onClose: () async {
                      if (!firstCloseEntered.isCompleted) {
                        firstCloseEntered.complete();
                      }
                      await releaseFirstClose.future;
                    },
                  )
                : _SlowCloseTunnel();
            return (tunnel: tunnel, password: 'pw');
          },
          keepAliveName: 'vm',
        );
        await pumpEventQueue();
        expect(handles, hasLength(1));

        // End generation 1; _connectionEnded suspends on _disposeConnection.
        handles[0].emit(
          const ffi.RemoteDesktopEvent.ended(
            reason: ffi.RemoteDesktopEndReason.transportError,
            message: 'stale drop',
          ),
        );
        await firstCloseEntered.future;

        // Start generation 2 while generation 1's tunnel close is pending.
        await sessions.reconnect(p.id);
        await pumpEventQueue();
        expect(handles, hasLength(2));
        handles[1].emit(
          const ffi.RemoteDesktopEvent.connectionState(
            state: ffi.RemoteDesktopConnectionState.connected,
            attempt: 0,
          ),
        );
        await pumpEventQueue();
        expect(
          container.read(remoteDesktopSessionsProvider).byId(p.id)?.connected,
          isTrue,
        );

        // Now complete generation 1's slow tunnel close.
        releaseFirstClose.complete();
        await pumpEventQueue();

        final current = container
            .read(remoteDesktopSessionsProvider)
            .byId(p.id)!;
        expect(
          current.connectionState,
          ffi.RemoteDesktopConnectionState.connected,
        );
        expect(current.endReason, isNull);
        expect(current.error, isNull);
        expect(current.reconnectAttempt, 0);
        expect(handles, hasLength(2));
      },
    );
  });
}

final class _FakeSessions extends RemoteDesktopSessions {
  _FakeSessions(this._onStart);

  final ffi.RemoteDesktopSessionHandle Function(RemoteDesktopProfile profile)
  _onStart;

  @override
  ffi.RemoteDesktopSessionHandle startSessionHandle(
    RemoteDesktopProfile profile, {
    required String connectHost,
    required int connectPort,
    required Uint8List? accessToken,
    required String? password,
    required int width,
    required int height,
    required int scaleFactor,
  }) => _onStart(profile);
}

final class _FakeRemoteDesktopHandle implements ffi.RemoteDesktopSessionHandle {
  final _pending = Queue<ffi.RemoteDesktopEvent?>();
  Completer<ffi.RemoteDesktopEvent?>? _waiter;
  bool _closed = false;

  void emit(ffi.RemoteDesktopEvent? event) {
    if (_waiter case final waiter? when !waiter.isCompleted) {
      _waiter = null;
      waiter.complete(event);
      return;
    }
    _pending.addLast(event);
  }

  @override
  Future<ffi.RemoteDesktopEvent?> nextEvent() {
    if (_pending.isNotEmpty) return Future.value(_pending.removeFirst());
    if (_closed) return Future.value(null);
    return (_waiter = Completer<ffi.RemoteDesktopEvent?>()).future;
  }

  @override
  void close() {
    _closed = true;
    if (_waiter case final waiter? when !waiter.isCompleted) {
      _waiter = null;
      waiter.complete(null);
    }
  }

  @override
  bool get isDisposed => _closed;

  @override
  void dispose() => close();

  @override
  void setVisible({required bool visible}) {}

  @override
  void releaseAllKeys() {}

  @override
  void resize({
    required int width,
    required int height,
    required int scaleFactor,
    int? physicalWidthMm,
    int? physicalHeightMm,
  }) {}

  @override
  void sendClipboardText({required String text}) {}

  @override
  void sendKey({required int code, required bool down, required bool extended}) {}

  @override
  void sendPointer({required int x, required int y, required int buttons}) {}

  @override
  void sendUnicodeText({required String text}) {}

  @override
  void sendWheel({
    required int x,
    required int y,
    required int deltaX,
    required int deltaY,
  }) {}
}

final class _SlowCloseTunnel implements SshLocalTunnel {
  _SlowCloseTunnel({this.onClose});

  final Future<void> Function()? onClose;
  bool _closed = false;

  @override
  InternetAddress get address => InternetAddress.loopbackIPv4;

  @override
  int get port => 5900;

  @override
  Uint8List? get accessToken => null;

  @override
  bool get once => false;

  @override
  bool get isClosed => _closed;

  @override
  Future<void> close({bool waitRemote = true}) async {
    _closed = true;
    await onClose?.call();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
