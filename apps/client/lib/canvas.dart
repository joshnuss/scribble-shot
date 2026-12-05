import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:scribbleshot_annotation/annotation.dart' as annotation;

enum EditorTool { pen, marker, highlighter, eraser, pan }

/// Brush settings are logical screen pixels at full pressure. Stored strokes
/// use image pixels and must stay within the shared protocol's width limits.
double imageStrokeWidth(double screenWidth, double scale) =>
    (screenWidth / scale).clamp(0.5, 512);

/// Input and rendering share image coordinates with the daemon's PNG exporter.
class AnnotationCanvas extends StatefulWidget {
  const AnnotationCanvas({
    super.key,
    required this.document,
    required this.image,
    required this.strokes,
    required this.tool,
    required this.color,
    required this.width,
    required this.onStroke,
    required this.onErase,
    required this.onPreview,
    required this.onCancelPreview,
    required this.onCursor,
    required this.onError,
    this.onImageReady,
    this.onScaleChanged,
    this.previews = const [],
    this.cursors = const [],
  });

  final annotation.Document document;
  final Uint8List image;
  final List<annotation.Stroke> strokes, previews;
  final List<Offset> cursors;
  final EditorTool tool;
  final String color;
  final double width;
  final Future<void> Function(annotation.Stroke) onStroke;
  final Future<void> Function(Set<String>) onErase;
  final void Function(annotation.Stroke) onPreview;
  final void Function(String) onCancelPreview;
  final void Function(Offset?) onCursor;
  final void Function(Object) onError;
  final VoidCallback? onImageReady;
  final ValueChanged<double>? onScaleChanged;

  @override
  State<AnnotationCanvas> createState() => _AnnotationCanvasState();
}

class _AnnotationCanvasState extends State<AnnotationCanvas> {
  final _transform = TransformationController();
  ({Matrix4 matrix, Offset focal})? _trackpadStart;
  Size? _viewport;
  int? _pointer;
  PointerDeviceKind? _pointerKind;
  Duration? _lastPenEvent;
  final _touches = <int>{};
  annotation.Stroke? _stroke;
  final _erased = <String>{};
  final _saving = <annotation.Stroke>[];
  bool _erasing = false;
  int _previewIndex = 0;
  Duration _lastPreview = Duration.zero;

  @override
  void initState() {
    super.initState();
    _transform.addListener(_scaleChanged);
  }

