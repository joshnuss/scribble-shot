import 'package:material_ui/material_ui.dart';

/// Chooses an opaque editor color, returning lowercase #rrggbbff on Apply.
/// Cancel, back, and dismissal return null. [recent] retains caller order;
/// this dialog neither tracks usage nor updates the caller's history.
Future<String?> showEditorColorPicker(
  BuildContext context, {
  required String current,
  required List<String> recent,
}) => showDialog<String>(
  context: context,
  builder: (_) => _EditorColorPicker(current: current, recent: recent),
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
  const _EditorColorPicker({required this.current, required this.recent});

  final String current;
  final List<String> recent;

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
        const Text('Colors you apply will appear here.')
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
      Semantics(
        label: 'Selected color ${_rgbHex(_color)}',
        child: Container(
          width: double.infinity,
          height: 64,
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
      const SizedBox(height: 16),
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
          errorText: _invalidHex ? 'Enter 6 or 8 hex digits.' : null,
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
        },
      ),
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
            const SizedBox(height: 20),
            Flexible(
              child: SingleChildScrollView(
                child: LayoutBuilder(
                  builder: (context, constraints) => constraints.maxWidth >= 600
                      ? Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(flex: 6, child: _palette(context)),
                            const SizedBox(width: 24),
                            Expanded(flex: 5, child: _custom(context)),
                          ],
                        )
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _palette(context),
                            const SizedBox(height: 24),
                            _custom(context),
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
                  child: const Text('Cancel'),
                ),
                FilledButton(
                  onPressed: _invalidHex
                      ? null
                      : () => Navigator.of(context).pop('${_rgbHex(_color)}ff'),
                  child: const Text('Apply'),
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}
