import 'dart:io';

import 'package:flutter/services.dart';

class DesktopBridge {
  static const _channel = MethodChannel('com.scribbleshot/window');

  static void onLaunch(void Function(String? mode)? callback) {
    if (!Platform.isLinux) return;
    _channel.setMethodCallHandler(
      callback == null
          ? null
          : (call) async {
              if (call.method == 'showCapture') callback(null);
              if (call.method == 'capture') callback(call.arguments as String);
            },
    );
  }

  static Future<String?> initialCapture() async =>
      Platform.isLinux ? await _channel.invokeMethod<String>('ready') : null;

  static Future<void> invoke(String action) async {
    if (Platform.isLinux) await _channel.invokeMethod<void>(action);
  }
}
