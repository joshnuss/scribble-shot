import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

/// Edits the active color immediately, emitting lowercase opaque #rrggbbff.
/// Closing, back, and dismissal keep the last selection; opening emits nothing.
/// [recent] retains caller order; this dialog does not update caller history.
Future<void> showEditorColorPicker(
  BuildContext context, {
  required String current,
  required List<String> recent,
  required ValueChanged<String> onChanged,
}) => showDialog<void>(
  context: context,
  builder: (_) => _EditorColorPicker(
    current: current,
    recent: recent,
    onChanged: onChanged,
  ),
);

Color? _parseColor(String input) {
  final hex = input.trim().replaceFirst(RegExp(r'^#'), '');
  if (!RegExp(r'^(?:[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$').hasMatch(hex)) {
    return null;
  }
  return Color(0xff000000 | int.parse(hex.substring(0, 6), radix: 16));
}

String _rgbHex(Color color) =>
    '#${(color.toARGB32() & 0xffffff).toRadixString(16).padLeft(6, '0')}';

class _EditorColorPicker extends StatefulWidget {
  const _EditorColorPicker({
    required this.current,
    required this.recent,
    required this.onChanged,
  });

  final String current;
  final List<String> recent;
  final ValueChanged<String> onChanged;

  @override
  State<_EditorColorPicker> createState() => _EditorColorPickerState();
}

class _EditorColorPickerState extends State<_EditorColorPicker> {
  static const _presets = [
    '#ffffff',
    '#d1d5db',
    '#9ca3af',
    '#6b7280',
    '#353535',
    '#000000',
    '#fecaca',
    '#f87171',
    '#e95656',
    '#dc2626',
    '#991b1b',
    '#7f1d1d',
    '#fed7aa',
    '#fb923c',
    '#ea580c',
    '#facc15',
    '#fef08a',
    '#a16207',
    '#d9f99d',
    '#a3e635',
    '#81bd59',
    '#16a34a',
    '#166534',
    '#064e3b',
    '#99f6e4',
    '#2dd4bf',
    '#0d9488',
    '#67e8f9',
    '#06b6d4',
    '#0e7490',
    '#bfdbfe',
    '#60a5fa',
    '#2563eb',
    '#1e3a8a',
    '#c4b5fd',
    '#8b5cf6',
    '#b49ad8',
    '#7e22ce',
    '#f0abfc',
    '#d946ef',
    '#f9a8d4',
    '#db2777',
  ];

  late Color _color;
  late HSVColor _hsv;
  late final TextEditingController _hex;
  late final List<Color> _recent;
  bool _invalidHex = false;
  bool _advanced = false;
  bool _wheelActive = false;
  Offset? _wheelPosition;

  @override
  void initState() {
    super.initState();
    _color = _parseColor(widget.current) ?? const Color(0xffe95656);
    _hsv = HSVColor.fromColor(_color);
    _hex = TextEditingController(text: _rgbHex(_color));
    final seen = <int>{};
    _recent = widget.recent
        .map(_parseColor)
        .whereType<Color>()
        .where((color) => seen.add(color.toARGB32()))
        .toList();
  }

  @override
  void dispose() {
    _hex.dispose();
    super.dispose();
  }

  void _select(Color color) {
    setState(() {
      _color = color;
      _hsv = HSVColor.fromColor(color);
      _invalidHex = false;
      _hex.text = _rgbHex(color);
    });
    widget.onChanged('${_rgbHex(_color)}ff');
  }

  void _adjust(HSVColor hsv) {
    setState(() {
      // Preserve hue when saturation/value is zero, so the next adjustment
      // still uses the hue chosen by the user.
      _hsv = hsv;
      _color = hsv.toColor();
      _invalidHex = false;
      _hex.text = _rgbHex(_color);
    });
    widget.onChanged('${_rgbHex(_color)}ff');
  }

