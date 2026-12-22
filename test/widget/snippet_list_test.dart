import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart'
    show SSHChannelOpenError, SSHChannelRequestError, SSHStateError;
import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/data/model/app/tag_entry.dart';
import 'package:server_box/data/model/server/snippet.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/snippet/batch_run.dart';
import 'package:server_box/view/page/snippet/list.dart';
import 'package:xterm_plus/core.dart'
    show
        ProgramStatusRecords,
        ShellMark,
        ShellMarkKind,
        TerminalProgress,
        TerminalProgressState;

import '../helpers/route_fixture.dart';
import '../helpers/rust_lib_helper.dart';
import '../helpers/test_db.dart';

/// There has to be a way to make the first snippet, and to search for one, at
/// every width.
///
/// One floating button either way — small beside the pane, the size the server
/// rail uses, and full size on a single column — over a list that leaves room
/// for it. An early return that answers the emptiness before the scaffold is
/// built takes the button away along with the list, which is how this file
/// started.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(initRustLibForTest);

  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('server-box-snippet-');
    await openTestDb();
    // In memory: this page persists the pane width on every drag, and a real
    // write started in a `testWidgets` body never lets go of the box's lock.
  });

  tearDown(() async {
    await closeTestDb();
    await tempDir.delete(recursive: true);
  });

  /// [width] decides the layout: `AdaptivePanes.minWidthForDetail` is 800, so
  /// above it the editor gets a column and the page draws the rail.
  Future<void> pump(WidgetTester tester, {required double width}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = Size(width, 900);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          localizationsDelegates: const [
            ...appLocalizationsDelegates,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          builder: ResponsivePoints.builder,
          home: Builder(
            builder: (context) {
              l10n = AppLocalizations.of(context)!;
              context.setLibL10n();
              return const SnippetListPage();
            },
          ),
        ),
      ),
    );
    // Counted out rather than settled: the tag bar animates, and
    // `pumpAndSettle` on a tree that always has a frame scheduled waits its
    // full ten minutes before giving up.
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
  }

  testWidgets('an empty list on a wide window still offers add and search', (
    tester,
  ) async {
    await pump(tester, width: 1200);

    expect(find.byIcon(Icons.add), findsOneWidget);
    expect(find.byIcon(Icons.search), findsOneWidget);
    // Both are in the bar, where the rest of the app keeps the same actions.
    // Add used to float over the list, which needed two sizes of itself for
    // the two widths and covered the last row of what it was adding to.
    expect(find.byType(FloatingActionButton), findsNothing);
  });

  testWidgets('a narrow window offers both as well', (tester) async {
    await pump(tester, width: 500);

    expect(find.byIcon(Icons.add), findsOneWidget);
    // Search used to be in the pane's own row, which a single column has none
    // of — so there was no way to search on a phone at all.
    expect(find.byIcon(Icons.search), findsOneWidget);
    expect(find.byType(FloatingActionButton), findsNothing);
  });

  testWidgets('a wide window with snippets lists them under the same row', (
    tester,
  ) async {
    seedSshServer(id: 'srv-1', name: 'web-1', host: '10.0.0.1');
    seedSshServer(id: 'srv-2', name: 'web-2', host: '10.0.0.2');
    Stores.snippet.put(
      const Snippet(
        id: 'sn-1',
        name: 'deploy',
        script: 'echo hi',
        autoRunOn: ['srv-1', 'srv-2'],
      ),
    );

    await pump(tester, width: 1200);

    expect(find.text('deploy'), findsOneWidget);
    expect(find.text('echo hi'), findsOneWidget);
    expect(find.byIcon(Icons.bolt_rounded), findsOneWidget);
    expect(find.text('2'), findsOneWidget);
    expect(find.byIcon(Icons.add), findsOneWidget);
  });

  testWidgets('selecting a snippet opens workbench and inserts token chips', (
    tester,
  ) async {
    Stores.snippet.put(
      const Snippet(
        id: 'sn-1',
        name: 'deploy',
        script: 'echo hi',
        tags: ['ops'],
      ),
    );
    Stores.snippet.put(
      const Snippet(
        id: 'sn-2',
        name: 'cleanup',
        script: 'rm -rf /tmp/x',
        tags: ['db'],
      ),
    );

    await pump(tester, width: 1200);

    // Filter by tag chip in the wide rail.
    await tester.tap(find.text('ops').first);
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.text('deploy'), findsOneWidget);
    expect(find.text('cleanup'), findsNothing);

    // Open snippet in the inline workbench.
    await tester.tap(find.text('deploy'));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.byType(FloatingActionButton), findsNothing);
    expect(find.text(r'${ctrl+c}'), findsOneWidget);

    // Replace a mid-text selection with a token chip.
    final scriptField = tester
        .widgetList<EditableText>(find.byType(EditableText))
        .firstWhere((e) => e.controller.text == 'echo hi');
    scriptField.controller.selection = const TextSelection(
      baseOffset: 5,
      extentOffset: 7,
    );
    await tester.tap(find.text(r'${ctrl+c}'));
    await tester.pump();
    expect(scriptField.controller.text, r'echo ${ctrl+c}');

    // Switch back to All and open the second snippet.
    await tester.tap(find.text(libL10n.all).first);
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    await tester.tap(find.text('cleanup'));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(
      tester
          .widgetList<EditableText>(find.byType(EditableText))
          .any((e) => e.controller.text == 'rm -rf /tmp/x'),
      isTrue,
    );
  });

  testWidgets('narrow mode keeps an empty registered tag filter selected', (
    tester,
  ) async {
    Stores.setting.snippetTagRegistry.put([
      const TagEntry(name: 'unused-tag').toJson(),
    ]);
    Stores.snippet.put(
      const Snippet(id: 'sn-1', name: 'deploy', script: 'echo hi'),
    );

    await pump(tester, width: 500);

    await tester.tap(find.text(libL10n.all));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    await tester.tap(find.text('unused-tag'));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    expect(find.text(l10n.tagEmptyState('unused-tag')), findsOneWidget);
    expect(find.text('deploy'), findsNothing);
  });

  testWidgets('multi-select orders snippets and validates target servers', (
    tester,
  ) async {
    seedSshServer(id: 'srv-1', name: 'web-1', host: '10.0.0.1', pwd: 'secret');
    seedSshServer(id: 'srv-2', name: 'web-2', host: '10.0.0.2');
    Stores.snippet.put(
      const Snippet(id: 'sn-1', name: 'deploy', script: './c.sh'),
    );
    Stores.snippet.put(
      const Snippet(
        id: 'sn-2',
        name: 'sudo-reload',
        script: r'echo "${pwd}" | sudo -S systemctl reload nginx',
      ),
    );

    await pump(tester, width: 1200);

    // Enter multi-select mode.
    await tester.tap(find.byIcon(Icons.checklist_rounded));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    // Select both snippets in order.
    await tester.tap(find.text('deploy'));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.text('sudo-reload'));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    expect(find.text('${l10n.snippetBatchOrder} (2)'), findsOneWidget);
    expect(find.text(l10n.snippetBatchRunServers(2)), findsOneWidget);

    // Open server picker and choose both servers.
    await tester.tap(find.text(l10n.snippetBatchRunServers(2)));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    await tester.tap(find.text('web-1'));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.text('web-2'));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.text(libL10n.ok));
    for (var i = 0; i < 16; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    // Batch confirmation sheet shows matrix title, stop-on-error toggle, and
    // flags web-2 which has no password for `${pwd}`.
    expect(find.text(l10n.snippetBatchConfirmTitle(2, 2)), findsOneWidget);
    expect(find.text(l10n.snippetBatchStopOnError), findsOneWidget);
    expect(find.byIcon(Icons.error_outline_rounded), findsOneWidget);
    expect(find.text('${libL10n.run} (1)'), findsOneWidget);

    await tester.tap(find.text(libL10n.cancel));
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  });

  test('stripTerminalAnsi removes CSI, OSC, and C0 control bytes', () {
    const raw = '\x1B]0;title\x07\x1B[32mhello\x07\x08world\x1B[0m\r\n';
    expect(stripTerminalAnsi(raw), 'helloworld\r\n');
  });

  test('redactSecretText masks non-empty secret occurrences', () {
    expect(
      redactSecretText('echo "s3cr3t" | sudo -S id', 's3cr3t'),
      'echo "••••" | sudo -S id',
    );
    expect(redactSecretText('plain line', ''), 'plain line');
    expect(redactSecretText('plain line', null), 'plain line');
  });

  testWidgets('toggling batch mode preserves unsaved editor draft', (
    tester,
  ) async {
    Stores.snippet.put(
      const Snippet(id: 'sn-1', name: 'deploy', script: 'echo hi'),
    );

    await pump(tester, width: 1200);
    await tester.tap(find.text('deploy'));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    final scriptField = tester
        .widgetList<EditableText>(find.byType(EditableText))
        .firstWhere((e) => e.controller.text == 'echo hi');
    scriptField.controller.text = 'echo unsaved draft';
    await tester.pump();

    // Enter and exit batch mode: editor stays mounted and retains its draft.
    await tester.tap(find.byTooltip(l10n.snippetBatchSelect));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('${l10n.snippetBatchOrder} (0)'), findsOneWidget);

    await tester.tap(find.byTooltip(l10n.snippetBatchSelect));
    await tester.pump(const Duration(milliseconds: 50));
    expect(
      tester
          .widgetList<EditableText>(find.byType(EditableText))
          .any((e) => e.controller.text == 'echo unsaved draft'),
      isTrue,
    );
  });

  test('validateSnippetBatchMatrix reports failing step index per server', () {
    final s1 = seedSshServer(
      id: 'srv-1',
      name: 'web-1',
      host: '10.0.0.1',
      pwd: 'pw',
    );
    final s2 = seedSshServer(id: 'srv-2', name: 'web-2', host: '10.0.0.2');
    final errs = validateSnippetBatchMatrix(
      const [
        Snippet(id: 'sn-1', name: 'ready', script: 'echo ready'),
        Snippet(id: 'sn-2', name: 'sudo', script: r'echo ${pwd}'),
      ],
      [s1, s2],
    );
    expect(errs.containsKey('srv-1'), isFalse);
    expect(errs['srv-2']?.stepIndex, 1);
    expect(errs['srv-2']?.message, isNotEmpty);
  });

  test('observeOsc133PtyStep waits for async OSC 133 start and exit marks', () async {
    final status = ProgramStatusRecords();
    final shellDone = Completer<void>();
    final cancelled = Completer<void>();

    // Simulate a remote shell that emits 133;C and 133;D asynchronously after
    // runInTerm returns.
    final stepFuture = observeOsc133PtyStep(
      shellStatus: status,
      sendInput: () async {
        Timer(const Duration(milliseconds: 20), () {
          status.apply(const ShellMark(ShellMarkKind.commandExecuted));
        });
        Timer(const Duration(milliseconds: 50), () {
          status.apply(
            const ShellMark(ShellMarkKind.commandFinished, exitCode: 0),
          );
        });
      },
      shellDone: shellDone.future,
      cancelled: cancelled.future,
      isAlive: () => true,
      policy: const Osc133StepWaitPolicy(
        probeStartGrace: Duration(milliseconds: 200),
        knownStartGrace: Duration(milliseconds: 300),
      ),
    );

    final res = await stepFuture;
    expect(res.outcome, BatchStepOutcome.ok);
    expect(res.exitCode, 0);

    // Non-zero exit code on a subsequent step (with known shell integration).
    final failFuture = observeOsc133PtyStep(
      shellStatus: status,
      sendInput: () async {
        Timer(const Duration(milliseconds: 20), () {
          status.apply(const ShellMark(ShellMarkKind.commandExecuted));
        });
        Timer(const Duration(milliseconds: 50), () {
          status.apply(
            const ShellMark(ShellMarkKind.commandFinished, exitCode: 42),
          );
        });
      },
      shellDone: shellDone.future,
      cancelled: cancelled.future,
      isAlive: () => true,
      policy: const Osc133StepWaitPolicy(
        probeStartGrace: Duration(milliseconds: 200),
        knownStartGrace: Duration(milliseconds: 300),
      ),
    );

    final failRes = await failFuture;
    expect(failRes.outcome, BatchStepOutcome.failed);
    expect(failRes.exitCode, 42);
  });

  test('observeOsc133PtyStep returns sentUnconfirmed without OSC 133 marks', () async {
    final status = ProgramStatusRecords();
    final shellDone = Completer<void>();
    final cancelled = Completer<void>();

    final res = await observeOsc133PtyStep(
      shellStatus: status,
      sendInput: () async {},
      shellDone: shellDone.future,
      cancelled: cancelled.future,
      isAlive: () => true,
      policy: const Osc133StepWaitPolicy(
        probeStartGrace: Duration(milliseconds: 30),
        knownStartGrace: Duration(milliseconds: 60),
      ),
    );
    expect(res.outcome, BatchStepOutcome.sentUnconfirmed);
    expect(res.exitCode, isNull);
  });

  test('canObserveSinglePtyCommand only accepts single non-macro command lines', () {
    final spi = seedSshServer(id: 'srv-1', name: 'web-1', host: '10.0.0.1');
    expect(
      canObserveSinglePtyCommand(
        const Snippet(id: 's1', name: 'single', script: r'echo ${host} && uname'),
        spi,
      ),
      isTrue,
    );
    expect(
      canObserveSinglePtyCommand(
        const Snippet(
          id: 's2',
          name: 'macro',
          script: r'sleep 10${enter}${sleep 2}false',
        ),
        spi,
      ),
      isFalse,
    );
    expect(
      canObserveSinglePtyCommand(
        const Snippet(id: 's3', name: 'multiline', script: 'sleep 10\nfalse'),
        spi,
      ),
      isFalse,
    );
    expect(
      canObserveSinglePtyCommand(
        const Snippet(id: 's4', name: 'blank', script: '   '),
        spi,
      ),
      isFalse,
    );
  });

  test('observeOsc133PtyStep keeps macro/multi-command and busy-shell steps sentUnconfirmed', () async {
    final status = ProgramStatusRecords();
    final shellDone = Completer<void>();
    final cancelled = Completer<void>();

    // Simulate `sleep 10${enter}${sleep 2}false`: an earlier command starts
    // running during sendInput and finishes with exit 0 right after sendInput
    // returns while the queued `false` has not finished yet. Because
    // expectSingleCommand is false, the step must stay sentUnconfirmed rather
    // than reporting ok from the earlier command's 133;D;0.
    final macroRes = await observeOsc133PtyStep(
      shellStatus: status,
      expectSingleCommand: false,
      sendInput: () async {
        status.apply(const ShellMark(ShellMarkKind.commandExecuted));
        await Future<void>.delayed(const Duration(milliseconds: 10));
        Timer(const Duration(milliseconds: 15), () {
          status.apply(
            const ShellMark(ShellMarkKind.commandFinished, exitCode: 0),
          );
        });
      },
      shellDone: shellDone.future,
      cancelled: cancelled.future,
      isAlive: () => true,
      policy: const Osc133StepWaitPolicy(
        probeStartGrace: Duration(milliseconds: 200),
        knownStartGrace: Duration(milliseconds: 300),
      ),
    );
    expect(macroRes.outcome, BatchStepOutcome.sentUnconfirmed);
    expect(macroRes.exitCode, isNull);
    await Future<void>.delayed(const Duration(milliseconds: 25));

    // Stray initial-prompt 133;D before 133;C is ignored on single-command
    // steps, and 133;D without an exit code maps to sentUnconfirmed.
    final cleanStatus = ProgramStatusRecords();
    final noCodeRes = await observeOsc133PtyStep(
      shellStatus: cleanStatus,
      sendInput: () async {
        cleanStatus.apply(const ShellMark(ShellMarkKind.commandFinished));
        Timer(const Duration(milliseconds: 10), () {
          cleanStatus.apply(const ShellMark(ShellMarkKind.commandExecuted));
        });
        Timer(const Duration(milliseconds: 25), () {
          cleanStatus.apply(const ShellMark(ShellMarkKind.commandFinished));
        });
      },
      shellDone: shellDone.future,
      cancelled: cancelled.future,
      isAlive: () => true,
      policy: const Osc133StepWaitPolicy(
        probeStartGrace: Duration(milliseconds: 200),
        knownStartGrace: Duration(milliseconds: 300),
      ),
    );
    expect(noCodeRes.outcome, BatchStepOutcome.sentUnconfirmed);
    expect(noCodeRes.exitCode, isNull);

    // If a prior command is already running when the step starts, even with
    // non-OSC-133 notifications (OSC 9;4 progress) followed by the prior
    // command's 133;D;0, the step must stay sentUnconfirmed.
    final busyStatus = ProgramStatusRecords()
      ..apply(const ShellMark(ShellMarkKind.commandExecuted));
    final busyRes = await observeOsc133PtyStep(
      shellStatus: busyStatus,
      sendInput: () async {
        Timer(const Duration(milliseconds: 10), () {
          busyStatus.apply(
            const TerminalProgress(TerminalProgressState.normal, 50),
          );
        });
        Timer(const Duration(milliseconds: 20), () {
          busyStatus.apply(
            const ShellMark(ShellMarkKind.commandFinished, exitCode: 0),
          );
        });
      },
      shellDone: shellDone.future,
      cancelled: cancelled.future,
      isAlive: () => true,
      policy: const Osc133StepWaitPolicy(
        probeStartGrace: Duration(milliseconds: 50),
        knownStartGrace: Duration(milliseconds: 60),
      ),
    );
    expect(busyRes.outcome, BatchStepOutcome.sentUnconfirmed);
    expect(busyRes.exitCode, isNull);
    await Future<void>.delayed(const Duration(milliseconds: 30));

    // Shell exit aborts even if caller's isAlive has not updated yet.
    final doneAbort = Completer<void>();
    Timer(const Duration(milliseconds: 15), doneAbort.complete);
    final abortedRes = await observeOsc133PtyStep(
      shellStatus: cleanStatus,
      sendInput: () async {},
      shellDone: doneAbort.future,
      cancelled: cancelled.future,
      isAlive: () => true,
      policy: const Osc133StepWaitPolicy(
        probeStartGrace: Duration(milliseconds: 200),
        knownStartGrace: Duration(milliseconds: 300),
      ),
    );
    expect(abortedRes.outcome, BatchStepOutcome.failed);
    expect(abortedRes.exitCode, isNull);
  });

  test('isPreLaunchExecRefusal only retries explicit SSH channel refusals', () {
    expect(isPreLaunchExecRefusal(SSHChannelOpenError(1, 'max sessions')), isTrue);
    expect(isPreLaunchExecRefusal(SSHChannelRequestError('refused')), isTrue);
    expect(isPreLaunchExecRefusal(SSHStateError('closed')), isFalse);
    expect(isPreLaunchExecRefusal(TimeoutException('timed out')), isFalse);
  });
}
