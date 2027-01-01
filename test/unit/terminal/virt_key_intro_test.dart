import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/data/model/terminal/virtual_key.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/generated/l10n/l10n_en.dart';
import 'package:server_box/view/page/ssh/page/virt_key_intro.dart';

import '../../helpers/test_db.dart';

void main() {
  setUp(openTestDb);
  tearDown(closeTestDb);

  Future<List<String>> take(WidgetTester tester, List<VirtualKey> keys) async {
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (c) {
            context = c;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    return [for (final e in VirtKeyIntroStep.take(context, keys)) e.body];
  }

  final lock = AppLocalizationsEn().virtKeyIntroModifiersTip;

  testWidgets('a new install is told everything, once', (tester) async {
    final told = await take(tester, VirtualKey.values);
    expect(told.length, greaterThan(1));
    expect(told, contains(lock));
    expect(await take(tester, VirtualKey.values), isEmpty);
  });

  testWidgets('one that has been through it is told of the lock, once', (
    tester,
  ) async {
    Stores.setting.virtualKeyIntroShown.put(true);
    expect(await take(tester, VirtualKey.values), [lock]);
    expect(await take(tester, VirtualKey.values), isEmpty);
  });

  testWidgets('where a tap already stays on, the lock is not told of', (
    tester,
  ) async {
    Stores.setting.sshVirtualKeyAutoOff.put(false);
    final told = await take(tester, VirtualKey.values);
    expect(told, isNotEmpty);
    expect(told, isNot(contains(lock)));
    expect(await take(tester, VirtualKey.values), isEmpty);
    // Until it does not.
    Stores.setting.sshVirtualKeyAutoOff.put(true);
    expect(await take(tester, VirtualKey.values), [lock]);
  });

  testWidgets('a bar without modifiers leaves it for one that has them', (
    tester,
  ) async {
    Stores.setting.virtualKeyIntroShown.put(true);
    expect(await take(tester, [VirtualKey.esc, VirtualKey.up]), isEmpty);
    expect(await take(tester, [VirtualKey.ctrl]), [lock]);
  });

  testWidgets('a hardware keyboard stays with the walkthrough', (tester) async {
    final terminal = FocusNode();
    final typed = <KeyEvent>[];
    final intro = FocusScopeNode();
    addTearDown(terminal.dispose);
    addTearDown(intro.dispose);
    var up = false;
    var next = 0;
    late StateSetter setState;
    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (_, set) {
            setState = set;
            return Material(
              child: Column(
                children: [
                  ExcludeFocus(
                    excluding: up,
                    child: Focus(
                      focusNode: terminal,
                      autofocus: true,
                      onKeyEvent: (_, event) {
                        typed.add(event);
                        return KeyEventResult.handled;
                      },
                      child: const SizedBox(height: 10),
                    ),
                  ),
                  if (up)
                    VirtKeyIntroFocus(
                      node: intro,
                      onClose: () {
                        set(() => up = false);
                        WidgetsBinding.instance.addPostFrameCallback(
                          (_) => terminal.requestFocus(),
                        );
                      },
                      child: TextButton(
                        onPressed: () => next++,
                        child: const Text('next'),
                      ),
                    ),
                  TextButton(onPressed: () {}, child: const Text('Ctrl')),
                ],
              ),
            );
          },
        ),
      ),
    );
    await tester.pump();
    expect(terminal.hasFocus, isTrue);

    terminal.unfocus();
    setState(() => up = true);
    await tester.pump();
    intro.requestFocus();
    await tester.pump();
    terminal.requestFocus();
    await tester.pump();
    expect(terminal.hasFocus, isFalse);

    FocusNode of(String text) => Focus.of(tester.element(find.text(text)));
    for (var i = 0; i < 3; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(of('next').hasFocus, isTrue);
      expect(of('Ctrl').hasFocus, isFalse);
    }

    // However long it is held, a key acts once, as it comes up.
    Future<void> hold(LogicalKeyboardKey key) async {
      await tester.sendKeyDownEvent(key);
      await tester.sendKeyRepeatEvent(key);
      await tester.sendKeyRepeatEvent(key);
      await tester.pump();
    }

    await hold(LogicalKeyboardKey.enter);
    expect(next, 0);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
    expect(next, 1);

    await hold(LogicalKeyboardKey.escape);
    expect(up, isTrue);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(up, isFalse);
    await tester.pump();
    expect(terminal.hasFocus, isTrue);
    expect(typed, isEmpty);
  });
}
