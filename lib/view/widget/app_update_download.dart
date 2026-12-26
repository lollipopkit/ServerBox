import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/chan.dart';

/// An Android-only alternative to the update sheet's external URL action.
/// Release and ABI selection stay in fl_lib; the platform download manager
/// keeps both the download and its notification alive after the sheet closes.
final class AppUpdateDownload extends StatefulWidget {
  const AppUpdateDownload({super.key, required this.url});

  static Widget? notice(BuildContext context) {
    final url = AppUpdate.url;
    if (!isAndroid || url == null) return null;
    return AppUpdateDownload(key: ValueKey(url), url: url);
  }

  final String url;

  @override
  State<AppUpdateDownload> createState() => _AppUpdateDownloadState();
}

final class _AppUpdateDownloadState extends State<AppUpdateDownload> {
  String _state = 'unavailable';
  double? _progress;
  bool _acting = false;
  Future<void>? _refreshing;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!_acting && (_state == 'running' || _state == 'busy')) {
        unawaited(_refresh());
      }
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _refresh() {
    return _refreshing ??= _readStatus().whenComplete(() {
      _refreshing = null;
    });
  }

  Future<void> _readStatus() async {
    final status = await MethodChans.updateDownloadStatus(widget.url);
    if (!mounted) return;
    final received = status?['received'];
    final total = status?['total'];
    setState(() {
      _state = status?['state'] as String? ?? 'unavailable';
      _progress = received is num && total is num && total > 0
          ? (received / total).clamp(0.0, 1.0).toDouble()
          : null;
    });
  }

  Future<void> _act(String method) async {
    if (_acting) return;
    setState(() => _acting = true);
    try {
      await _refreshing;
      final ok = await MethodChans.updateDownloadAction(method, widget.url);
      if (!mounted) return;
      if (!ok) Toast.error(libL10n.fail);
      await _refresh();
    } finally {
      if (mounted) setState(() => _acting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_state == 'unavailable') return const SizedBox.shrink();
    final running = _state == 'running';
    final busy = _state == 'busy';
    final failed = _state == 'failed';
    final (icon, label, action) = switch (_state) {
      'ready' => (Icons.install_mobile, libL10n.install, 'installUpdateDownload'),
      'running' => (Icons.cancel, libL10n.cancel, 'cancelUpdateDownload'),
      'failed' => (Icons.refresh, libL10n.retry, 'startUpdateDownload'),
      _ => (Icons.download, libL10n.download, 'startUpdateDownload'),
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (running || busy) ...[
          LinearProgressIndicator(value: busy ? null : _progress),
          if (!busy && _progress != null)
            Text('${(_progress! * 100).round()}%', textAlign: TextAlign.center),
        ],
        if (failed) Text(libL10n.fail),
        OutlinedButton.icon(
          icon: Icon(icon),
          label: Text(label),
          onPressed: _acting || busy ? null : () => _act(action),
        ),
      ],
    );
  }
}
