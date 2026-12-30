import 'dart:async';
import 'dart:collection';

import 'package:material_ui/material_ui.dart';
import 'package:server_box/view/widget/surface_widgets.dart';

/// Bounded, coalesced streaming line buffer for plugin job and dependency
/// installation logs.
///
/// Drops oldest lines beyond [maxLines] and batches listener notifications
/// every [flushInterval] so high-throughput stdout/stderr streams do not flood
/// the widget tree. Call [flushNow] when a stream finishes to publish any
/// trailing buffered lines immediately.
final class PluginLogBufferController extends ChangeNotifier {
  final int maxLines;
  final Duration flushInterval;

  final ListQueue<String> _queue = ListQueue<String>();
  List<String> _lines = const [];
  Timer? _flushTimer;
  bool _dirty = false;
  bool _disposed = false;

  PluginLogBufferController({
    this.maxLines = 2000,
    this.flushInterval = const Duration(milliseconds: 50),
  }) : assert(maxLines > 0);

  List<String> get lines => _lines;
  bool get isEmpty => _lines.isEmpty;
  bool get isNotEmpty => _lines.isNotEmpty;
  int get lineCount => _lines.length;

  void appendLine(String line) {
    if (_disposed) return;
    if (_queue.length >= maxLines) {
      _queue.removeFirst();
    }
    _queue.addLast(line);
    _dirty = true;
    _flushTimer ??= Timer(flushInterval, flushNow);
  }

  void flushNow() {
    _flushTimer?.cancel();
    _flushTimer = null;
    if (!_dirty || _disposed) return;
    _dirty = false;
    _lines = _queue.toList(growable: false);
    notifyListeners();
  }

  void clear() {
    _flushTimer?.cancel();
    _flushTimer = null;
    _dirty = false;
    _queue.clear();
    if (_lines.isNotEmpty && !_disposed) {
      _lines = const [];
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _flushTimer?.cancel();
    _flushTimer = null;
    super.dispose();
  }
}

/// Shared monospace auto-scrolling log viewport backed by
/// [PluginLogBufferController], reused by dependency installation and streaming
/// plugin job sheets.
final class PluginStreamingLogView extends StatefulWidget {
  final PluginLogBufferController controller;
  final bool running;
  final String emptyText;
  final double minHeight;

  const PluginStreamingLogView({
    super.key,
    required this.controller,
    required this.running,
    this.emptyText = '—',
    this.minHeight = 160,
  });

  @override
  State<PluginStreamingLogView> createState() => _PluginStreamingLogViewState();
}

class _PluginStreamingLogViewState extends State<PluginStreamingLogView> {
  final ScrollController _scroll = ScrollController();
  bool _scrollScheduled = false;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onLinesChanged);
  }

  @override
  void didUpdateWidget(covariant PluginStreamingLogView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_onLinesChanged);
      widget.controller.addListener(_onLinesChanged);
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onLinesChanged);
    _scroll.dispose();
    super.dispose();
  }

  void _onLinesChanged() {
    if (!mounted) return;
    setState(() {});
    if (widget.controller.isEmpty || _scrollScheduled) return;
    _scrollScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scrollScheduled = false;
      if (!mounted || !_scroll.hasClients) return;
      _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final lines = widget.controller.lines;
    return Container(
      width: double.infinity,
      constraints: BoxConstraints(minHeight: widget.minHeight),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.65),
        borderRadius: BorderRadius.circular(10),
      ),
      child: lines.isEmpty
          ? Center(
              child: widget.running
                  ? LoadingRing.small
                  : Text(
                      widget.emptyText,
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 12,
                      ),
                    ),
            )
          : ListView.builder(
              controller: _scroll,
              itemCount: lines.length,
              itemBuilder: (_, i) => SelectableText(
                lines[i],
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 11.5,
                  height: 1.35,
                ),
              ),
            ),
    );
  }
}
