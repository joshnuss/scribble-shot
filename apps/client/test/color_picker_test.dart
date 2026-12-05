import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:scribbleshot/color_picker.dart';

// material_ui's Tooltip is distinct from Flutter Material's Tooltip.
Finder tooltip(String label, {bool prefix = false}) => find.byWidgetPredicate(
  (widget) =>
      widget is Tooltip &&
      (prefix
          ? (widget.message?.startsWith(label) ?? false)
          : widget.message == label),
);

Future<void> capture(WidgetTester tester, String name) async {
  // Optional rendered evidence, not machine-specific committed goldens:
  // flutter test --dart-define=COLOR_PICKER_CAPTURE_DIR=/absolute/directory ...
  const directory = String.fromEnvironment('COLOR_PICKER_CAPTURE_DIR');
  if (directory.isEmpty) return;
  await tester.pumpAndSettle();
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(const ValueKey('capture')),
  );
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 2);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    await File('$directory/wheel-$name.png')
        .writeAsBytes(bytes!.buffer.asUint8List());
    image.dispose();
  });
}

void main() {
  setUpAll(() async {
    // For review captures, use a real font rather than flutter_test's Ahem.
    const font = String.fromEnvironment('COLOR_PICKER_FONT');
    if (font.isNotEmpty) {
      final loader = FontLoader('Roboto')
        ..addFont(
          File(font).readAsBytes().then((bytes) => ByteData.sublistView(bytes)),
        );
      await loader.load();
      await (FontLoader(
        'MaterialIcons',
      )..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load();
    }
  });

  Future<void> open(
    WidgetTester tester, {
    String current = '#e95656ff',
    List<String> recent = const [],
    required ValueChanged<String> onChanged,
    VoidCallback? onClosed,
    Size size = const Size(1080, 800),
    double textScale = 1,
  }) async {
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      RepaintBoundary(
        key: const ValueKey('capture'),
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(
            brightness: Brightness.dark,
            colorScheme: const ColorScheme.dark(
              primary: Color(0xffb49ad8),
              secondary: Color(0xff81bd59),
              surface: Color(0xff353535),
              onSurface: Color(0xffeeeeee),
            ),
            scaffoldBackgroundColor: const Color(0xff202020),
          ),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(textScale)),
            child: child!,
          ),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () async {
                  await showEditorColorPicker(
                    context,
                    current: current,
                    recent: recent,
                    onChanged: onChanged,
                  );
                  onClosed?.call();
                },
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

  Future<void> advanced(WidgetTester tester) async {
    await tester.ensureVisible(find.text('Advanced'));
    await tester.tap(find.text('Advanced'));
    await tester.pumpAndSettle();
    await Scrollable.ensureVisible(
      tester.element(find.byType(TextField)),
      alignment: 0.5,
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'wheel is primary, 42 presets and recents remain, advanced hidden',
    (tester) async {
      final changes = <String>[];
      await open(
        tester,
        recent: ['#123456ff', '#b49ad8ff'],
        onChanged: changes.add,
      );
      expect(tooltip('Preset #', prefix: true), findsNWidgets(42));
      expect(tooltip('Recent #', prefix: true), findsNWidgets(2));
      expect(
        find.bySemanticsLabel('Color wheel').hitTestable(),
        findsOneWidget,
      );
      expect(find.text('#E95656'), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
      expect(find.byType(Slider), findsOneWidget); // Visual brightness only.
      expect(find.text('Advanced'), findsOneWidget);
      expect(find.text('Apply'), findsNothing);
      expect(find.text('Cancel'), findsNothing);
      expect(find.text('Close').hitTestable(), findsOneWidget);
      expect(changes, isEmpty);
      await capture(tester, 'desktop');
    },
  );

  testWidgets('preset emits immediately; closing does not emit or roll back', (
    tester,
  ) async {
    final changes = <String>[];
    var closed = false;
    await open(tester, onChanged: changes.add, onClosed: () => closed = true);
    await tester.tap(tooltip('Preset #2563eb'));
    await tester.pump();
    expect(changes, ['#2563ebff']);
    expect(find.text('#2563EB'), findsOneWidget);
    expect(closed, isFalse);
    await capture(tester, 'desktop-selected');
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(changes, ['#2563ebff']);
    expect(closed, isTrue);
  });

  for (final back in [false, true]) {
    testWidgets('${back ? 'back' : 'barrier'} dismissal keeps live selection', (
      tester,
    ) async {
      final changes = <String>[];
      var closed = false;
      await open(tester, onChanged: changes.add, onClosed: () => closed = true);
      await tester.tap(tooltip('Preset #81bd59'));
      await tester.pump();
      if (back) {
        await tester.binding.handlePopRoute();
      } else {
        await tester.tapAt(const Offset(5, 5));
      }
      await tester.pumpAndSettle();
      expect(changes, ['#81bd59ff']);
      expect(closed, isTrue);
    });
  }

  testWidgets('cardinal, center and asymmetric wheel points emit correct RGB', (
    tester,
  ) async {
    final changes = <String>[];
    await open(tester, current: '#ff0000ff', onChanged: changes.add);
    final wheel = find.bySemanticsLabel('Color wheel');
    final center = tester.getCenter(wheel);
    final radius = tester.getSize(wheel).width / 2 - 12;
    // Hue is clockwise from red at the right; distance is saturation.
    // Asymmetric points catch swapped axes and reversed angles.
    final points = <Offset, String>{
      const Offset(0.8, 0): '#ff3333ff',
      const Offset(0, 0.8): '#99ff33ff',
      const Offset(-0.8, 0): '#33ffffff',
      const Offset(0, -0.8): '#9933ffff',
      const Offset(0.3, 0.4): '#fff080ff',
      const Offset(-0.3, -0.4): '#808effff',
      Offset.zero: '#ffffffff',
    };
    // Check the actual rendered colors too, not just the gesture math. Samples
    // avoid the selection marker, and allow rasterization/rounding differences.
    final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(const ValueKey('capture')),
    );
    await tester.runAsync(() async {
      final image = await boundary.toImage(pixelRatio: 2);
      final bytes = (await image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      ))!;
      for (final point in points.entries) {
        final position = (center + point.key * radius) * 2;
        final offset =
            (position.dy.floor() * image.width + position.dx.floor()) * 4;
        for (var channel = 0; channel < 3; channel++) {
          final expected = int.parse(
            point.value.substring(1 + channel * 2, 3 + channel * 2),
            radix: 16,
          );
          expect(
            bytes.getUint8(offset + channel),
            closeTo(expected, 3),
            reason: 'Painted wheel at ${point.key}, channel $channel',
          );
        }
      }
      image.dispose();
    });
    for (final point in points.entries) {
      final before = changes.length;
      await tester.tapAt(center + point.key * radius);
      await tester.pump();
      expect(changes.length, before + 1);
      expect(changes.last, point.value, reason: 'Wheel point ${point.key}');
      expect(
        find.text(point.value.substring(0, 7).toUpperCase()),
        findsOneWidget,
      );
    }
  });

  testWidgets('wheel drag emits while held and clamps outside the circle', (
    tester,
  ) async {
    final changes = <String>[];
    await open(tester, current: '#ff0000ff', onChanged: changes.add);
    final wheel = find.bySemanticsLabel('Color wheel');
    final center = tester.getCenter(wheel);
    final radius = tester.getSize(wheel).width / 2 - 12;
    final gesture = await tester.startGesture(center);
    await tester.pump();
    expect(changes.last, '#ffffffff');
    await gesture.moveTo(center + Offset(radius * 0.8, 0));
    await tester.pump();
    expect(changes.last, '#ff3333ff');
    // Verify successive moves before releasing.
    await gesture.moveTo(center + Offset(0, radius * 0.8));
    await tester.pump();
    expect(changes.last, '#99ff33ff');
    final before = changes.length;
    await gesture.moveTo(center + Offset(-radius * 0.8, 0));
    await tester.pump();
    expect(changes.length, greaterThan(before));
    expect(changes.last, '#33ffffff');
    await gesture.moveTo(center + Offset(0, -radius - 20));
    await tester.pump();
    expect(changes.last, '#8000ffff');
    await gesture.up();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('square corners do not select a wheel color', (tester) async {
    final changes = <String>[];
    await open(tester, onChanged: changes.add);
    await tester.tapAt(
      tester.getTopLeft(find.bySemanticsLabel('Color wheel')) +
          const Offset(2, 2),
    );
    expect(changes, isEmpty);
  });

  for (final entry in {
    '#12AbEF': '#12abefff',
    'A1b2C300': '#a1b2c3ff',
  }.entries) {
    testWidgets(
      'advanced hex ${entry.key} immediately emits opaque lowercase',
      (tester) async {
        final changes = <String>[];
        await open(tester, onChanged: changes.add);
        await advanced(tester);
        await tester.enterText(find.byType(TextField), entry.key);
        await tester.pump();
        expect(changes, [entry.value]);
        expect(
          find.text(entry.value.substring(0, 7).toUpperCase()),
          findsOneWidget,
        );
      },
    );
  }

  testWidgets(
    'invalid advanced input emits nothing; preset restores validity',
    (tester) async {
      final changes = <String>[];
      await open(tester, onChanged: changes.add);
      await advanced(tester);
      for (final input in ['', '#nope', '#12345', '1234567', '#123456789']) {
        await tester.enterText(find.byType(TextField), input);
        await tester.pump();
        expect(find.text('Enter 6 or 8 hex digits.'), findsOneWidget);
        expect(changes, isEmpty);
        expect(find.text('#E95656'), findsOneWidget);
      }
      await capture(tester, 'advanced-invalid');
      await tester.ensureVisible(tooltip('Preset #2563eb'));
      await tester.tap(tooltip('Preset #2563eb'));
      await tester.pumpAndSettle();
      expect(find.text('Enter 6 or 8 hex digits.'), findsNothing);
      expect(changes, ['#2563ebff']);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        '#2563eb',
      );
    },
  );

  testWidgets(
    'recents preserve order, deduplicate, normalize and select live',
    (tester) async {
      final changes = <String>[];
      final recent = ['#123456ff', '#ABCDEF00', '#12345600', 'invalid'];
      await open(tester, recent: recent, onChanged: changes.add);
      final labels = tester
          .widgetList<Tooltip>(tooltip('Recent #', prefix: true))
          .map((tooltip) => tooltip.message);
      expect(labels, ['Recent #123456', 'Recent #abcdef']);
      await tester.tap(tooltip('Recent #abcdef'));
      await tester.pump();
      expect(find.text('#ABCDEF'), findsOneWidget);
      expect(changes, ['#abcdefff']);
      expect(recent, ['#123456ff', '#ABCDEF00', '#12345600', 'invalid']);
    },
  );

  testWidgets('advanced HSV sliders emit and synchronize hex', (tester) async {
    final changes = <String>[];
    await open(tester, current: '#ff0000ff', onChanged: changes.add);
    await advanced(tester);
    for (final label in ['Hue', 'Saturation', 'Brightness']) {
      final slider = find.descendant(
        of: find.bySemanticsLabel(label),
        matching: find.byType(Slider),
      );
      await tester.ensureVisible(slider);
      await tester.tapAt(tester.getCenter(slider));
      await tester.pumpAndSettle();
      final hex = tester
          .widget<TextField>(find.byType(TextField))
          .controller!
          .text;
      expect(changes.last, '${hex}ff');
      expect(
        find.byWidgetPredicate(
          (widget) => widget is Text && widget.data == hex.toUpperCase(),
        ),
        findsOneWidget,
      );
    }
    expect(changes.length, 3);
  });

  testWidgets('brightness makes black usable without advanced controls', (
    tester,
  ) async {
    final changes = <String>[];
    await open(tester, current: '#000000ff', onChanged: changes.add);
    final wheel = find.bySemanticsLabel('Color wheel');
    await tester.tapAt(
      tester.getCenter(wheel) + Offset(tester.getSize(wheel).width / 2 - 12, 0),
    );
    await tester.pump();
    expect(changes.last, '#000000ff');
    await tester.tapAt(tester.getCenter(find.byType(Slider)));
    await tester.pump();
    expect(changes.last, '#800000ff');
    expect(find.byType(TextField), findsNothing);
  });

  for (final layout in {
    'tablet': (size: const Size(1024, 600), scale: 1.5),
    'narrow': (size: const Size(360, 640), scale: 1.5),
    'narrow-large-text': (size: const Size(320, 640), scale: 2.0),
  }.entries) {
    testWidgets('${layout.key}: wheel first, all controls reachable', (
      tester,
    ) async {
      final changes = <String>[];
      await open(
        tester,
        size: layout.value.size,
        textScale: layout.value.scale,
        recent: ['#123456ff'],
        onChanged: changes.add,
      );
      expect(
        find.bySemanticsLabel('Color wheel').hitTestable(),
        findsOneWidget,
      );
      expect(find.text('Close').hitTestable(), findsOneWidget);
      await capture(tester, layout.key);
      await tester.tapAt(
        tester.getCenter(find.bySemanticsLabel('Color wheel')),
      );
      await tester.pump();
      expect(changes, ['#e9e9e9ff']);
      await advanced(tester);
      await tester.enterText(find.byType(TextField), '#13579b');
      await tester.pump();
      expect(changes.last, '#13579bff');
      await capture(tester, '${layout.key}-advanced');
      await tester.ensureVisible(tooltip('Preset #db2777'));
      await tester.tap(tooltip('Preset #db2777'));
      await tester.pump();
      expect(changes.last, '#db2777ff');
      await tester.ensureVisible(tooltip('Recent #123456'));
      await tester.tap(tooltip('Recent #123456'));
      await tester.pump();
      expect(changes.last, '#123456ff');
      await capture(tester, '${layout.key}-presets');
      expect(find.text('Close').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      expect(find.text('Choose color'), findsNothing);
    });
  }
}
