import 'dart:io';

import 'package:flutter/services.dart';

class DesktopBridge {
  static const _channel = MethodChannel('com.scribbleshot/window');
  static Future<void> invoke(String action) async {
    if (Platform.isLinux) await _channel.invokeMethod<void>(action);
  }
}