  Widget _swatch(Color color, String section) {
    final hex = _rgbHex(color);
    final selected = color.toARGB32() == _color.toARGB32();
    final foreground = color.computeLuminance() > 0.179
        ? Colors.black
        : Colors.white;
    return Semantics(
      label: '$section $hex',
      button: true,
      selected: selected,
      child: Tooltip(
        message: '$section $hex',
        excludeFromSemantics: true,
        child: SizedBox(
          width: 54,
          height: 54,
          child: Padding(
            padding: const EdgeInsets.all(3),
            child: Material(
              color: color,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(8),
                side: BorderSide(
                  color: selected ? foreground : Colors.white24,
                  width: selected ? 2 : 1,
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: () => _select(color),
                child: selected
                    ? Icon(Icons.check, color: foreground, size: 22)
                    : const SizedBox.expand(),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _palette(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text('Preset colors', style: Theme.of(context).textTheme.titleSmall),
      const SizedBox(height: 8),
      Wrap(
        children: [
          for (final hex in _presets) _swatch(_parseColor(hex)!, 'Preset'),
        ],
      ),
      const SizedBox(height: 16),
      Text('Recent colors', style: Theme.of(context).textTheme.titleSmall),
      const SizedBox(height: 8),
      if (_recent.isEmpty)
        const Text('Colors you use will appear here next time.')
      else
        Wrap(children: [for (final color in _recent) _swatch(color, 'Recent')]),
    ],
  );

  Widget _slider(
    String label,
    double value,
    double max,
    String unit,
    ValueChanged<double> onChanged,
  ) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text('$label · ${value.round()}$unit'),
      Semantics(
        label: label,
        child: Slider(
          value: value,
          max: max,
          label: '${value.round()}$unit',
          semanticFormatterCallback: (value) => '${value.round()}$unit',
          onChanged: onChanged,
        ),
      ),
    ],
  );

  Widget _custom(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text('Custom color', style: Theme.of(context).textTheme.titleSmall),
      const SizedBox(height: 8),
      Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 300),
          child: AspectRatio(
            aspectRatio: 1,
            child: LayoutBuilder(
              builder: (context, constraints) {
                final center = Offset(
                  constraints.maxWidth / 2,
                  constraints.maxHeight / 2,
                );
                final radius = constraints.maxWidth / 2 - 12;
                void select(Offset position, {bool starting = false}) {
                  final delta = position - center;
                  if (starting) {
                    _wheelActive = delta.distance <= radius;
                    _wheelPosition = null;
                  }
                  // Pan start may repeat down; emit once, then on each move.
                  if (!_wheelActive || _wheelPosition == position) return;
                  _wheelPosition = position;
                  final hue = delta.distance == 0
                      ? _hsv.hue
                      : (math.atan2(delta.dy, delta.dx) * 180 / math.pi + 360) %
                            360;
                  _adjust(
                    _hsv
                        .withHue(hue)
                        .withSaturation((delta.distance / radius).clamp(0, 1)),
                  );
                }

                return Semantics(
                  label: 'Color wheel',
                  value:
                      'Hue ${_hsv.hue.round()} degrees, saturation ${(_hsv.saturation * 100).round()} percent',
                  hint: 'Drag to choose hue and saturation. Advanced has accessible sliders.',
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onPanDown: (details) =>
                        select(details.localPosition, starting: true),
                    onPanStart: (details) => select(details.localPosition),
                    onPanUpdate: (details) => select(details.localPosition),
                    child: CustomPaint(painter: _ColorWheelPainter(_hsv)),
                  ),
                );
              },
            ),
          ),
        ),
      ),
      const SizedBox(height: 8),
      const Text('Brightness'),
      Semantics(
        label: 'Wheel brightness',
        child: Slider(
          value: _hsv.value,
          semanticFormatterCallback: (value) => '${(value * 100).round()}%',
          onChanged: (value) => _adjust(_hsv.withValue(value)),
        ),
      ),
      Semantics(
        label: 'Selected color ${_rgbHex(_color)}',
        child: Container(
          width: double.infinity,
          constraints: const BoxConstraints(minHeight: 48),
          padding: const EdgeInsets.all(8),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: _color,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: Colors.white24),
          ),
          child: Text(
            _rgbHex(_color).toUpperCase(),
            style: TextStyle(
              fontWeight: FontWeight.bold,
              color: _color.computeLuminance() > 0.179
                  ? Colors.black
                  : Colors.white,
            ),
          ),
        ),
      ),
      const SizedBox(height: 8),
      TextButton.icon(
        onPressed: () => setState(() => _advanced = !_advanced),
        icon: Icon(_advanced ? Icons.expand_less : Icons.expand_more),
        label: Text(_advanced ? 'Hide advanced' : 'Advanced'),
      ),
      if (_advanced) ...[
        _slider('Hue', _hsv.hue, 360, '°', (v) => _adjust(_hsv.withHue(v))),
        _slider(
          'Saturation',
          _hsv.saturation * 100,
          100,
          '%',
          (v) => _adjust(_hsv.withSaturation(v / 100)),
        ),
        _slider(
          'Brightness',
          _hsv.value * 100,
          100,
          '%',
          (v) => _adjust(_hsv.withValue(v / 100)),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _hex,
          autocorrect: false,
          enableSuggestions: false,
          decoration: InputDecoration(
            labelText: 'Hex color',
            hintText: '#rrggbb',
            helperText: 'RGB hex · always opaque',
            helperMaxLines: 3,
            errorText: _invalidHex ? 'Enter 6 or 8 hex digits.' : null,
            errorMaxLines: 3,
            border: const OutlineInputBorder(),
          ),
          onChanged: (text) {
            final color = _parseColor(text);
            setState(() {
              _invalidHex = color == null;
              if (color != null) {
                _color = color;
                _hsv = HSVColor.fromColor(color);
              }
            });
            if (color != null) widget.onChanged('${_rgbHex(color)}ff');
          },
        ),
      ],
    ],
  );

  @override
  Widget build(BuildContext context) => Dialog(
    insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 760),
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Semantics(
              namesRoute: true,
              header: true,
              child: Text(
                'Choose color',
                style: Theme.of(context).textTheme.titleLarge,
              ),
            ),
            const SizedBox(height: 16),
            Flexible(
              child: SingleChildScrollView(
                child: LayoutBuilder(
                  builder: (context, constraints) =>
                      constraints.maxWidth >= 600 &&
                          MediaQuery.textScalerOf(context).scale(16) <= 24
                      ? Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(flex: 5, child: _custom(context)),
                            const SizedBox(width: 24),
                            Expanded(flex: 6, child: _palette(context)),
                          ],
                        )
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _custom(context),
                            const SizedBox(height: 24),
                            _palette(context),
                          ],
                        ),
                ),
              ),
            ),
            const SizedBox(height: 16),
            OverflowBar(
              alignment: MainAxisAlignment.end,
              spacing: 8,
              children: [
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('Close'),
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}

class _ColorWheelPainter extends CustomPainter {
  const _ColorWheelPainter(this.hsv);

  final HSVColor hsv;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = size.shortestSide / 2 - 12;
    final bounds = Rect.fromCircle(center: center, radius: radius);
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..shader = const SweepGradient(
          colors: [
            Color(0xffff0000),
            Color(0xffffff00),
            Color(0xff00ff00),
            Color(0xff00ffff),
            Color(0xff0000ff),
            Color(0xffff00ff),
            Color(0xffff0000),
          ],
        ).createShader(bounds),
    );
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..shader = const RadialGradient(
          colors: [Color(0xffffffff), Color(0x00ffffff)],
        ).createShader(bounds),
    );
    canvas.drawCircle(
      center,
      radius,
      Paint()..color = Colors.black.withValues(alpha: 1 - hsv.value),
    );
    final angle = hsv.hue * math.pi / 180;
    final marker =
        center +
        Offset(math.cos(angle), math.sin(angle)) * radius * hsv.saturation;
    canvas.drawCircle(marker, 9, Paint()..color = Colors.black);
    canvas.drawCircle(marker, 7, Paint()..color = Colors.white);
    canvas.drawCircle(marker, 5, Paint()..color = hsv.toColor());
  }

  @override
  bool shouldRepaint(_ColorWheelPainter oldDelegate) => oldDelegate.hsv != hsv;
}
