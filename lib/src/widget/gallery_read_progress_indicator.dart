import 'package:flutter/material.dart';

import '../config/ui_config.dart';
import '../service/read_progress_service.dart';

/// The same GID-based reading record used by online and downloaded galleries.
/// Keep its future across transfer-speed rebuilds; only reading events reload it.
class GalleryReadProgressIndicator extends StatefulWidget {
  const GalleryReadProgressIndicator({
    super.key,
    required this.gid,
    required this.pageCount,
    this.padding = EdgeInsets.zero,
    this.color,
  });

  final int gid;
  final int pageCount;
  final EdgeInsetsGeometry padding;
  final Color? color;

  @override
  State<GalleryReadProgressIndicator> createState() =>
      _GalleryReadProgressIndicatorState();
}

class _GalleryReadProgressIndicatorState
    extends State<GalleryReadProgressIndicator> {
  late ReadProgressService _service;
  late Future<int> _progress;
  VoidCallback? _removeListener;

  void _subscribe() {
    _service = readProgressService;
    _progress = _service.getReadProgress(widget.gid);
    _removeListener = _service.addListenerId(
        '${ReadProgressService.readProgressUpdateId}::${widget.gid}', () {
      if (mounted) {
        setState(() {
          _progress = _service.getReadProgress(widget.gid);
        });
      }
    });
  }

  @override
  void initState() {
    super.initState();
    _subscribe();
  }

  @override
  void didUpdateWidget(GalleryReadProgressIndicator oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.gid != widget.gid ||
        !identical(_service, readProgressService)) {
      _removeListener?.call();
      _subscribe();
    }
  }

  @override
  void dispose() {
    _removeListener?.call();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<int>(
        key: ValueKey(widget.gid),
        future: _progress,
        builder: (context, snapshot) {
          final index = snapshot.data ?? 0;
          // Match the online cards: index zero is also the no-record sentinel.
          // An unknown page count must never produce an indeterminate spinner.
          if (snapshot.hasError || index <= 0 || widget.pageCount <= 0) {
            return const SizedBox.shrink();
          }
          final color = widget.color ?? UIConfig.galleryCardTextColor(context);
          return Padding(
            padding: widget.padding,
            child: SizedBox.square(
              dimension: UIConfig.galleryCardReadProgressIndicatorSize,
              child: CircularProgressIndicator(
                value: ((index + 1) / widget.pageCount).clamp(0.0, 1.0),
                strokeWidth: 2,
                backgroundColor: color.withValues(alpha: 0.2),
                valueColor: AlwaysStoppedAnimation<Color>(color),
              ),
            ),
          );
        },
      );
}
