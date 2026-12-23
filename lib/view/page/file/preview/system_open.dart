import 'dart:io';

import 'package:fl_lib/fl_lib.dart';

/// Extensions that desktop OS launchers execute directly rather than preview.
/// For these, reveal the file in the OS file manager instead of executing it.
const _executableExts = {
  // Windows executables, scripts, installers, shortcuts, disk images & handlers
  'exe',
  'bat',
  'cmd',
  'com',
  'msi',
  'msu',
  'ps1',
  'vbs',
  'vbe',
  'js',
  'jse',
  'ws',
  'wsf',
  'wsh',
  'scr',
  'lnk',
  'hta',
  'cpl',
  'msc',
  'pif',
  'reg',
  'inf',
  'scf',
  'url',
  'website',
  'chm',
  'search-ms',
  'library-ms',
  'settingcontent-ms',
  'diagcab',
  'application',
  'appref-ms',
  'gadget',
  'msix',
  'appx',
  'msixbundle',
  'appxbundle',
  'ps1xml',
  'psc1',
  'iso',
  'img',
  'vhd',
  'vhdx',
  // macOS & Linux executables, bundles, scripts & launchers
  'sh',
  'command',
  'tool',
  'app',
  'workflow',
  'pkg',
  'mpkg',
  'dmg',
  'mobileconfig',
  'scpt',
  'applescript',
  'osa',
  'scptd',
  'terminal',
  'webloc',
  'inetloc',
  'action',
  'appimage',
  'desktop',
  'run',
  // Cross-platform interpreted / VM code
  'jar',
  'jnlp',
  'py',
  'pyw',
  'rb',
  'pl',
};

/// Lowercased extension extracted from [name], trimming trailing spaces/dots
/// and also recognizing leading-dot names such as `.bat` or `.exe`.
String _dangerousExtOf(String name) {
  final slash = name.lastIndexOf(RegExp(r'[/\\]'));
  final base = (slash >= 0 ? name.substring(slash + 1) : name)
      .trimRight()
      .replaceAll(RegExp(r'\.+$'), '');
  final dot = base.lastIndexOf('.');
  if (dot < 0 || dot == base.length - 1) return '';
  return base.substring(dot + 1).toLowerCase();
}

/// Opens [nativePath] in the OS default viewer on desktop, or triggers the
/// system share/open-with sheet on mobile.
///
/// Executable/script extensions are revealed in the file manager rather than
/// executed directly. Desktop launchers run detached so viewing an external
/// app never blocks the Flutter isolate.
Future<bool> openFileWithSystemApp(String nativePath, {String? title}) async {
  final file = File(nativePath);
  if (!await file.exists()) {
    Toast.error(libL10n.fail);
    return false;
  }
  final absPath = file.absolute.path;
  try {
    if (isMobile) {
      await Pfs.sharePaths(paths: [absPath], title: title);
      return true;
    }

    final pathExt = _dangerousExtOf(absPath);
    final titleExt = title == null ? '' : _dangerousExtOf(title);
    if (_executableExts.contains(pathExt) || _executableExts.contains(titleExt)) {
      await Pfs.revealPath(absPath);
      return true;
    }

    switch (Pfs.type) {
      case Pfs.macos:
        await Process.start(
          'open',
          [absPath],
          mode: ProcessStartMode.detached,
        );
        return true;
      case Pfs.linux:
        await Process.start(
          'xdg-open',
          [absPath],
          mode: ProcessStartMode.detached,
        );
        return true;
      case Pfs.windows:
        // Use ShellExecute via FileProtocolHandler instead of `explorer` so
        // filenames containing commas cannot split into explorer flags.
        await Process.start(
          'rundll32.exe',
          ['url.dll,FileProtocolHandler', absPath],
          mode: ProcessStartMode.detached,
        );
        return true;
      default:
        await Pfs.sharePaths(paths: [absPath], title: title);
        return true;
    }
  } catch (e, s) {
    Loggers.app.warning('openFileWithSystemApp: $absPath', e, s);
    Toast.error(libL10n.fail, body: '$e');
    return false;
  }
}
