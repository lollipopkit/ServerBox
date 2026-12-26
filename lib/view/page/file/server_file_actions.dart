import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/plugin/plugin_guards.dart';
import 'package:server_box/data/file/file_preview.dart';
import 'package:server_box/data/model/file/file_backend.dart';
import 'package:server_box/data/model/file/file_ref.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/system.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/data/terminal/shell_pin.dart';
import 'package:server_box/data/terminal/terminal_source.dart';
import 'package:server_box/src/rust/api/files.dart' as files;
import 'package:server_box/src/rust/api/plugin.dart' as ffi_plugin;
import 'package:server_box/view/page/file/download.dart';
import 'package:server_box/view/page/file/file_browser.dart';
import 'package:server_box/view/page/routes.dart';
import 'package:server_box/view/page/ssh/page/args.dart';
import 'package:server_box/view/page/ssh/present_server.dart';
import 'package:server_box/view/widget/plugin_command.dart';

/// Why the plugins that guard [serverId] do not let [paths] of it be deleted.
Future<String?> serverDeletionRefusal(
  BuildContext context,
  String serverId,
  List<String> paths,
) => guardRefusal(
  ProviderScope.containerOf(context, listen: false),
  serverId,
  ffi_plugin.PluginGuardedAction.fileDelete(paths: paths),
);

/// What a server's files offer beyond the browser's own actions, whichever
/// transport lists them: the SSH page and the Monitor page both mix this in,
/// so a new action lands on both.
mixin ServerFileActions<W extends ConsumerStatefulWidget> on ConsumerState<W> {
  Spi get fileServer;

  /// [path] on the server the listing is of.
  FileRef serverRefOf(String path);

  /// Puts a file of this device's into the directory shown.
  Future<void> uploadInto(FileBrowserHandle handle);

  /// Opens [entry] in this app: a preview, or the editor when [forceEditor].
  Future<void> openInApp(
    FileBrowserHandle handle,
    FileEntry entry,
    String path, {
    required bool forceEditor,
  });

  /// The connection the listing came over, which commands about it run on.
  ShellPin get shellPin;

  /// Whether the terminal editor is started with sudo.
  bool get editsWithSudo => false;

  /// The commands below are POSIX shell's.
  bool get _hasPosixShell =>
      ref.readPresentServer(fileServer.id)?.status.system != SystemType.windows;

  List<ContextMenuAction> serverCreateActions(FileBrowserHandle handle) => [
    ContextMenuAction(
      icon: Icons.upload_file,
      text: libL10n.upload,
      onTap: () => uploadInto(handle),
    ),
  ];

  List<ContextMenuAction> serverEntryActions(
    FileBrowserHandle handle,
    FileEntry entry,
    String path,
  ) => [
    if (!entry.isDir) ...[
      ContextMenuAction(
        icon: Icons.edit,
        text: libL10n.edit,
        onTap: () => openServerFile(handle, entry, path, forceEditor: true),
      ),
      ContextMenuAction(
        icon: Icons.download,
        text: libL10n.download,
        onTap: () => _download(entry, path),
      ),
      if (_hasPosixShell && files.filesExtractCommand(path: entry.name) != null)
        ContextMenuAction(
          icon: Icons.folder_zip,
          text: libL10n.decompress,
          onTap: () => _decompress(handle, entry, path),
        ),
    ],
    ...pluginCommandActions(
      context,
      serverId: fileServer.id,
      target: ffi_plugin.PluginCommandTarget.file(
        path: path,
        directory: entry.isDir,
      ),
    ),
  ];

  /// Opens [entry] in the terminal editor the user configured (#489) when it
  /// is text or [forceEditor] asks for one, else in this app.
  Future<void> openServerFile(
    FileBrowserHandle handle,
    FileEntry entry,
    String path, {
    required bool forceEditor,
  }) async {
    final editor = Stores.setting.sftpEditor.fetch();
    final isText = switch (classifyFilePreviewByName(entry.name)) {
      FilePreviewKind.text ||
      FilePreviewKind.markdown ||
      FilePreviewKind.structured ||
      FilePreviewKind.svg => true,
      _ => false,
    };
    if (editor.isEmpty || !_hasPosixShell || !(forceEditor || isText)) {
      return openInApp(handle, entry, path, forceEditor: forceEditor);
    }
    if (!_typable(path)) return;
    final sudo = editsWithSudo;
    await _inTerminal(
      handle,
      shellPin,
      files.filesEditorCommand(editor: editor, path: path, sudo: sudo),
      sudo: sudo,
    );
  }

  void _download(FileEntry entry, String path) {
    // Before the question: the listing may have moved to another route by the
    // time it is answered.
    final source = serverRefOf(path);
    context.showSheet(
      title: libL10n.attention,
      child: Text('${l10n.dl2Local(entry.name)}\n${l10n.keepForeground}'),
      actions: [
        Btn.cancel(),
        Btn.text(
          text: libL10n.download,
          onTap: () {
            context.popSheet();
            if (!mounted) return;
            unawaited(
              queueServerDownload(
                context,
                ref,
                serverId: fileServer.id,
                name: entry.name,
                remotePath: path,
                source: source,
              ),
            );
          },
        ),
      ],
    );
  }

  Future<void> _decompress(
    FileBrowserHandle handle,
    FileEntry entry,
    String path,
  ) async {
    final dir = handle.path;
    if (!_typable(path) || !_typable(dir)) return;
    final cmd = files.filesExtractCommand(path: path);
    if (cmd == null) return;
    // Before the question, as [_download]'s source is.
    final pin = shellPin;
    final confirm = await context.showSheet<bool>(
      title: libL10n.attention,
      child: SelectableText(
        cmd,
        style: const TextStyle(fontFamily: 'monospace'),
      ),
      actions: Btnx.cancelRedOk,
    );
    if (confirm != true || !mounted) return;
    // In a terminal rather than silently: unpacking can take a while, can ask
    // about overwriting, and can fail in ways only its own output explains.
    await _inTerminal(
      handle,
      pin,
      files.filesInDirCommand(dir: dir, command: cmd),
    );
  }

  Future<void> _inTerminal(
    FileBrowserHandle handle,
    ShellPin pin,
    String command, {
    bool sudo = false,
  }) async {
    await AppRoutes.openSsh(
      context,
      SshPageArgs(
        source: ServerSource(fileServer),
        initCmd: command,
        initCmdSudo: sudo,
        pin: pin,
      ),
    );
    if (mounted) await handle.refresh();
  }

  static final _controlChars = RegExp(r'[\x00-\x1F\x7F]');

  /// Whether [path] can be typed into a terminal: one with a control character
  /// is keys pressed there, quoted or not.
  bool _typable(String path) {
    if (!_controlChars.hasMatch(path)) return true;
    Toast.error(libL10n.invalid);
    return false;
  }
}
