import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scribbleshot/platform/android_bridge.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.scribbleshot/background');
  final calls = <MethodCall>[];

  Future<Object?> nativeEvent(String method, Object? arguments) async {
    Object? response;
    await binding.defaultBinaryMessenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(MethodCall(method, arguments)),
      (data) => response = channel.codec.decodeEnvelope(data!),
    );
    return response;
  }

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    calls.clear();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      calls.add(call);
      return switch (call.method) {
        'start' => true,
        'isEnabled' => true,
        'initialDocument' => 'cold-start-document',
        _ => null,
      };
    });
  });

  tearDown(() async {
    AndroidBridge.onDocumentOpened(null);
    await Future<void>.delayed(Duration.zero);
    channel.setMethodCallHandler(null);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  test('non-Android platforms never call the native channel', () async {
    for (final platform in TargetPlatform.values.where(
      (platform) => platform != TargetPlatform.android,
    )) {
      debugDefaultTargetPlatformOverride = platform;
      expect(await AndroidBridge.start(), isFalse);
      expect(await AndroidBridge.isEnabled(), isFalse);
      await AndroidBridge.stop();
      await AndroidBridge.notifyDocument('id', 'title');
      await AndroidBridge.playArrivalSound();
      expect(await AndroidBridge.initialDocument(), isNull);
      AndroidBridge.onDocumentOpened((_) => fail('Unexpected callback'));
    }
    expect(calls, isEmpty);
  });

  test(
    'start, stop, document and initial tap preserve the channel contract',
    () async {
      expect(await AndroidBridge.start(), isTrue);
      await AndroidBridge.notifyDocument('doc / 1', 'A screenshot');
      expect(await AndroidBridge.initialDocument(), 'cold-start-document');
      expect(await AndroidBridge.isEnabled(), isTrue);
      await AndroidBridge.stop();
      await AndroidBridge.playArrivalSound();
      expect(calls.map((call) => call.method), [
        'start',
        'notifyDocument',
        'initialDocument',
        'isEnabled',
        'stop',
        'playArrivalSound',
      ]);
      expect(calls[1].arguments, {'id': 'doc / 1', 'title': 'A screenshot'});
    },
  );

  test(
    'start returns false for permission denial, failure or missing native code',
    () async {
      for (final response in [false, null]) {
        binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          (_) async => response,
        );
        expect(await AndroidBridge.start(), isFalse);
        expect(await AndroidBridge.isEnabled(), isFalse);
      }
      binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        _,
      ) async {
        throw PlatformException(code: 'not_allowed');
      });
      expect(await AndroidBridge.start(), isFalse);
      expect(await AndroidBridge.isEnabled(), isFalse);
      binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        _,
      ) async {
        throw MissingPluginException();
      });
      expect(await AndroidBridge.start(), isFalse);
      expect(await AndroidBridge.isEnabled(), isFalse);
      // Restore the mock for tearDown's listener unregister.
      binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        (_) async => null,
      );
    },
  );

  test(
    'live taps are acknowledged and callback can be replaced or removed',
    () async {
      final first = <String>[];
      final second = <String>[];
      AndroidBridge.onDocumentOpened(first.add);
      expect(await nativeEvent('openDocument', 'warm-document'), isTrue);
      AndroidBridge.onDocumentOpened(second.add);
      expect(await nativeEvent('openDocument', 'next-document'), isTrue);
      AndroidBridge.onDocumentOpened(null);
      expect(await nativeEvent('openDocument', 'pending-document'), isFalse);
      expect(first, ['warm-document']);
      expect(second, ['next-document']);
      expect(calls.map((call) => call.arguments), [true, true, false]);
    },
  );

  test('unknown and malformed native events are not acknowledged', () async {
    AndroidBridge.onDocumentOpened((_) => fail('Unexpected callback'));
    expect(await nativeEvent('unrecognized', 'doc'), isFalse);
    expect(await nativeEvent('openDocument', {'id': 'doc'}), isFalse);
    expect(await nativeEvent('openDocument', null), isFalse);
  });
}
