import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:scribbleshot/canvas.dart';
import 'package:scribbleshot/editor_preferences.dart';
import 'package:scribbleshot_annotation/annotation.dart' as annotation;

void main() {
  final image = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVQIHWP4z8DwHwAFgAI/ScLttAAAAABJRU5ErkJggg==',
  );
  final doc = annotation.Document(
    id: 'canvas-test',
    title: 'Test image',
    imageSha256: 'a' * 64,
    createdAt: '',
    updatedAt: '',
    width: 200,
    height: 100,
    revision: 0,
    strokes: [],
    canUndo: false,
    canRedo: false,
  );

  testWidgets(
    'drawing accepts mouse and touch but gives an arriving pen priority',
    (tester) async {
      tester.view.reset();
      await tester.binding.setSurfaceSize(const Size(800, 600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final strokes = <annotation.Stroke>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AnnotationCanvas(
              document: doc,
              image: image,
              strokes: const [],
              tool: EditorTool.pen,
              color: '#ff0000ff',
              width: 8,
              onStroke: (s) async => strokes.add(s),
              onErase: (_) async {},
              onPreview: (_) {},
              onCancelPreview: (_) {},
              onCursor: (_) {},
              onError: (e) => fail('$e'),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      // Fit is 3.76×, centered at (24,112). These map to (50,25) and (150,75).
      final mouse = await tester.startGesture(
        const Offset(212, 206),
        kind: PointerDeviceKind.mouse,
      );
      await mouse.moveTo(const Offset(588, 394));
      await mouse.up();
      await tester.pump();
      expect(strokes, hasLength(1));
      expect(strokes.single.points.first.x, closeTo(50, 0.001));
      expect(strokes.single.points.first.y, closeTo(25, 0.001));
      expect(strokes.single.points.last.x, closeTo(150, 0.001));
      expect(strokes.single.points.last.y, closeTo(75, 0.001));
      expect(strokes.single.width, closeTo(8 / 3.76, 0.001));
      final finger = await tester.startGesture(
        const Offset(212, 206),
        pointer: 2,
        kind: PointerDeviceKind.touch,
      );
      await finger.moveTo(const Offset(500, 300));
      await finger.up();
      await tester.pump();
      expect(strokes, hasLength(2));

      final palm = await tester.startGesture(
        const Offset(212, 206),
        pointer: 3,
      );
      await palm.moveTo(const Offset(300, 300));
      final pen = await tester.startGesture(
        const Offset(400, 300),
        pointer: 4,
        kind: PointerDeviceKind.stylus,
      );
      await pen.moveTo(const Offset(588, 394));
      await palm.moveTo(const Offset(500, 300));
      await pen.up(timeStamp: const Duration(seconds: 1));
      await palm.up();
      await tester.pump();
      expect(
        strokes,
        hasLength(3),
        reason: 'The uncommitted touch is replaced by the pen',
      );
      expect(strokes.last.points.first.x, closeTo(100, .001));
      expect(strokes.last.points.last.x, closeTo(150, .001));

      final nearPen = await tester.createGesture(pointer: 5);
      await nearPen.down(
        const Offset(212, 206),
        timeStamp: const Duration(milliseconds: 1499),
      );
      await nearPen.moveTo(const Offset(500, 300));
      await nearPen.up();
      expect(
        strokes,
        hasLength(3),
        reason: 'Touch is suppressed during the pen grace period',
      );
      final afterPen = await tester.createGesture(pointer: 6);
      await afterPen.down(
        const Offset(212, 206),
        timeStamp: const Duration(milliseconds: 1500),
      );
      await afterPen.moveTo(const Offset(500, 300));
      await afterPen.up();
      await tester.pump();
      expect(
        strokes,
        hasLength(4),
        reason: 'Finger drawing resumes without a mode switch',
      );

      // A trackpad gesture navigates even with Pen selected, without drawing.
      final trackpad = await tester.createGesture(
        pointer: 7,
        kind: PointerDeviceKind.trackpad,
      );
      await trackpad.panZoomStart(const Offset(300, 220));
      await trackpad.panZoomUpdate(
        const Offset(300, 220),
        pan: const Offset(20, -10),
        scale: 1.25,
      );
      await trackpad.panZoomUpdate(
        const Offset(300, 220),
        pan: const Offset(45, -30),
        scale: 1.5,
      );
      await trackpad.panZoomEnd();
      await tester.pump();
      expect(strokes, hasLength(4));
      // Initial offset (24,112), scale 3.76 become (-69,28), scale 5.64.
      final zoomed = await tester.startGesture(
        const Offset(382.2, 253.6),
        kind: PointerDeviceKind.mouse,
      );
      await zoomed.moveTo(const Offset(607.8, 366.4));
      await zoomed.up();
      await tester.pump();
      expect(strokes.last.points.first.x, closeTo(80, .001));
      expect(strokes.last.points.first.y, closeTo(40, .001));
      expect(strokes.last.points.last.x, closeTo(120, .001));
      expect(strokes.last.points.last.y, closeTo(60, .001));
      expect(strokes.last.width, closeTo(8 / 5.64, .001));

      await tester.tap(find.byTooltip('Fit image'));
      await tester.pump();
      // X11 can report two-finger scrolling as ordinary mouse scroll events.
      await tester.sendEventToBinding(
        const PointerScrollEvent(
          position: Offset(300, 220),
          scrollDelta: Offset(60, -20),
        ),
      );
      await tester.pump();
      final panned = await tester.startGesture(
        const Offset(152, 226),
        kind: PointerDeviceKind.mouse,
      );
      await panned.moveTo(const Offset(528, 414));
      await panned.up();
      await tester.pump();
      expect(strokes, hasLength(6));
      expect(strokes.last.points.first.x, closeTo(50, .001));
      expect(strokes.last.points.first.y, closeTo(25, .001));
      expect(strokes.last.points.last.x, closeTo(150, .001));
      expect(strokes.last.points.last.y, closeTo(75, .001));
      await tester.tap(find.byTooltip('Fit image'));
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendEventToBinding(
        const PointerScrollEvent(
          position: Offset(300, 220),
          scrollDelta: Offset(0, -138.629436111989),
        ),
      );
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      // Ctrl-wheel doubles scale about (300,220), rather than panning.
      final wheelZoomed = await tester.startGesture(
        const Offset(124, 192),
        kind: PointerDeviceKind.mouse,
      );
      await wheelZoomed.moveTo(const Offset(349.6, 380));
      await wheelZoomed.up();
      await tester.pump();
      expect(strokes, hasLength(7));
      expect(strokes.last.points.first.x, closeTo(50, .001));
      expect(strokes.last.points.first.y, closeTo(25, .001));
      expect(strokes.last.points.last.x, closeTo(80, .001));
      expect(strokes.last.points.last.y, closeTo(50, .001));
      expect(tester.takeException(), isNull);
    },
  );

  test(
    'quick colors rank stroke usage separately from recency and persist',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'scribbleshot-preferences-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final preferences = EditorPreferences();
      await preferences.load(directory);
      for (var i = 0; i < 3; i++) {
        preferences.recordStroke('#16a34aff');
      }
      preferences.recordStroke('#2563ebff');
      preferences.selectColor('#e95656ff');
      expect(preferences.quickColors.take(2), ['#16a34aff', '#2563ebff']);
      expect(preferences.quickColors, hasLength(5));
      expect(preferences.recent, ['#e95656ff', '#2563ebff', '#16a34aff']);
      final firstSave = preferences.save();
      preferences.widths[EditorTool.pen] = 17;
      final latestSave = preferences.save();
      await Future.wait([firstSave, latestSave]);
      final restored = EditorPreferences();
      await restored.load(directory);
      expect(restored.quickColors.take(2), ['#16a34aff', '#2563ebff']);
      expect(restored.recent, ['#e95656ff', '#2563ebff', '#16a34aff']);
      expect(restored.widths[EditorTool.pen], 17);
      expect(restored.widths[EditorTool.highlighter], 20);
    },
  );

  testWidgets('brush screen widths and round caps survive asymmetric zooms', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(800, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final largeDoc = annotation.Document(
      id: 'large',
      title: 'Large image',
      imageSha256: 'b' * 64,
      createdAt: '',
      updatedAt: '',
      width: 20000,
      height: 10000,
      revision: 0,
      strokes: [],
      canUndo: false,
      canRedo: false,
    );
    var scale = 1.0;
    final strokes = <annotation.Stroke>[];
    for (final tool in [
      EditorTool.pen,
      EditorTool.marker,
      EditorTool.highlighter,
    ]) {
      for (final sample in [
        (zoom: .65, width: 11.0, expected: 11.0, pressure: 1.0),
        (zoom: 2.7, width: 11.0, expected: 11.0, pressure: 1.0),
        (zoom: 5.4, width: 1.0, expected: 2.7, pressure: 1.0),
        (zoom: .02, width: 32.0, expected: 10.24, pressure: 1.0),
        (
          zoom: .65,
          width: 11.0,
          expected: tool == EditorTool.pen ? 6.38 : 11.0,
          pressure: .4,
        ),
      ]) {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: AnnotationCanvas(
                document: largeDoc,
                image: image,
                strokes: const [],
                tool: tool,
                color: '#ff0000ff',
                width: sample.width,
                onStroke: (s) async => strokes.add(s),
                onErase: (_) async {},
                onPreview: (_) {},
                onCancelPreview: (_) {},
                onCursor: (_) {},
                onError: (e) => fail('$e'),
                onScaleChanged: (value) => scale = value,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final zoom = await tester.createGesture(
          kind: PointerDeviceKind.trackpad,
        );
        await zoom.panZoomStart(const Offset(400, 300));
        await zoom.panZoomUpdate(
          const Offset(400, 300),
          scale: sample.zoom / scale,
        );
        await zoom.panZoomEnd();
        await tester.pumpAndSettle();
        expect(scale, closeTo(sample.zoom, .000001));
        await tester.sendEventToBinding(
          PointerDownEvent(
            pointer: 20,
            kind: PointerDeviceKind.stylus,
            position: const Offset(350, 300),
            pressure: sample.pressure,
            pressureMin: 0,
            pressureMax: 1,
          ),
        );
        await tester.sendEventToBinding(
          PointerMoveEvent(
            pointer: 20,
            kind: PointerDeviceKind.stylus,
            position: const Offset(410, 300),
            pressure: sample.pressure,
            pressureMin: 0,
            pressureMax: 1,
          ),
        );
        await tester.sendEventToBinding(
          PointerUpEvent(
            pointer: 20,
            kind: PointerDeviceKind.stylus,
            position: const Offset(410, 300),
            pressure: sample.pressure,
            pressureMin: 0,
            pressureMax: 1,
          ),
        );
        await tester.pump();
        final stroke = strokes.removeLast();
        // Rasterize the actual committed stroke at the view's zoom. Measure
        // its center thickness and cap extent, independently of outline math.
        await tester.runAsync(() async {
          final recorder = ui.PictureRecorder();
          final canvas = Canvas(recorder)
            ..drawColor(Colors.white, BlendMode.src)
            ..scale(2);
          canvas.translate(
            30 - stroke.points.first.x * scale,
            40 - stroke.points.first.y * scale,
          );
          canvas.scale(scale);
          StrokePainter(strokes: [stroke])
              .paint(canvas, const Size(20000, 10000));
          final picture = recorder.endRecording();
          final rendered = await picture.toImage(240, 160);
          final bytes = (await rendered.toByteData())!;
          double coverage(int x, int y) {
            final offset = (y * 240 + x) * 4;
            return (255 - bytes.getUint8(offset + 1)) /
                (tool == EditorTool.highlighter ? 255 * .35 : 255);
          }

          final height =
              List.generate(
                160,
                (y) => coverage(120, y),
              ).reduce((a, b) => a + b) /
              2;
          final capLeft =
              [
                for (var x = 0; x < 240; x++)
                  if (coverage(x, 80) > .5) x,
              ].first /
              2;
          expect(
            height,
            closeTo(sample.expected, .25),
            reason: '$tool $sample',
          );
          expect(
            capLeft,
            closeTo(30 - sample.expected / 2, 1),
            reason: '$tool $sample',
          );
          rendered.dispose();
          picture.dispose();
        });
      }
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('eraser groups a gesture and cancelled drawing does not commit', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(800, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final strokes = [
      annotation.Stroke(
        id: 'line',
        tool: annotation.Brush.pen,
        color: '#ff0000ff',
        width: 10,
        points: [
          const annotation.Sample(40, 25, 1),
          const annotation.Sample(160, 25, 1),
        ],
      ),
    ];
    final erased = <Set<String>>[];
    final committed = <annotation.Stroke>[];
    Widget canvas(EditorTool tool) => MaterialApp(
      home: Scaffold(
        body: AnnotationCanvas(
          document: doc,
          image: image,
          strokes: strokes,
          tool: tool,
          color: '#ff0000ff',
          width: 4,
          onStroke: (s) async => committed.add(s),
          onErase: (ids) async => erased.add(ids),
          onPreview: (_) {},
          onCancelPreview: (_) {},
          onCursor: (_) {},
          onError: (e) => fail('$e'),
        ),
      ),
    );
    await tester.pumpWidget(canvas(EditorTool.eraser));
    await tester.pumpAndSettle();
    final eraser = await tester.startGesture(
      const Offset(212, 206),
      kind: PointerDeviceKind.mouse,
    );
    await eraser.moveTo(const Offset(400, 206));
    await eraser.up();
    await tester.pump();
    expect(erased, [
      {'line'},
    ]);
    await tester.pumpWidget(canvas(EditorTool.pen));
    final pen = await tester.startGesture(
      const Offset(300, 300),
      kind: PointerDeviceKind.mouse,
    );
    await pen.moveTo(const Offset(400, 400));
    await pen.cancel();
    await tester.pump();
    expect(committed, isEmpty);
    expect(tester.takeException(), isNull);
  });

  test('highlighter overlap is composited once and keeps image pixels outside stroke', () async {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    canvas.drawColor(Colors.white, BlendMode.src);
    StrokePainter(
      strokes: [
        annotation.Stroke(
          id: 'marker',
          tool: annotation.Brush.highlighter,
          color: '#ff0000ff',
          width: 20,
          points: [
            const annotation.Sample(30, 40, 1),
            const annotation.Sample(90, 40, 1),
          ],
        ),
      ],
    ).paint(canvas, const Size(120, 80));
    final picture = recorder.endRecording();
    final rendered = await picture.toImage(120, 80);
    final bytes = (await rendered.toByteData())!;
    List<int> pixel(int x, int y) =>
        List.generate(4, (c) => bytes.getUint8((y * 120 + x) * 4 + c));
    expect(pixel(30, 40), [255, 166, 166, 255]);
    expect(pixel(60, 40), pixel(30, 40));
    expect(pixel(60, 10), [255, 255, 255, 255]);
    rendered.dispose();
    picture.dispose();
  });
}
