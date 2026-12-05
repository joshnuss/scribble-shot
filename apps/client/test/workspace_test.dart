import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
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
      var arrivalSounds = 0;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        if (call.method == 'isEnabled' || call.method == 'start') return true;
        if (call.method == 'playArrivalSound') arrivalSounds++;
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

      late ConnectionSettings settings, tabletSettings;
      await tester.runAsync(() async {
        temporary = await Directory.systemTemp.createTemp(
          'scribbleshot-workspace-',
        );
        // Gate the Wayland helper so success cannot precede its acknowledgement.
        // X11 protocol behavior is covered separately against a real X server.
        final helper = File('${temporary!.path}/helpers/wl-copy');
        await helper.parent.create();
        await helper.writeAsString(r'''#!/bin/sh
cat > "$SCRIBBLESHOT_TEST_CLIPBOARD"
[ -e "$SCRIBBLESHOT_TEST_FAIL" ] && exit 1
i=0
while [ ! -e "$SCRIBBLESHOT_TEST_ACK" ]; do
  i=$((i+1))
  [ "$i" -gt 500 ] && exit 1
  sleep .02
done
''');
        await Process.run('chmod', ['700', helper.path]);
        final reservation = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        final port = reservation.port;
        await reservation.close();
        daemon = await Process.start(
          File('../../target/debug/scribbleshot').absolute.path,
          ['--port', '$port', 'serve', '--listen', '127.0.0.1'],
          environment: {
            ...Platform.environment,
            'SCRIBBLESHOT_HOME': '${temporary!.path}/daemon',
            'WAYLAND_DISPLAY': 'clipboard-test',
            'PATH': '${helper.parent.path}:${Platform.environment['PATH']}',
            'SCRIBBLESHOT_TEST_CLIPBOARD': '${temporary!.path}/clipboard.png',
            'SCRIBBLESHOT_TEST_ACK': '${temporary!.path}/clipboard-ack',
            'SCRIBBLESHOT_TEST_FAIL': '${temporary!.path}/clipboard-fail',
          },
          includeParentEnvironment: false,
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
        final pairing = jsonDecode(
          utf8.decode(await desktop!.request('POST', '/v1/pairing-codes')),
        ) as Map<String, dynamic>;
        final pairingHttp = HttpClient();
        try {
          final request = await pairingHttp.postUrl(
            endpoint.resolve('/v1/pair'),
          );
          request.headers.contentType = ContentType.json;
          request.write(
            jsonEncode({'code': pairing['code'], 'deviceName': 'Test tablet'}),
          );
          final response = await request.close();
          expect(response.statusCode, 200);
          final paired = jsonDecode(
            await utf8.decoder.bind(response).join(),
          ) as Map<String, dynamic>;
          tabletSettings = ConnectionSettings(
            endpoint,
            paired['token'] as String,
            settings.directory,
          );
        } finally {
          pairingHttp.close(force: true);
        }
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
          child: ScribbleShotApp(connection: tabletSettings),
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

      Future<String> import(String title, {bool mcp = false}) async {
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
                query: {'title': title, if (mcp) 'origin': 'mcp'},
                body: bytes,
              ),
            ),
          ) as Map<String, dynamic>;
          return result['id'] as String;
        }))!;
      }

      Future<void> capture(String name, {bool hasImage = true}) async {
        if (captureDir == null) return;
        if (hasImage) {
          await until(
            () =>
                find.byType(RawImage).evaluate().isNotEmpty &&
                tester.renderObject<RenderImage>(find.byType(RawImage)).image !=
                    null,
          );
        }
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
      await until(() => find.text('Connected').evaluate().isNotEmpty);
      final first = await import('Layout review');
      await until(() => find.byType(AnnotationCanvas).evaluate().isNotEmpty);
      await until(() => arrivalSounds == 1);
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
      await until(() => arrivalSounds == 2);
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

      await until(
        () =>
            tester
                .widget<FilledButton>(
                  find.ancestor(
                    of: find.text('Copy to Desktop'),
                    matching: find.byWidgetPredicate((w) => w is FilledButton),
                  ),
                )
                .onPressed !=
            null,
      );
      await tester.tap(find.text('Copy to Desktop'));
      await until(() => File('${temporary!.path}/clipboard.png').existsSync());
      expect(find.text('Copying…'), findsOneWidget);
      expect(
        find.text('Copied'),
        findsNothing,
        reason: 'Dispatch is not clipboard success',
      );
      await capture('tablet-copy-pending');
      await tester.tap(find.text('Layout review'));
      await tester.pump();
      expect(
        find.text('Copying…'),
        findsNothing,
        reason: 'Copy feedback belongs to the requested session',
      );
      await tester.tap(find.text('Another screenshot'));
      await tester.pump();
      // Advance the UI timeout while letting the real peer answer heartbeat
      // pings; a single 31s fake-clock jump also times out the real socket.
      for (var second = 0; second < 31; second++) {
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
      }
      expect(find.text('Retry copy'), findsOneWidget);
      expect(find.text('Copied'), findsNothing);
      await tester.runAsync(
        () => File('${temporary!.path}/clipboard-ack').writeAsString('ack'),
      );
      await until(() => find.text('Copied').evaluate().isNotEmpty);
      expect(find.byType(SnackBar), findsNothing);
      await tester.pumpAndSettle();
      await capture('tablet-copy-confirmed');
      await tester.runAsync(() async {
        expect(
          await File('${temporary!.path}/clipboard.png').readAsBytes(),
          await desktop!.request('GET', '/v1/docs/$second/export.png'),
        );
      });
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
      await tester.pump(const Duration(seconds: 3));
      expect(find.text('Copy to Desktop'), findsOneWidget);
      await tester.runAsync(
        () => File('${temporary!.path}/clipboard-fail').writeAsString('fail'),
      );
      await tester.tap(find.text('Copy to Desktop'));
      await until(() => find.text('Retry copy').evaluate().isNotEmpty);
      expect(find.text('Copied'), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      await tester.pumpAndSettle();
      await capture('tablet-copy-failed');
      await tester.runAsync(
        () => File('${temporary!.path}/clipboard-fail').delete(),
      );
      await tester.tap(find.text('Retry copy'));
      await until(() => find.text('Copied').evaluate().isNotEmpty);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Marker'));
      await tester.pumpAndSettle();
      expect(
        find.byType(AlertDialog),
        findsNothing,
        reason: 'Thickness stays in an anchored strip, not a modal',
      );
      expect(find.byKey(const ValueKey('brush-thickness')), findsOneWidget);
      expect(
        tester.widget<AnnotationCanvas>(find.byType(AnnotationCanvas)).tool,
        EditorTool.marker,
      );
      await tester.tap(find.byTooltip('Pen'));
      await tester.pumpAndSettle();
      final slider = tester.getRect(find.byType(Slider));
      final adjustment = await tester.startGesture(slider.center);
      await tester.pump(const Duration(seconds: 3));
      expect(
        find.byType(Slider),
        findsOneWidget,
        reason: 'Never dismiss during a held drag',
      );
      await adjustment.moveTo(slider.centerRight);
      await adjustment.up();
      await tester.pumpAndSettle();
      expect(find.text('32 px'), findsOneWidget);
      // A full-pressure 32px brush must occupy 32 logical pixels in the
      // preview, not a tapered sample of invented stylus pressures.
      Future<double> previewThickness({double opacity = 1}) async {
        final preview = find
            .descendant(
              of: find.byKey(const ValueKey('brush-thickness')),
              matching: find.byType(CustomPaint),
            )
            .first;
        final previewRect = tester.getRect(preview);
        final render =
            boundary.currentContext!.findRenderObject()
                as RenderRepaintBoundary;
        return (await tester.runAsync(() async {
          final image = await render.toImage(pixelRatio: 2);
          final pixels = (await image.toByteData())!;
          var coverage = 0.0;
          final x = (previewRect.center.dx * 2).round();
          for (
            var y = (previewRect.top * 2).ceil();
            y < (previewRect.bottom * 2).floor();
            y++
          ) {
            final offset = (y * image.width + x) * 4;
            // Preview color #e95656 over a neutral gray background: integrate
            // antialiased edge coverage rather than counting faint pixels.
            coverage +=
                (pixels.getUint8(offset) - pixels.getUint8(offset + 1)) /
                (147 * opacity);
          }
          image.dispose();
          return coverage / 2;
        }))!;
      }

      expect(await previewThickness(), closeTo(32, .5));
      await capture('tablet-tool-settings');
      await tester.pump(const Duration(milliseconds: 1500));
      expect(find.byType(Slider), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pumpAndSettle();
      expect(find.byType(Slider), findsNothing);
      await tester.tap(find.byTooltip('Marker'));
      await tester.pump();
      expect(
        tester.widget<AnnotationCanvas>(find.byType(AnnotationCanvas)).width,
        8,
      );
      await tester.tap(find.byTooltip('Pen'));
      await tester.pump();
      expect(
        tester.widget<AnnotationCanvas>(find.byType(AnnotationCanvas)).width,
        32,
      );

      // Drive zoom through input, and measure the rendered strip, including
      // both protocol width limits. Values are independently calculated.
      final document = tester
          .widget<AnnotationCanvas>(find.byType(AnnotationCanvas))
          .document;
      final fitScale = math
          .min(
            (surface.width - 48) / document.width,
            (surface.height - 48) / document.height,
          )
          .clamp(.02, 8.0);
      for (final label in ['Pen', 'Marker', 'Highlighter']) {
        for (final sample in [
          (zoom: .65, width: 11.0, expected: 11.0),
          (zoom: 2.7, width: 11.0, expected: 11.0),
          (zoom: 5.4, width: 1.0, expected: 2.7),
          (zoom: .02, width: 32.0, expected: 10.24),
        ]) {
          await tester.tap(find.byTooltip('Fit image'));
          await tester.pumpAndSettle();
          final zoom = await tester.createGesture(
            kind: ui.PointerDeviceKind.trackpad,
          );
          await zoom.panZoomStart(surface.center);
          await zoom.panZoomUpdate(
            surface.center,
            scale: sample.zoom / fitScale,
          );
          await zoom.panZoomEnd();
          await tester.pumpAndSettle();
          await tester.tap(find.byTooltip(label));
          await tester.pumpAndSettle();
          // Drag input is exercised above; use precise slider values for
          // this rendering matrix, independent of theme track padding.
          tester.widget<Slider>(find.byType(Slider)).onChanged!(sample.width);
          await tester.pumpAndSettle();
          expect(
            await previewThickness(opacity: label == 'Highlighter' ? .35 : 1),
            closeTo(sample.expected, .25),
            reason: '$label at ${sample.zoom}×, width ${sample.width}',
          );
        }
      }
      await tester.tap(find.byTooltip('Fit image'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Pen'));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('More colors'));
      await tester.pumpAndSettle();
      await capture('tablet-color-wheel');
      await tester.tap(find.text('Advanced'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '#168a72');
      await tester.pumpAndSettle();
      await capture('tablet-color-picker');
      expect(find.text('Apply'), findsNothing);
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<AnnotationCanvas>(find.byType(AnnotationCanvas)).color,
        '#168a72ff',
      );
      final finger = await tester.createGesture(
        kind: ui.PointerDeviceKind.touch,
      );
      await finger.down(surface.center, timeStamp: const Duration(seconds: 10));
      await finger.moveTo(
        surface.center + const Offset(100, 40),
        timeStamp: const Duration(seconds: 11),
      );
      await finger.up(timeStamp: const Duration(seconds: 12));
      await until(() => desktop!.visibleStrokes(second).length == 2);
      expect(desktop!.visibleStrokes(second).last.color, '#168a72ff');
      await capture('tablet-controls');

      final expandedHeight = tester
          .getSize(find.byType(AnnotationCanvas))
          .height;
      await tester.tap(find.byTooltip('Hide controls'));
      await tester.pumpAndSettle();
      expect(find.text('Copy to Desktop'), findsNothing);
      expect(find.text('Connected'), findsNothing);
      expect(find.byTooltip('Pen'), findsNothing);
      expect(
        tester.getSize(find.byType(AnnotationCanvas)).height,
        greaterThan(expandedHeight),
      );
      final restore = tester.getRect(find.byTooltip('Show controls'));
      expect(restore.top, greaterThanOrEqualTo(0));
      expect(restore.bottom, lessThanOrEqualTo(720));
      await capture('tablet-canvas-only');
      await tester.tap(find.byTooltip('Show controls'));
      await tester.pumpAndSettle();
      expect(find.text('Copy to Desktop'), findsOneWidget);
      expect(find.byTooltip('Pen'), findsOneWidget);
      expect(
        tester
            .widget<AnnotationCanvas>(find.byType(AnnotationCanvas))
            .document
            .id,
        second,
      );

      // Closing tabs is local navigation, never a synchronized deletion.
      await tester.tap(find.byTooltip('Close tab: Layout review'));
      await tester.pumpAndSettle();
      expect(find.text('Layout review'), findsNothing);
      expect(
        tester
            .widget<AnnotationCanvas>(find.byType(AnnotationCanvas))
            .document
            .id,
        second,
        reason: 'Closing an inactive tab must not change the current image',
      );
      await tester.tap(find.byTooltip('Close tab: Another screenshot'));
      await until(
        () =>
            find.byType(AnnotationCanvas).evaluate().isNotEmpty &&
            tester
                    .widget<AnnotationCanvas>(find.byType(AnnotationCanvas))
                    .document
                    .id ==
                third,
      );
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<AnnotationCanvas>(find.byType(AnnotationCanvas))
            .document
            .id,
        third,
      );
      await tester.tap(find.byTooltip('Close tab: Background screenshot'));
      await tester.pumpAndSettle();
      expect(find.text('No open tabs'), findsOneWidget);
      expect(find.byType(AnnotationCanvas), findsNothing);
      expect(desktop!.documents.keys, containsAll([first, second, third]));
      expect(desktop!.visibleStrokes(second), hasLength(2));
      await capture('tablet-tabs-closed', hasImage: false);

      // A remote edit still synchronizes, but must not reopen a closed tab.
      desktop!.undo(second);
      await until(() => desktop!.visibleStrokes(second).length == 1);
      await tester.pumpAndSettle();
      expect(find.text('No open tabs'), findsOneWidget);
      await tester.tap(find.byTooltip('Closed tabs'));
      await tester.pumpAndSettle();
      await capture('tablet-tabs-reopen-menu', hasImage: false);
      await tester.tap(find.text('Another screenshot'));
      await until(() => find.byType(AnnotationCanvas).evaluate().isNotEmpty);
      expect(
        tester
            .widget<AnnotationCanvas>(find.byType(AnnotationCanvas))
            .document
            .id,
        second,
      );
      await until(
        () =>
            tester
                .widget<AnnotationCanvas>(find.byType(AnnotationCanvas))
                .strokes
                .length ==
            1,
      );
      await tester.tap(find.byTooltip('Redo'));
      await until(() => desktop!.visibleStrokes(second).length == 2);
      await tester.pumpAndSettle();
      await capture('tablet-tab-reopened');
      await tester.tap(find.byTooltip('Session actions'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete image on both devices'));
      await tester.pumpAndSettle();
      expect(find.text('Delete this image on both devices?'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(desktop!.documents.keys, containsAll([first, second, third]));

      expect(
        arrivalSounds,
        2,
        reason: 'Tab restores, background notifications, and resume do not replay cues',
      );
      final priorStrokes = desktop!
          .visibleStrokes(second)
          .map((s) => s.id)
          .toList();
      final delivered = await import('MCP delivery', mcp: true);
      await until(
        () =>
            find.byType(AnnotationCanvas).evaluate().isNotEmpty &&
            tester
                    .widget<AnnotationCanvas>(find.byType(AnnotationCanvas))
                    .document
                    .id ==
                delivered,
      );
      String? deliveryStatus;
      for (
        var attempt = 0;
        attempt < 30 && deliveryStatus != 'opened';
        attempt++
      ) {
        await tester.pump(const Duration(milliseconds: 50));
        deliveryStatus = await tester.runAsync(() async {
          final result = jsonDecode(
            utf8.decode(
              await desktop!.request(
                'GET',
                '/v1/docs/$delivered/delivery',
                query: {'waitMs': '0'},
              ),
            ),
          ) as Map<String, dynamic>;
          return result['status'] as String;
        });
      }
      expect(
        deliveryStatus,
        'opened',
        reason: 'Receipt requires the tablet to render the new image',
      );
      await until(() => arrivalSounds == 3);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      final newest = await import('Newest MCP delivery', mcp: true);
      await until(() => notifications.contains(newest));
      await tester.runAsync(() async {
        final delivery = jsonDecode(
          utf8.decode(
            await desktop!.request(
              'GET',
              '/v1/docs/$newest/delivery',
              query: {'waitMs': '0'},
            ),
          ),
        ) as Map<String, dynamic>;
        expect(
          delivery['status'],
          'timeout',
          reason: 'Background metadata receipt must not claim opened',
        );
      });
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await until(
        () =>
            find.byType(AnnotationCanvas).evaluate().isNotEmpty &&
            tester
                    .widget<AnnotationCanvas>(find.byType(AnnotationCanvas))
                    .document
                    .id ==
                newest,
      );
      await tester.tap(find.text('Another screenshot'));
      await until(
        () =>
            find.byType(AnnotationCanvas).evaluate().isNotEmpty &&
            tester
                    .widget<AnnotationCanvas>(find.byType(AnnotationCanvas))
                    .document
                    .id ==
                second,
      );
      expect(
        desktop!.visibleStrokes(second).map((s) => s.id).toList(),
        priorStrokes,
      );
      expect(
        arrivalSounds,
        3,
        reason: 'A background notification must not chime again on resume',
      );

      final returnId = 'd' * 32, claimToken = 'e' * 64;
      Future<Uint8List> returnRequest(
        String method,
        String path, {
        Object? json,
        List<int>? image,
      }) async {
        final http = HttpClient();
        try {
          final request = await http.openUrl(
            method,
            settings.endpoint.resolve(path),
          );
          request.headers.set(
            HttpHeaders.authorizationHeader,
            'Bearer ${settings.token}',
          );
          request.headers.set('X-ScribbleShot-Return-Token', claimToken);
          if (image != null) {
            request.headers.set('X-ScribbleShot-Return-Request-Id', returnId);
            request.add(image);
          } else if (json != null) {
            request.headers.contentType = ContentType.json;
            request.write(jsonEncode(json));
          }
          final response = await request.close();
          expect(response.statusCode, inInclusiveRange(200, 299));
          return Uint8List.fromList(
            await response.fold<List<int>>(
              [],
              (bytes, chunk) => bytes..addAll(chunk),
            ),
          );
        } finally {
          http.close(force: true);
        }
      }

      final returnDoc = (await tester.runAsync(() async {
        final result = jsonDecode(
          utf8.decode(
            await returnRequest(
              'POST',
              '/v1/docs?origin=mcp&title=Assistant%20review',
              image: await desktop!.image(second),
            ),
          ),
        ) as Map<String, dynamic>;
        return result['id'] as String;
      }))!;
      await until(() => find.text('Save reply').evaluate().isNotEmpty);
      expect(find.text('Return to assistant'), findsNothing);
      expect(
        find.textContaining('Automatic return is not connected.'),
        findsOneWidget,
      );
      await until(() => find.byType(AnnotationCanvas).evaluate().isNotEmpty);
      await tester.tap(find.byTooltip('Pen'));
      await tester.pumpAndSettle();
      final returnCanvas = tester.getRect(find.byType(AnnotationCanvas));
      final stroke = await tester.startGesture(
        returnCanvas.center - const Offset(60, 30),
      );
      await stroke.moveTo(returnCanvas.center + const Offset(90, 25));
      await stroke.up();
      await until(() => desktop!.visibleStrokes(returnDoc).isNotEmpty);
      await until(
        () =>
            tester
                .widget<FilledButton>(
                  find.byKey(const ValueKey('copy-to-desktop')),
                )
                .onPressed !=
            null,
      );
      await tester.pumpAndSettle();
      await capture('tablet-reply-unbound');
      await tester.tap(find.text('Save reply'));
      await until(() => find.text('Reply saved').evaluate().isNotEmpty);
      expect(
        find.text('Return pending'),
        findsNothing,
        reason: 'No destination is bound, so automatic delivery must not be implied',
      );
      expect(
        find.text('Returned'),
        findsNothing,
        reason: 'Saving/copying is not assistant receipt',
      );
      expect(
        tester
            .widget<FilledButton>(find.byKey(const ValueKey('copy-to-desktop')))
            .onPressed,
        isNull,
      );
      await tester.pumpAndSettle();
      await capture('tablet-reply-saved');
      await tester.runAsync(() async {
        final returned = await returnRequest(
          'GET',
          '/v1/returns/$returnId/image.png',
        );
        expect(
          returned,
          await File('${temporary!.path}/clipboard.png').readAsBytes(),
        );
        expect(
          returned,
          await desktop!.request('GET', '/v1/docs/$returnDoc/export.png'),
        );
        await returnRequest(
          'POST',
          '/v1/returns/$returnId/bind',
          json: {'host': 'amp', 'conversationId': 'origin-thread'},
        );
      });
      await until(() => find.text('Return pending').evaluate().isNotEmpty);
      expect(find.text('Reply saved'), findsNothing);
      expect(
        find.textContaining('Ask the originating assistant'),
        findsNothing,
      );
      await tester.pumpAndSettle();
      await capture('tablet-return-bound');
      await tester.runAsync(() async {
        final status = jsonDecode(
          utf8.decode(await returnRequest('GET', '/v1/returns/$returnId')),
        ) as Map<String, dynamic>;
        await returnRequest(
          'POST',
          '/v1/returns/$returnId/ack',
          json: {
            'host': 'amp',
            'conversationId': 'origin-thread',
            'imageSha256': status['imageSha256'],
          },
        );
      });
      await until(() => find.text('Returned').evaluate().isNotEmpty);
      await tester.pumpAndSettle();
      await capture('tablet-return-delivered');
      await tester.tap(find.byTooltip('Undo'));
      await until(() => desktop!.visibleStrokes(returnDoc).isEmpty);
      expect(
        find.text('Returned'),
        findsOneWidget,
        reason: 'Edits preserve the completed return receipt',
      );
      expect(
        tester
            .widget<FilledButton>(find.byKey(const ValueKey('copy-to-desktop')))
            .onPressed,
        isNull,
      );
      await tester.tap(find.text('Another screenshot'));
      await until(() => find.text('Copy to Desktop').evaluate().isNotEmpty);

      const windowChannel = MethodChannel('com.scribbleshot/window');
      final windowCalls = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        windowChannel,
        (call) async {
          windowCalls.add(call.method);
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          windowChannel,
          null,
        ),
      );
      await tester.pumpWidget(const SizedBox());
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      await tester.binding.setSurfaceSize(const Size(1080, 720));
      await tester.pumpWidget(
        RepaintBoundary(
          key: boundary,
          child: ScribbleShotApp(connection: settings),
        ),
      );
      await until(() => find.text('Take Screenshot').evaluate().isNotEmpty);
      // Match the resize performed by the native window bridge.
      await tester.binding.setSurfaceSize(const Size(520, 440));
      await tester.pumpAndSettle();
      expect(find.text('Take Screenshot'), findsOneWidget);
      expect(find.text('Capture Area'), findsOneWidget);
      windowCalls.clear();
      final headless = await import('Desktop stays hidden', mcp: true);
      await until(() => desktop!.documents.containsKey(headless));
      await tester.pumpAndSettle();
      expect(find.text('Take Screenshot'), findsOneWidget);
      expect(windowCalls, isNot(contains('editor')));
      expect(windowCalls, isNot(contains('show')));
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
      await until(() => find.byType(AnnotationCanvas).evaluate().isNotEmpty);
      expect(find.byType(AnnotationCanvas), findsOneWidget);
      await tester.tap(find.text('Another screenshot'));
      await until(
        () =>
            find.byType(AnnotationCanvas).evaluate().isNotEmpty &&
            tester
                    .widget<AnnotationCanvas>(find.byType(AnnotationCanvas))
                    .document
                    .id ==
                second,
      );

      // A launcher activation returns to capture without losing the active session.
      unawaited(
        tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          windowChannel.name,
          windowChannel.codec.encodeMethodCall(const MethodCall('showCapture')),
          (_) {},
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Take Screenshot'), findsOneWidget);
      await tester.tap(find.byTooltip('Capture menu'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Back to editor'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<AnnotationCanvas>(find.byType(AnnotationCanvas))
            .document
            .id,
        second,
      );

      // A fresh process also starts in capture, despite cached/server sessions.
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.binding.setSurfaceSize(const Size(520, 440));
      await tester.pumpWidget(ScribbleShotApp(connection: settings));
      await until(
        () =>
            find.text('Take Screenshot').evaluate().isNotEmpty &&
            tester
                    .widget<FilledButton>(
                      find.widgetWithText(FilledButton, 'Take Screenshot'),
                    )
                    .onPressed !=
                null,
      );
      expect(find.byType(AnnotationCanvas), findsNothing);
      await tester.tap(find.byTooltip('Capture menu'));
      await tester.pumpAndSettle();
      expect(find.text('Back to editor'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
