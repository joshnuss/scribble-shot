import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Android's opt-in process keep-alive and local notifications, not a sync client.
/// The UI must call [start] from an explicit user action while visible, and call
/// [notifyDocument] only for new documents received while the UI is backgrounded.
class AndroidBridge {
  static const _channel = MethodChannel('com.scribbleshot/background');
  static bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// True means the service started with notifications enabled, not that
  /// screen-off delivery, Doze, or the desktop connection has been verified.
  static Future<bool> start() async {
    if (!_isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('start') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// Reads native state after activity recreation or resume. False also means
  /// notifications were blocked in system settings. This never starts a service.
  static Future<bool> isEnabled() async {
    if (!_isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('isEnabled') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  static Future<void> stop() async {
    if (!_isAndroid) return;
    await _channel.invokeMethod<void>('stop');
  }

  static Future<void> notifyDocument(String id, String title) async {
    if (!_isAndroid) return;
    await _channel.invokeMethod<void>('notifyDocument', {
      'id': id,
      'title': title,
    });
  }

  /// One foreground cue after a new original image is received. Native code
  /// respects notification-channel sound, ringer volume, mute, and DND settings.
  static Future<void> playArrivalSound() async {
    if (!_isAndroid) return;
    await _channel.invokeMethod<void>('playArrivalSound');
  }

  /// Consumes a pending notification tap after activity/engine recreation.
  /// Register [onDocumentOpened] too; either route can deliver the startup tap.
  static Future<String?> initialDocument() async {
    if (!_isAndroid) return null;
    return _channel.invokeMethod<String>('initialDocument');
  }

  /// Registers the single live tap listener. A tap remains pending natively
  /// until consumed here or by [initialDocument]. Passing null unregisters it.
  static void onDocumentOpened(void Function(String)? callback) {
    if (!_isAndroid) return;
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'openDocument' || call.arguments is! String) {
        return false;
      }
      if (callback == null) return false;
      callback(call.arguments as String);
      return true;
    });
    // Install the Dart handler first, then allow native delivery of queued taps.
    _channel
        .invokeMethod<void>('onDocumentOpened', callback != null)
        .catchError((Object error) {
          FlutterError.reportError(
            FlutterErrorDetails(
              exception: error,
              library: 'ScribbleShot Android bridge',
            ),
          );
        });
  }
}
