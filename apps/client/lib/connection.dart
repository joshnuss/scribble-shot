import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';
import 'package:scribbleshot_annotation/annotation.dart';

class ConnectionSettings {
  const ConnectionSettings(this.endpoint, this.token, this.directory);
  final Uri endpoint;
  final String token;
  final Directory directory;
  static const _storage = FlutterSecureStorage();

  static Future<ConnectionSettings?> load() async {
    if (Platform.isLinux) {
      final env = Platform.environment;
      final home = env['HOME']!;
      final root = env['SCRIBBLESHOT_HOME'];
      final config = root != null
          ? '$root/config'
          : '${env['XDG_CONFIG_HOME'] ?? '$home/.config'}/scribbleshot';
      final data = root != null
          ? '$root/data'
          : '${env['XDG_DATA_HOME'] ?? '$home/.local/share'}/scribbleshot';
      final file = File('$config/config.json');
      final json = await file.exists()
          ? jsonDecode(await file.readAsString()) as Map<String, dynamic>
          : <String, dynamic>{};
      final port = json['port'] as int? ?? 7717;
      return ConnectionSettings(
        Uri.parse('http://127.0.0.1:$port'),
        (await File('$config/local-token').readAsString()).trim(),
        Directory('$data/desktop-client'),
      );
    }
    final saved = await _storage.read(key: 'pairing');
    if (saved == null) return null;
    final json = jsonDecode(saved) as Map<String, dynamic>;
    return _tablet(
      Uri.parse(json['endpoint'] as String),
      json['token'] as String,
    );
  }

  static Future<ConnectionSettings> _tablet(Uri endpoint, String token) async {
    final directory = await getApplicationSupportDirectory();
    final key = sha256.convert(utf8.encode(endpoint.toString())).toString();
    return ConnectionSettings(
      endpoint,
      token,
      Directory('${directory.path}/servers/$key'),
    );
  }

  static Future<ConnectionSettings> pair(String address, String code) async {
    final endpoint = Uri.parse(address.trim());
    if (!['http', 'https'].contains(endpoint.scheme) ||
        endpoint.host.isEmpty ||
        endpoint.userInfo.isNotEmpty ||
        !['', '/'].contains(endpoint.path) ||
        endpoint.hasQuery ||
        endpoint.hasFragment) {
      throw const FormatException(
        'Enter the desktop HTTP(S) address, for example http://100.64.0.2:7717',
      );
    }
    if (!RegExp(r'^\d{6}$').hasMatch(code.trim())) {
      throw const FormatException('Enter the six-digit pairing code');
    }
    final http = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10)
      ..findProxy = (_) => 'DIRECT';
    try {
      final request = await http.postUrl(endpoint.replace(path: '/v1/pair'));
      request.followRedirects = false;
      request.headers.contentType = ContentType.json;
      request.write(
        jsonEncode({'code': code.trim(), 'deviceName': 'Android tablet'}),
      );
      final response = await request.close().timeout(
        const Duration(seconds: 15),
      );
      final text = await utf8.decoder
          .bind(response)
          .join()
          .timeout(const Duration(seconds: 15));
      if (response.statusCode != 200) {
        throw HttpException(
          'Pairing failed (${response.statusCode}). Check the code and desktop address.',
        );
      }
      final token =
          (jsonDecode(text) as Map<String, dynamic>)['token'] as String;
      final settings = await _tablet(endpoint, token);
      await _storage.write(
        key: 'pairing',
        value: jsonEncode({'endpoint': endpoint.toString(), 'token': token}),
      );
      return settings;
    } finally {
      http.close(force: true);
    }
  }

  Future<SyncClient> open() => SyncClient.open(
    endpoint: endpoint,
    token: token,
    directory: directory,
    deviceName: Platform.isAndroid ? 'Android tablet' : 'Linux desktop',
  );
}