  void _scaleChanged() {
    // Fit runs during layout; publish after the frame so the toolbar can
    // reflect the effective width without rebuilding an ancestor mid-layout.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        widget.onScaleChanged?.call(_transform.value.getMaxScaleOnAxis());
      }
    });
  }

  @override
  void dispose() {
    if (_stroke case final stroke?) widget.onCancelPreview(stroke.id);
    _transform.dispose();
    super.dispose();
  }

  void _fit() {
    final size = _viewport;
    if (size == null) return;
    final doc = widget.document;
    final scale = math
        .min((size.width - 48) / doc.width, (size.height - 48) / doc.height)
        .clamp(0.02, 8.0);
    _transform.value = Matrix4.identity()
      ..translateByDouble(
        (size.width - doc.width * scale) / 2,
        (size.height - doc.height * scale) / 2,
        0,
        1,
      )
      // InteractiveViewer reads the maximum XYZ scale. Leaving Z at 1
      // misreports every zoom below 100%, including fitted screenshots.
      ..scaleByDouble(scale, scale, scale, 1);
  }

  Offset _position(PointerEvent event) =>
      _transform.toScene(event.localPosition);

  void _navigate(Matrix4 start, Offset focal, Offset pan, double factor) {
    final scene = MatrixUtils.transformPoint(Matrix4.inverted(start), focal);
    final scale = (start.getMaxScaleOnAxis() * factor).clamp(0.02, 16.0);
    _transform.value = Matrix4.identity()
      ..translateByDouble(
        focal.dx + pan.dx - scene.dx * scale,
        focal.dy + pan.dy - scene.dy * scale,
        0,
        1,
      )
      ..scaleByDouble(scale, scale, scale, 1);
  }

  void _scroll(PointerSignalEvent event) {
    // InteractiveViewer handles navigation in Hand mode. Other tools retain
    // direct mouse/touch/pen drawing while trackpad signals navigate the view.
    if (widget.tool == EditorTool.pan || _pointer != null) return;
    if (event is! PointerScrollEvent && event is! PointerScaleEvent) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (event) {
      final zoom = HardwareKeyboard.instance.isControlPressed;
      _navigate(
        _transform.value,
        event.localPosition,
        event is PointerScrollEvent && !zoom ? -event.scrollDelta : Offset.zero,
        event is PointerScaleEvent
            ? event.scale
            : zoom && event is PointerScrollEvent
            ? math.exp(-event.scrollDelta.dy / 200)
            : 1,
      );
    });
  }

  void _observePen(PointerEvent event) {
    if (event.kind != PointerDeviceKind.stylus &&
        event.kind != PointerDeviceKind.invertedStylus) {
      return;
    }
    _lastPenEvent = event.timeStamp;
    // A pen arriving after a palm/finger cancels the uncommitted touch stroke.
    if (_pointerKind == PointerDeviceKind.touch) _cancelActive();
  }

  void _down(PointerDownEvent event) {
    _observePen(event);
    if (event.kind == PointerDeviceKind.touch) {
      _touches.add(event.pointer);
      if (_touches.length > 1) {
        if (_pointerKind == PointerDeviceKind.touch) _cancelActive();
        return;
      }
      // This is a proximity/grace heuristic, not hardware palm rejection.
      if (_lastPenEvent != null &&
          event.timeStamp - _lastPenEvent! <
              const Duration(milliseconds: 500)) {
        return;
      }
    }
    if (_pointer != null ||
        widget.tool == EditorTool.pan ||
        (event.kind == PointerDeviceKind.mouse &&
            event.buttons != kPrimaryMouseButton)) {
      return;
    }
    final p = _position(event);
    if (p.dx < 0 ||
        p.dy < 0 ||
        p.dx > widget.document.width ||
        p.dy > widget.document.height) {
      return;
    }
    _pointer = event.pointer;
    _pointerKind = event.kind;
    _erasing =
        widget.tool == EditorTool.eraser ||
        event.kind == PointerDeviceKind.invertedStylus;
    _erased.clear();
    _previewIndex = 0;
    _lastPreview = Duration.zero;
    if (!_erasing) {
      _stroke = annotation.Stroke(
        id: annotation.newId(),
        tool: annotation.Brush.values.byName(widget.tool.name),
        color: widget.color,
        width: imageStrokeWidth(
          widget.width,
          _transform.value.getMaxScaleOnAxis(),
        ),
        points: [_sample(event)],
      );
    }
    _move(event);
  }

  annotation.Sample _sample(PointerEvent event) {
    final p = _position(event);
    final pressure =
        event.kind == PointerDeviceKind.stylus ||
            event.kind == PointerDeviceKind.invertedStylus
        ? (event.pressureMax > event.pressureMin
              ? (event.pressure - event.pressureMin) /
                    (event.pressureMax - event.pressureMin)
              : 1.0)
        : 1.0;
    return annotation.Sample(
      p.dx.clamp(0, widget.document.width.toDouble()),
      p.dy.clamp(0, widget.document.height.toDouble()),
      pressure.clamp(0, 1),
    );
  }

  void _move(PointerEvent event) {
    _observePen(event);
    if (event.pointer != _pointer) return;
    final sample = _sample(event);
    widget.onCursor(Offset(sample.x, sample.y));
    if (_erasing) {
      for (final stroke in widget.strokes) {
        if (annotation.hitsStroke(stroke, sample.x, sample.y)) {
          _erased.add(stroke.id);
        }
      }
    } else if (_stroke case final stroke?) {
      final last = stroke.points.last;
      if (stroke.points.length < 10000 &&
          (last.x != sample.x ||
              last.y != sample.y ||
              last.pressure != sample.pressure)) {
        _stroke = annotation.Stroke(
          id: stroke.id,
          tool: stroke.tool,
          color: stroke.color,
          width: stroke.width,
          points: [...stroke.points, sample],
        );
      }
      if (event.timeStamp - _lastPreview >= const Duration(milliseconds: 16) ||
          _previewIndex == 0) {
        final current = _stroke!;
        if (_previewIndex < current.points.length) {
          widget.onPreview(
            annotation.Stroke(
              id: current.id,
              tool: current.tool,
              color: current.color,
              width: current.width,
              points: current.points.skip(_previewIndex),
            ),
          );
          _previewIndex = current.points.length;
        }
        _lastPreview = event.timeStamp;
      }
    }
    setState(() {});
  }

  Future<void> _up(PointerUpEvent event) async {
    _observePen(event);
    _touches.remove(event.pointer);
    if (event.pointer != _pointer) return;
    _move(event);
    final stroke = _stroke;
    final erased = Set<String>.of(_erased);
    setState(() {
      _pointer = null;
      _pointerKind = null;
      _stroke = null;
      _erased.clear();
      if (stroke != null) _saving.add(stroke);
    });
    widget.onCursor(null);
    try {
      if (stroke != null) await widget.onStroke(stroke);
      if (erased.isNotEmpty) await widget.onErase(erased);
    } catch (error) {
      widget.onError(error);
    } finally {
      if (stroke != null) widget.onCancelPreview(stroke.id);
      if (mounted) setState(() => _saving.remove(stroke));
    }
  }

  void _cancel(PointerCancelEvent event) {
    _touches.remove(event.pointer);
    if (event.pointer != _pointer) return;
    _cancelActive();
  }

  void _cancelActive() {
    if (_stroke case final stroke?) widget.onCancelPreview(stroke.id);
    widget.onCursor(null);
    setState(() {
      _pointer = null;
      _pointerKind = null;
      _stroke = null;
      _erased.clear();
    });
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final size = constraints.biggest;
      if (_viewport != size) {
        _viewport = size;
        _fit();
      }
      final known = widget.strokes.map((s) => s.id).toSet();
      return Stack(
        children: [
          Positioned.fill(
            child: ClipRect(
              child: MouseRegion(
                cursor: widget.tool == EditorTool.pan
                    ? SystemMouseCursors.grab
                    : SystemMouseCursors.precise,
                onExit: (_) => widget.onCursor(null),
                child: Listener(
                  key: const ValueKey('annotation-surface'),
                  onPointerDown: _down,
                  onPointerMove: _move,
                  onPointerUp: _up,
                  onPointerCancel: _cancel,
                  onPointerSignal: _scroll,
                  onPointerPanZoomStart: (event) {
                    if (widget.tool != EditorTool.pan && _pointer == null) {
                      _trackpadStart = (
                        matrix: _transform.value.clone(),
                        focal: event.localPosition,
                      );
                    }
                  },
                  onPointerPanZoomUpdate: (event) {
                    if (_trackpadStart case final start?
                        when widget.tool != EditorTool.pan &&
                            _pointer == null) {
                      _navigate(
                        start.matrix,
                        start.focal,
                        event.localPan,
                        event.scale,
                      );
                    }
                  },
                  onPointerPanZoomEnd: (_) => _trackpadStart = null,
                  onPointerHover: (event) {
                    _observePen(event);
                    widget.onCursor(_position(event));
                  },
                  child: InteractiveViewer(
                    transformationController: _transform,
                    constrained: false,
                    alignment: Alignment.topLeft,
                    boundaryMargin: const EdgeInsets.all(10000),
                    minScale: 0.02,
                    maxScale: 16,
                    panEnabled: widget.tool == EditorTool.pan,
                    scaleEnabled: widget.tool == EditorTool.pan,
                    child: SizedBox(
                      width: widget.document.width.toDouble(),
                      height: widget.document.height.toDouble(),
                      child: CustomPaint(
                        foregroundPainter: StrokePainter(
                          strokes: [
                            ...widget.strokes.where(
                              (s) => !_erased.contains(s.id),
                            ),
                            ..._saving.where((s) => !known.contains(s.id)),
                            ...widget.previews,
                            ?_stroke,
                          ],
                          cursors: widget.cursors,
                          scale: _transform.value.getMaxScaleOnAxis(),
                        ),
                        child: Image.memory(
                          widget.image,
                          fit: BoxFit.fill,
                          gaplessPlayback: true,
                          frameBuilder: (context, child, frame, synchronous) {
                            if (widget.onImageReady != null &&
                                (synchronous || frame != null)) {
                              WidgetsBinding.instance.addPostFrameCallback((_) {
                                if (mounted) widget.onImageReady?.call();
                              });
                            }
                            return child;
                          },
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            right: 16,
            bottom: 16,
            child: Material(
              color: const Color(0xe6353535),
              borderRadius: BorderRadius.circular(8),
              child: IconButton(
                tooltip: 'Fit image',
                onPressed: _fit,
                icon: const Icon(Icons.fit_screen),
              ),
            ),
          ),
        ],
      );
    },
  );
}

class StrokePainter extends CustomPainter {
  const StrokePainter({
    required this.strokes,
    this.cursors = const [],
    this.scale = 1,
  });
  final List<annotation.Stroke> strokes;
  final List<Offset> cursors;
  final double scale;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    for (final stroke in strokes) {
      final path = Path();
      for (final polygon in annotation.outline(stroke)) {
        path.addPolygon(polygon.map((v) => Offset(v.x, v.y)).toList(), true);
      }
      // Fill the union once: overlaps in a highlighter must not become darker.
      canvas.drawPath(
        path,
        Paint()
          ..color = Color(
            0xff000000 | int.parse(stroke.color.substring(1, 7), radix: 16),
          ).withValues(alpha: annotation.strokeOpacity(stroke)),
      );
    }
    for (final cursor in cursors) {
      canvas.drawCircle(
        cursor,
        7 / scale,
        Paint()
          ..color = const Color(0xffab8ed5)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2 / scale,
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(StrokePainter oldDelegate) => true;
}
