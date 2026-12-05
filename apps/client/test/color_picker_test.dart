import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:scribbleshot/color_picker.dart';

// material_ui's Tooltip is distinct from Flutter Material's Tooltip, which
// the built-in byTooltip finder targets.
Finder tooltip(String label, {bool prefix = false}) => find.byWidgetPredicate(
  (widget) =>
      widget is Tooltip &&
      (prefix
          ? (widget.message?.startsWith(label) ?? false)
          : widget.message == label),
);

void main() {
  Future<void> open(
    WidgetTester tester, {
    String current = '#e95656ff',
    List<String> recent = const [],
    required ValueChanged<String?> onResult,
    Size size = const Size(1080, 720),
    double textScale = 1,
  }) async {
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      RepaintBoundary(
        key: const ValueKey('capture'),
        child: MaterialApp(
          theme: ThemeData(
            brightness: Brightness.dark,
            colorScheme: const ColorScheme.dark(
              primary: Color(0xffb49ad8),
              secondary: Color(0xff81bd59),
              surface: Color(0xff353535),
              onSurface: Color(0xffeeeeee),
            ),
            scaffoldBackgroundColor: const Color(0xff202020),
            filledButtonTheme: FilledButtonThemeData(
              style: FilledButton.styleFrom(
                backgroundColor: const Color(0xff81bd59),
                foregroundColor: const Color(0xff15200e),
              ),
            ),
          ),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(textScale)),
            child: child!,
          ),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () async => onResult(
                  await showEditorColorPicker(
                    context,
                    current: current,
                    recent: recent,
                  ),
                ),
                child: const Text('Open picker'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open picker'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  }

  testWidgets(
    'shows 42 presets, separate recents, preview and labeled sliders',
    (tester) async {
      final semantics = tester.ensureSemantics();
      await open(tester, recent: ['#123456ff', '#b49ad8ff'], onResult: (_) {});
      expect(tooltip('Preset #', prefix: true), findsNWidgets(42));
      expect(find.text('Recent colors'), findsOneWidget);
      expect(tooltip('Recent #', prefix: true), findsNWidgets(2));
      expect(find.text('#E95656'), findsOneWidget);
      expect(find.bySemanticsLabel('Hue'), findsOneWidget);
      expect(find.bySemanticsLabel('Saturation'), findsOneWidget);
      expect(find.bySemanticsLabel('Brightness'), findsOneWidget);
      expect(find.text('Apply').hitTestable(), findsOneWidget);
      expect(find.text('Cancel').hitTestable(), findsOneWidget);
      semantics.dispose();

      // Optional visual inspection without committing machine-specific goldens:
      // flutter test --dart-define=COLOR_PICKER_CAPTURE=/absolute/path.png ...
      const capture = String.fromEnvironment('COLOR_PICKER_CAPTURE');
      if (capture.isNotEmpty) {
        final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byKey(const ValueKey('capture')),
        );
        await tester.runAsync(() async {
          final image = await boundary.toImage(pixelRatio: 2);
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          await File(capture).writeAsBytes(bytes!.buffer.asUint8List());
          image.dispose();
        });
      }
    },
  );

  testWidgets(
    'Cancel discards selection and Apply returns opaque current color',
    (tester) async {
      final results = <String?>[];
      await open(tester, onResult: results.add);
      await tester.tap(tooltip('Preset #2563eb'));
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(results, [null]);
      await tester.tap(find.text('Open picker'));
      await tester.pumpAndSettle();
      expect(find.text('#E95656'), findsOneWidget);
      await tester.tap(find.text('Apply'));
      await tester.pumpAndSettle();
      expect(results, [null, '#e95656ff']);
    },
  );

  testWidgets('barrier dismissal returns null', (tester) async {
    final results = <String?>[];
    await open(tester, onResult: results.add);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(results, [null]);
  });

  for (final entry in {
    '#12AbEF': '#12abefff',
    'A1b2C300': '#a1b2c3ff',
  }.entries) {
    testWidgets('custom hex ${entry.key} normalizes on Apply', (tester) async {
      final results = <String?>[];
      await open(tester, onResult: results.add);
      await tester.enterText(find.byType(TextField), entry.key);
      await tester.pump();
      expect(
        find.text(entry.value.substring(0, 7).toUpperCase()),
        findsOneWidget,
      );
      expect(results, isEmpty);
      await tester.tap(find.text('Apply'));
      await tester.pumpAndSettle();
      expect(results, [entry.value]);
    });
  }

  testWidgets('invalid hex disables Apply and a preset restores validity', (
    tester,
  ) async {
    final results = <String?>[];
    await open(tester, onResult: results.add);
    await tester.enterText(find.byType(TextField), '#nope');
    await tester.pump();
    expect(find.text('Enter 6 or 8 hex digits.'), findsOneWidget);
    expect(
      tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
      isNull,
    );
    await tester.tap(find.text('Apply'));
    expect(results, isEmpty);
    await tester.tap(tooltip('Preset #2563eb'));
    await tester.pump();
    expect(find.text('Enter 6 or 8 hex digits.'), findsNothing);
    await tester.tap(find.text('Apply'));
    await tester.pumpAndSettle();
    expect(results, ['#2563ebff']);
  });

  testWidgets(
    'recent colors retain caller order, deduplicate and can be applied',
    (tester) async {
      final results = <String?>[];
      final recent = ['#123456ff', '#abcdefff', '#123456ff', 'invalid'];
      await open(tester, recent: recent, onResult: results.add);
      final labels = tester
          .widgetList<Tooltip>(tooltip('Recent #', prefix: true))
          .map((tooltip) => tooltip.message);
      expect(labels, ['Recent #123456', 'Recent #abcdef']);
      await tester.tap(tooltip('Recent #abcdef'));
      await tester.pump();
      expect(find.text('#ABCDEF'), findsOneWidget);
      expect(results, isEmpty);
      await tester.tap(find.text('Apply'));
      await tester.pumpAndSettle();
      expect(results, ['#abcdefff']);
      expect(recent, ['#123456ff', '#abcdefff', '#123456ff', 'invalid']);
    },
  );

  testWidgets('sliders change preview and synchronize editable hex', (
    tester,
  ) async {
    final results = <String?>[];
    await open(tester, current: '#ff0000ff', onResult: results.add);
    final slider = find.byType(Slider).first;
    await tester.tapAt(tester.getCenter(slider));
    await tester.pumpAndSettle();
    final hex = tester
        .widget<TextField>(find.byType(TextField))
        .controller!
        .text;
    expect(hex, isNot('#ff0000'));
    expect(find.text(hex.toUpperCase()), findsOneWidget);
    await tester.tap(find.text('Apply'));
    await tester.pumpAndSettle();
    expect(results, ['${hex}ff']);
  });

  for (final size in [const Size(1024, 600), const Size(360, 640)]) {
    testWidgets('controls scroll into reach at $size with enlarged text', (
      tester,
    ) async {
      final results = <String?>[];
      await open(tester, size: size, textScale: 1.5, onResult: results.add);
      expect(find.text('Apply').hitTestable(), findsOneWidget);
      await tester.ensureVisible(find.byType(TextField));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '#13579b');
      await tester.pump();
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('Apply'));
      await tester.pumpAndSettle();
      expect(results, ['#13579bff']);
    });
  }
}
