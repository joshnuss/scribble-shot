import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:scribbleshot/canvas.dart';
import 'package:scribbleshot/connection.dart';
import 'package:scribbleshot/main.dart';
import 'package:scribbleshot_annotation/annotation.dart' as annotation;

void main() {
  testWidgets(
    'shared editors preserve sessions, history, notifications and capture settings',
    (tester) async {
      final oldOverrides = HttpOverrides.current;
      HttpOverrides.global =
          null; // This test deliberately exercises the actual loopback daemon.
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      const channel = MethodChannel('com.scribbleshot/background');
      final notifications = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        if (call.method == 'isEnabled' || call.method == 'start') return true;
        if (call.method == 'notifyDocument') {
          notifications.add((call.arguments as Map)['id'] as String);
        }
        return null;
      });
      Directory? temporary;
      Process? daemon;
      annotation.SyncClient? desktop;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(() async {
          await desktop?.dispose();
          daemon?.kill();
          await daemon?.exitCode;
          await Future<void>.delayed(const Duration(milliseconds: 100));
          await temporary?.delete(recursive: true);
        });
        channel.setMethodCallHandler(null);
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        );
        debugDefaultTargetPlatformOverride = null;
        HttpOverrides.global = oldOverrides;
        await tester.binding.setSurfaceSize(null);
      });

      late ConnectionSettings settings;
      await tester.runAsync(() async {
        temporary = await Directory.systemTemp.createTemp(
          'scribbleshot-workspace-',
        );
        final reservation = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        final port = reservation.port;
        await reservation.close();
        daemon = await Process.start(
          File('../../target/debug/scribbleshot').absolute.path,
          ['--port', '$port', 'serve', '--listen', '127.0.0.1'],
          environment: {'SCRIBBLESHOT_HOME': '${temporary!.path}/daemon'},
        );
        unawaited(daemon!.stdout.drain<void>());
        unawaited(daemon!.stderr.drain<void>());
        final endpoint = Uri.parse('http://127.0.0.1:$port');
        final http = HttpClient();
        try {
          await (() async {
            while (true) {
              try {
                final response = await (await http.getUrl(
                  endpoint.resolve('/v1/health'),
                )).close();
                await response.drain<void>();
                if (response.statusCode == 200) return;
              } on SocketException {
                /* listener not ready */
              }
              await Future<void>.delayed(const Duration(milliseconds: 20));
            }
          })().timeout(const Duration(seconds: 10));
        } finally {
          http.close(force: true);
        }
        final token = (await File(
          '${temporary!.path}/daemon/config/local-token',
        ).readAsString()).trim();
        settings = ConnectionSettings(
          endpoint,
          token,
          Directory('${temporary!.path}/tablet'),
        );
        desktop = await annotation.SyncClient.open(
          endpoint: endpoint,
          token: token,
          directory: Directory('${temporary!.path}/desktop'),
          deviceName: 'Test desktop',
        );
        await desktop!.connect();
      });

      final captureDir = Platform.environment['SCRIBBLESHOT_CAPTURE_DIR'];
      if (captureDir != null) {
        await tester.runAsync(() async {
          final font = FontLoader('Roboto')
            ..addFont(
              File('/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf')
                  .readAsBytes()
                  .then(ByteData.sublistView),
            );
          await font.load();
          final icons = FontLoader('MaterialIcons')
            ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
          await icons.load();
        });
      }
      final boundary = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(
          key: boundary,
          child: ScribbleShotApp(connection: settings),
        ),
      );

      Future<void> until(bool Function() ready) async {
        for (var i = 0; i < 100; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (ready()) return;
        }
        fail('UI did not reach the expected state');
      }

      Future<String> import(String title) async {
        return (await tester.runAsync(() async {
          final fixture = Platform.environment['SCRIBBLESHOT_IMAGE_FIXTURE'];
          final bytes = fixture == null
              ? base64Decode(
                  'iVBORw0KGgoAAAANSUhEUgAAAEAAAAAgCAYAAACinX6EAAAAVklEQVR4nO3QQREAAAiAMPuX1hh7yBJwzD43OkBrgA7QGqADtAboAK0BOkBrgA7QGqADtAboAK0BOkBrgA7QGqADtAboAK0BOkBrgA7QGqADtAboAO0AIcTh0nyvf00AAAAASUVORK5CYII=',
                )
              : await File(fixture).readAsBytes();
          final result = jsonDecode(
            utf8.decode(
              await desktop!.request(
                'POST',
                '/v1/docs',
                query: {'title': title},
                body: bytes,
              ),
            ),
          ) as Map<String, dynamic>;
          return result['id'] as String;
        }))!;
      }

      Future<void> capture(String name) async {
        if (captureDir == null) return;
        await until(
          () =>
              find.byType(RawImage).evaluate().isNotEmpty &&
              tester.renderObject<RenderImage>(find.byType(RawImage)).image !=
                  null,
        );
        await tester.pump();
        final render =
            boundary.currentContext!.findRenderObject()
                as RenderRepaintBoundary;
        await tester.runAsync(() async {
          final image = await render.toImage(pixelRatio: 2);
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          await File('$captureDir/$name.png')
              .writeAsBytes(bytes!.buffer.asUint8List());
          image.dispose();
        });
      }

      await until(
        () => find
            .text('Your screenshots will appear here')
            .evaluate()
            .isNotEmpty,
      );
      final first = await import('Layout review');
      await until(() => find.byType(AnnotationCanvas).evaluate().isNotEmpty);
      expect(
        find.text('ScribbleShot'),
        findsNothing,
        reason: 'Tablet has no desktop title bar',
      );
      expect(find.text('Copy to Desktop'), findsOneWidget);
      expect(
        tester
            .widget<AnnotationCanvas>(find.byType(AnnotationCanvas))
            .document
            .id,
        first,
      );

      final second = await import('Another screenshot');
      await until(() => find.text('Another screenshot').evaluate().isNotEmpty);
      expect(
        tester
            .widget<AnnotationCanvas>(find.byType(AnnotationCanvas))
            .document
            .id,
        first,
        reason: 'A new session must not interrupt current editing',
      );

      unawaited(
        tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          channel.name,
          channel.codec.encodeMethodCall(MethodCall('openDocument', second)),
          (_) {},
        ),
      );
      await until(
        () =>
            find.byType(AnnotationCanvas).evaluate().isNotEmpty &&
            tester
                    .widget<AnnotationCanvas>(find.byType(AnnotationCanvas))
                    .document
                    .id ==
                second,
      );
      final surface = tester.getRect(
        find.byKey(const ValueKey('annotation-surface')),
      );
      final pen = await tester.startGesture(
        surface.center - const Offset(120, 50),
        kind: ui.PointerDeviceKind.stylus,
      );
      await pen.moveTo(surface.center + const Offset(150, 70));
      await pen.up();
      await until(() => desktop!.documents[second]?.canUndo == true);
      expect(desktop!.visibleStrokes(second), hasLength(1));
      await until(
        () =>
            tester
                .widget<IconButton>(find.widgetWithIcon(IconButton, Icons.undo))
                .onPressed !=
            null,
      );
      await tester.tap(find.byTooltip('Undo'));
      await until(() => desktop!.visibleStrokes(second).isEmpty);
      await until(
        () =>
            tester
                .widget<IconButton>(find.widgetWithIcon(IconButton, Icons.redo))
                .onPressed !=
            null,
      );
      await tester.tap(find.byTooltip('Redo'));
      await until(() => desktop!.visibleStrokes(second).length == 1);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      final third = await import('Background screenshot');
      await until(() => notifications.contains(third));
      expect(notifications, [third]);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      expect(tester.takeException(), isNull);
      await capture('tablet-editor-shared');

      const windowChannel = MethodChannel('com.scribbleshot/window');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        windowChannel,
        (_) async => null,
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          windowChannel,
          null,
        ),
      );
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      await tester.binding.setSurfaceSize(const Size(1080, 720));
      await tester.pumpWidget(
        RepaintBoundary(
          key: boundary,
          child: ScribbleShotApp(connection: settings),
        ),
      );
      await tester.tap(find.byTooltip('New screenshot'));
      // Match the resize performed by the native window bridge.
      await tester.binding.setSurfaceSize(const Size(520, 440));
      await tester.pumpAndSettle();
      expect(find.text('Take Screenshot'), findsOneWidget);
      expect(find.text('Capture Area'), findsOneWidget);
      expect(
        tester
            .widget<IconButton>(
              find.ancestor(
                of: find.byTooltip('Decrease delay'),
                matching: find.byType(IconButton),
              ),
            )
            .onPressed,
        isNull,
      );
      for (var i = 0; i < 10; i++) {
        await tester.tap(find.byTooltip('Increase delay'));
        await tester.pump();
      }
      expect(find.text('10'), findsOneWidget);
      expect(
        tester
            .widget<IconButton>(
              find.ancestor(
                of: find.byTooltip('Increase delay'),
                matching: find.byType(IconButton),
              ),
            )
            .onPressed,
        isNull,
      );
      await tester.tap(find.byTooltip('Decrease delay'));
      await tester.pump();
      expect(find.text('9'), findsOneWidget);
      await tester.tap(find.byType(Switch));
      await tester.pump();
      expect(tester.widget<Switch>(find.byType(Switch)).value, isTrue);
      await tester.tap(find.text('Selection'));
      await tester.pump();
      final semantics = tester.ensureSemantics();
      try {
        await tester.pump();
        expect(
          tester
              .getSemantics(find.text('Selection'))
              .flagsCollection
              .isSelected,
          ui.Tristate.isTrue,
        );
      } finally {
        semantics.dispose();
      }
      await tester.tap(find.byTooltip('Capture menu'));
      await tester.pumpAndSettle();
      expect(find.text('Pair tablet'), findsOneWidget);
      await tester.tap(find.text('Back to editor'));
      await tester.binding.setSurfaceSize(const Size(1080, 720));
      await tester.pumpAndSettle();
      expect(find.byType(AnnotationCanvas), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
