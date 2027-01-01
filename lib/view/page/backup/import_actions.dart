import 'dart:async';
import 'dart:convert';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/sync/server_import_service.dart';
import 'package:server_box/data/model/app/bak/backup_reader.dart';
import 'package:server_box/data/model/server/snippet.dart';
import 'package:server_box/data/provider/snippet.dart';
import 'package:server_box/view/page/backup/service.dart';
import 'package:server_box/view/widget/local_vault_sheet.dart';
import 'package:server_box/view/widget/proxy_command_sheet.dart';

abstract final class BackupImportActions {
  static Future<void> importSnippet(BuildContext context, WidgetRef ref) async {
    final data = await context.showImportSheet(
      title: libL10n.snippet,
      // Without its id: every entry made from it would be the same record.
      modelDef: Snippet.example.toJson()..remove('id'),
    );
    if (data == null || !context.mounted) return;
    String str;
    try {
      str = utf8.decode(data);
    } on FormatException catch (e, s) {
      context.showErrSheet(e, s, libL10n.error);
      return;
    }
    final text = str.trim();
    if (!await _routeImport(context, text)) return;
    final (list, _) = await context.showLoadingSheet(
      fn: () => compute((s) => json.decode(s) as List, text),
    );
    if (list == null || list.isEmpty || !context.mounted) return;
    final snippets = <Snippet>[];
    final errs = <String>[];
    for (final item in list) {
      try {
        final snippet = Snippet.fromJson(
          Map<String, dynamic>.from(item as Map),
        );
        snippets.add(snippet);
      } catch (e) {
        errs.add(e.toString());
      }
    }
    if (errs.isNotEmpty) {
      await context.showSheet(
        title: libL10n.error,
        child: SingleChildScrollView(child: Text(errs.join('\n'))),
      );
      return;
    }
    if (snippets.isEmpty) {
      Toast.show(libL10n.empty);
      return;
    }
    final snippetNames = snippets.map((e) => e.name).join(', ');
    // The dialog answers; the page acts on the answer, and closes
    // itself. Doing both from the button meant two pops in a row from a
    // callback that can see two navigators.
    final confirmed = await context.showSheet<bool>(
      title: libL10n.attention,
      child: SingleChildScrollView(
        child: Text(libL10n.askContinue('${libL10n.import} [$snippetNames]')),
      ),
      actions: Btn.ok().toList,
    );
    if (confirmed != true || !context.mounted) return;
    if (!await ensureVaultPersisted(context) || !context.mounted) return;
    try {
      ref.read(snippetProvider.notifier).addAll(snippets);
    } catch (e, s) {
      Loggers.app.warning('Import snippets failed', e, s);
      context.showErrSheet(e, s, libL10n.import);
      return;
    }
    context.pop();
  }

  static Future<void> bulkImportServers(BuildContext context) async {
    final data = await context.showImportSheet(
      title: libL10n.server,
      modelDef: ServerImportService.serverImportModelDef,
    );
    if (data == null || !context.mounted) return;
    String text;
    try {
      text = utf8.decode(data);
    } on FormatException catch (e, s) {
      context.showErrSheet(e, s, libL10n.error);
      return;
    }

    try {
      text = text.trim();
      if (!await _routeImport(context, text)) return;
      final (parsed, err) = await context.showLoadingSheet(
        fn: () => compute(ServerImportService.parseServerImportJson, text),
      );
      if (err != null || parsed == null || !context.mounted) return;
      final cmdEntries = parsed.proxyCommandEntries;
      final bool allowProxyCommand;
      if (cmdEntries.isNotEmpty) {
        final choice = await showProxyCommandImportReviewSheet(
          context,
          cmdEntries,
        );
        if (choice == null || !context.mounted) return;
        allowProxyCommand = choice;
      } else {
        final sure = await context.showSheet<bool>(
          title: libL10n.import,
          child: Text(
            libL10n.askContinue('${parsed.serverCount} ${libL10n.server}'),
          ),
          actions: Btnx.oks,
        );
        if (sure != true || !context.mounted) return;
        allowProxyCommand = false;
      }
      if (!await ensureVaultPersisted(context) || !context.mounted) return;
      final (suc, saveErr) = await context.showLoadingSheet(
        fn: () async {
          switch (parsed) {
            case ParsedRouteNativeImport(:final bundles):
              ServerImportService.persistImportedRouteBundles(
                bundles,
                allowProxyCommand: allowProxyCommand,
              );
            case ParsedLegacyServerImport(:final records):
              ServerImportService.persistImportedServers(
                records,
                allowProxyCommand: allowProxyCommand,
              );
          }
          return true;
        },
      );
      if (saveErr != null || suc != true) return;
      Toast.success(libL10n.success);
    } catch (e, s) {
      if (context.mounted) context.showErrSheet(e, s, libL10n.import);
      Loggers.app.warning('Import servers failed', e, s);
    }
  }

  /// Hands an imported document to whichever reader owns it, and answers
  /// whether that is the calling tile.
  ///
  /// Every import tile here takes the same dialog and the same document, so a
  /// backup can arrive at any of them. Restoring it is what keeps that from
  /// being an error, since the tile's own reader would answer with a cast
  /// failure — which says what went wrong and not what to do instead.
  ///
  /// A document this answers false for is not the caller's to read: it was a
  /// backup and has been restored, it could not be read and the failure is on
  /// screen, or the page was gone before that could be decided. Every caller's
  /// next step opens another dialog, which is why none of the three continues.
  static Future<bool> _routeImport(BuildContext context, String text) async {
    // An encrypted envelope is not JSON, so it is recognised before anything
    // tries to parse it.
    if (AgeCryptor.isEncryptedText(text)) {
      await BackupService.restoreFromText(context, text);
      return false;
    }
    final (isBackup, err) = await context.showLoadingSheet(
      fn: () => compute(BackupReader.isBackup, text),
    );
    // A context that has been deactivated cannot open the dialog every caller
    // leads with, and `showLoadingSheet` closes the one it was reading behind
    // on its own, so this is reachable.
    if (!context.mounted) return false;
    // Reported by `showLoadingSheet` in a dialog of its own already; throwing
    // it raised a second one for the same failure.
    if (err != null) return false;
    if (isBackup != true) return true;
    await BackupService.restoreFromText(context, text);
    return false;
  }
}
