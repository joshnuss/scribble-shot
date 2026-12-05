import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:scribbleshot_annotation/annotation.dart' as annotation;

import 'canvas.dart';
import 'connection.dart';
import 'platform/android_bridge.dart';
import 'platform/desktop_bridge.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isAndroid) {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  }
  runApp(const ScribbleShotApp());
}

class ScribbleShotApp extends StatelessWidget {
  const ScribbleShotApp({super.key, this.connection});
  final ConnectionSettings? connection;

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'ScribbleShot',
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
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: const Color(0xff81bd59),
          foregroundColor: const Color(0xff15200e),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
        ),
      ),
      inputDecorationTheme: const InputDecorationTheme(
        border: OutlineInputBorder(),
      ),
      tooltipTheme: const TooltipThemeData(
        waitDuration: Duration(milliseconds: 500),
      ),
    ),
    home: Workspace(connection: connection),
  );
}

class Workspace extends StatefulWidget {
  const Workspace({super.key, this.connection});
  final ConnectionSettings? connection;
  @override
  State<Workspace> createState() => _WorkspaceState();
}

class _WorkspaceState extends State<Workspace> with WidgetsBindingObserver {
  annotation.SyncClient? _client;
  StreamSubscription<void>? _changes;
  StreamSubscription<Map<String, dynamic>>? _events;
  final _images = <String, Future<Uint8List>>{};
  final _address = TextEditingController(text: 'http://');
  final _code = TextEditingController();
  String? _startupError, _active, _requestedDocument;
  bool _loading = true, _busy = false, _capture = true, _background = false;
  bool _notifications = false, _finger = false, _includePointer = false;
  String _mode = 'region', _color = '#e95656ff';
  int _delay = 0;
  double _width = 4;
  EditorTool _tool = EditorTool.pen;
  DateTime _lastCursor = DateTime.fromMillisecondsSinceEpoch(0);

  bool get _desktop => defaultTargetPlatform == TargetPlatform.linux;
  annotation.Document? get _document => _client?.documents[_active];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    AndroidBridge.onDocumentOpened(_openDocument);
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final initial = await AndroidBridge.initialDocument();
      _requestedDocument ??= initial;
      _notifications = await AndroidBridge.isEnabled();
      final settings = widget.connection ?? await ConnectionSettings.load();
      if (settings != null) await _connect(settings);
    } catch (error) {
      _startupError = _desktop
          ? 'Start the ScribbleShot daemon, then retry.\n$error'
          : 'Could not open the saved connection: $error';
    }
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _connect(ConnectionSettings settings) async {
    final client = await settings.open();
    if (!mounted) {
      await client.dispose();
      return;
    }
    _client = client;
    var initialWelcome = true;
    _changes = client.changes.listen((_) {
      if (!mounted) return;
      final docs = client.documents;
      _images.removeWhere((id, _) => !docs.containsKey(id));
      if (docs.containsKey(_requestedDocument)) {
        _active = _requestedDocument;
        _requestedDocument = null;
        _showEditor();
      }
      if (!docs.containsKey(_active)) _active = docs.keys.firstOrNull;
      setState(() {});
    });
    _events = client.events.listen((event) {
      if (event['type'] == 'welcome' && initialWelcome) {
        initialWelcome = false;
        if (client.documents.isNotEmpty) {
          _active ??= client.documents.keys.first;
          _showEditor();
        }
      } else if (event['type'] == 'doc_added') {
        final doc = event['document'] as Map<String, dynamic>;
        if (_background && _notifications) {
          unawaited(
            _run(
              () => AndroidBridge.notifyDocument(
                doc['id'] as String,
                doc['title'] as String,
              ),
            ),
          );
        }
        if (_active == null || _capture) {
          _active = doc['id'] as String;
          _showEditor();
        }
      } else if (event['type'] == 'clipboard_result') {
        _message(
          event['ok'] == true
              ? 'Copied to the desktop clipboard'
              : 'Copy failed: ${event['error']}',
        );
      } else if ([
        'client_error',
        'rejected',
        'error',
      ].contains(event['type'])) {
        _message('${event['error'] ?? event['reason'] ?? event['message']}');
      }
    });
    _active = client.documents.keys.firstOrNull;
    if (_active != null) _showEditor();
    // connect() keeps retrying after its first failure; cached sessions remain editable.
    unawaited(_run(client.connect));
  }

  void _openDocument(String id) {
    _requestedDocument = id;
    if (_client?.documents.containsKey(id) == true) {
      _active = id;
      _requestedDocument = null;
      _showEditor();
    }
  }

  void _showEditor() {
    if (!mounted) return;
    if (_capture) {
      setState(() => _capture = false);
      if (_desktop) unawaited(_run(() => DesktopBridge.invoke('editor')));
    } else {
      setState(() {});
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _background =
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached;
    if (state == AppLifecycleState.resumed) {
      unawaited(
        _run(() async {
          final enabled = await AndroidBridge.isEnabled();
          if (mounted) setState(() => _notifications = enabled);
        }),
      );
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    AndroidBridge.onDocumentOpened(null);
    unawaited(_changes?.cancel());
    unawaited(_events?.cancel());
    unawaited(_client?.dispose());
    _address.dispose();
    _code.dispose();
    super.dispose();
  }

  void _message(Object message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message.toString())));
  }

  Future<void> _run(FutureOr<void> Function() action) async {
    try {
      await action();
    } catch (error) {
      _message(error);
    }
  }

  Future<void> _acquire(Future<Uint8List?> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    await _run(() async {
      final bytes = await action();
      if (bytes == null) return;
      final doc = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      _active = doc['id'] as String;
      _requestedDocument = _active;
      _showEditor();
    });
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _captureImage() => _acquire(() async {
    await DesktopBridge.invoke('hide');
    try {
      // Let the compositor remove this window before asking the capture helper.
      await Future<void>.delayed(const Duration(milliseconds: 250));
      return await _client!.request(
        'POST',
        '/v1/capture',
        query: {
          'mode': _mode,
          'delay': '$_delay',
          'pointer': '$_includePointer',
        },
      );
    } finally {
      await DesktopBridge.invoke('show');
    }
  });

  Future<void> _openImage() => _acquire(() async {
    final file = await openFile(
      acceptedTypeGroups: [
        const XTypeGroup(
          label: 'Images',
          extensions: ['png', 'jpg', 'jpeg', 'webp', 'gif', 'bmp'],
        ),
      ],
    );
    if (file == null) return null;
    if (await file.length() > 50 * 1024 * 1024) {
      throw const FormatException('Images must be smaller than 50 MB');
    }
    return _client!.request(
      'POST',
      '/v1/docs',
      query: {'title': file.name},
      body: await file.readAsBytes(),
    );
  });

  Future<void> _export() => _run(() async {
    final doc = _document!;
    final destination = await getSaveLocation(
      suggestedName: 'scribbleshot-${doc.id}.png',
      acceptedTypeGroups: [
        const XTypeGroup(label: 'PNG image', extensions: ['png']),
      ],
    );
    if (destination == null) return;
    final bytes = await _client!.request(
      'GET',
      '/v1/docs/${doc.id}/export.png',
    );
    await XFile.fromData(bytes, mimeType: 'image/png').saveTo(destination.path);
    _message('Exported PNG; the editable session is still open');
  });

  Future<void> _pairCode() => _run(() async {
    final result = jsonDecode(
      utf8.decode(await _client!.request('POST', '/v1/pairing-codes')),
    ) as Map<String, dynamic>;
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Pair your tablet'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'On your tablet, enter this desktop’s Tailscale address and this one-use code.',
            ),
            const SizedBox(height: 20),
            SelectableText(
              result['code'] as String,
              style: const TextStyle(fontSize: 32, letterSpacing: 6),
            ),
            const SizedBox(height: 12),
            const Text('Expires in 5 minutes. Keep the code private.'),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  });

  Future<void> _closeSession() async {
    final doc = _document!;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Close this session on both devices?'),
        content: const Text(
          'Export anything you need first. Closing removes this session from both editors.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Close session'),
          ),
        ],
      ),
    );
    if (confirmed == true) await _run(() => _client!.closeDocument(doc.id));
  }

  @override
  Widget build(BuildContext context) {
    final client = _client;
    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            if (_desktop) _titleBar(),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : client == null
                  ? _setup()
                  : _desktop && _capture
                  ? _capturePanel()
                  : _editor(),
            ),
          ],
        ),
      ),
    );
  }

  Widget _titleBar() => Material(
    color: const Color(0xff2d2d2d),
    child: SizedBox(
      height: 44,
      child: Row(
        children: [
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onPanStart: (_) =>
                  unawaited(_run(() => DesktopBridge.invoke('drag'))),
              child: const Padding(
                padding: EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                child: Text(
                  'ScribbleShot',
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
              ),
            ),
          ),
          IconButton(
            tooltip: 'Minimize',
            onPressed: () => _run(() => DesktopBridge.invoke('minimize')),
            icon: const Icon(Icons.remove, size: 18),
          ),
          if (!_capture)
            IconButton(
              tooltip: 'Maximize or restore',
              onPressed: () => _run(() => DesktopBridge.invoke('maximize')),
              icon: const Icon(Icons.crop_square, size: 16),
            ),
          IconButton(
            tooltip: 'Close window',
            onPressed: () => _run(() => DesktopBridge.invoke('close')),
            icon: const Icon(Icons.close, size: 18),
          ),
        ],
      ),
    ),
  );

  Widget _setup() => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(28),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Icon(Icons.devices, size: 40, color: Color(0xffb49ad8)),
            const SizedBox(height: 16),
            Text(
              _desktop
                  ? 'Connect to your desktop daemon'
                  : 'Pair with your desktop',
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 12),
            Text(
              _desktop ? 'Run scribbleshot serve on this computer.' : 'Connect both devices to Tailscale. On the desktop, choose Pair tablet to get a code.',
            ),
            if (!_desktop) ...[
              const SizedBox(height: 20),
              TextField(
                controller: _address,
                autocorrect: false,
                decoration: const InputDecoration(
                  labelText: 'Desktop address',
                  hintText: 'http://100.64.0.2:7717',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _code,
                keyboardType: TextInputType.number,
                maxLength: 6,
                decoration: const InputDecoration(labelText: 'Pairing code'),
              ),
            ],
            if (_startupError != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Text(
                  _startupError!,
                  style: const TextStyle(color: Color(0xffffb4ab)),
                ),
              ),
            const SizedBox(height: 20),
            FilledButton(
              onPressed: _busy
                  ? null
                  : () async {
                      setState(() {
                        _busy = true;
                        _startupError = null;
                      });
                      try {
                        if (_desktop) {
                          await _load();
                        } else {
                          await _connect(
                            await ConnectionSettings.pair(
                              _address.text,
                              _code.text,
                            ),
                          );
                        }
                      } catch (error) {
                        _startupError = '$error';
                      }
                      if (mounted) setState(() => _busy = false);
                    },
              child: Text(
                _busy
                    ? 'Connecting…'
                    : _desktop
                    ? 'Retry'
                    : 'Pair tablet',
              ),
            ),
          ],
        ),
      ),
    ),
  );

  Widget _connectionStatus() {
    final client = _client!;
    final status = client.connected
        ? 'Connected'
        : client.state == annotation.ConnectionState.connecting
        ? 'Connecting…'
        : 'Offline';
    return Tooltip(
      message:
          client.lastError ??
          'Edits are saved locally and synchronized when connected',
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.circle,
            size: 8,
            color: client.connected
                ? const Color(0xff81bd59)
                : const Color(0xffffbf69),
          ),
          const SizedBox(width: 7),
          Text(status, style: const TextStyle(fontSize: 12)),
          if (client.pendingCount > 0)
            Text(
              ' · ${client.pendingCount} pending',
              style: const TextStyle(fontSize: 12),
            ),
        ],
      ),
    );
  }

  Widget _capturePanel() => SingleChildScrollView(
    padding: const EdgeInsets.all(24),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            const Expanded(
              child: Text(
                'Take a screenshot',
                style: TextStyle(fontSize: 22, fontWeight: FontWeight.w600),
              ),
            ),
            _connectionStatus(),
          ],
        ),
        const SizedBox(height: 8),
        const Text(
          'Capture here. Scribble there.',
          style: TextStyle(color: Color(0xffbcbcbc)),
        ),
        const SizedBox(height: 24),
        Row(
          children: [
            for (final entry in [
              ('region', Icons.crop_free, 'Selection'),
              ('window', Icons.web_asset, 'Window'),
              ('screen', Icons.desktop_windows_outlined, 'Screen'),
            ])
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 3),
                  child: OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 16),
                      backgroundColor: _mode == entry.$1
                          ? const Color(0xff514260)
                          : null,
                      side: BorderSide(
                        color: _mode == entry.$1
                            ? const Color(0xffb49ad8)
                            : const Color(0xff606060),
                      ),
                    ),
                    onPressed: _busy
                        ? null
                        : () => setState(() => _mode = entry.$1),
                    child: Column(
                      children: [
                        Icon(entry.$2, size: 25),
                        const SizedBox(height: 8),
                        Text(entry.$3, maxLines: 1),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 18),
        Row(
          children: [
            const Text('Delay'),
            const SizedBox(width: 10),
            DropdownButton<int>(
              value: _delay,
              items: [
                for (final n in [0, 3, 5, 10])
                  DropdownMenuItem(value: n, child: Text('$n seconds')),
              ],
              onChanged: _busy ? null : (n) => setState(() => _delay = n!),
            ),
            const Spacer(),
            Checkbox(
              value: _includePointer,
              onChanged: _busy
                  ? null
                  : (v) => setState(() => _includePointer = v!),
            ),
            const Text('Include pointer'),
          ],
        ),
        const SizedBox(height: 16),
        FilledButton.icon(
          onPressed: _busy || !_client!.connected ? null : _captureImage,
          icon: const Icon(Icons.screenshot_monitor),
          label: Text(_busy ? 'Working…' : 'Take screenshot', maxLines: 1),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                onPressed: _busy || !_client!.connected ? null : _openImage,
                icon: const Icon(Icons.folder_open),
                label: const Text('Open image', maxLines: 1),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: _busy || !_client!.connected
                    ? null
                    : () => _acquire(
                        () =>
                            _client!.request('POST', '/v1/docs/from-clipboard'),
                      ),
                icon: const Icon(Icons.content_paste),
                label: const Text('Paste image', maxLines: 1),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            TextButton.icon(
              onPressed: _client!.connected ? _pairCode : null,
              icon: const Icon(Icons.tablet_android, size: 18),
              label: const Text('Pair tablet'),
            ),
            const Spacer(),
            if (_client!.documents.isNotEmpty)
              TextButton(
                onPressed: _showEditor,
                child: const Text('Back to editor'),
              ),
          ],
        ),
      ],
    ),
  );

  Widget _editor() {
    final client = _client!, doc = _document;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Material(
          color: const Color(0xff292929),
          child: SizedBox(
            height: 52,
            child: Row(
              children: [
                Expanded(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (final d in client.documents.values)
                          Padding(
                            padding: const EdgeInsets.only(left: 6),
                            child: TextButton(
                              style: TextButton.styleFrom(
                                backgroundColor: d.id == _active
                                    ? const Color(0xff514260)
                                    : null,
                              ),
                              onPressed: () => setState(() => _active = d.id),
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(
                                  maxWidth: 180,
                                ),
                                child: Text(
                                  d.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                if (_desktop)
                  IconButton(
                    tooltip: 'New screenshot',
                    onPressed: () {
                      setState(() => _capture = true);
                      unawaited(_run(() => DesktopBridge.invoke('capture')));
                    },
                    icon: const Icon(Icons.add_photo_alternate_outlined),
                  ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: FilledButton.icon(
                    onPressed:
                        doc != null &&
                            client.connected &&
                            client.pendingCount == 0
                        ? () => _run(() {
                            client.copyToDesktop(doc.id);
                          })
                        : null,
                    icon: const Icon(Icons.copy, size: 18),
                    label: Text(
                      _desktop ? 'Copy image' : 'Copy to Desktop',
                      maxLines: 1,
                    ),
                  ),
                ),
                PopupMenuButton<String>(
                  tooltip: 'Session actions',
                  onSelected: (value) {
                    switch (value) {
                      case 'export':
                        unawaited(_export());
                      case 'pair':
                        unawaited(_pairCode());
                      case 'close':
                        unawaited(_closeSession());
                      case 'notifications':
                        unawaited(
                          _run(() async {
                            if (_notifications) {
                              await AndroidBridge.stop();
                              _notifications = false;
                            } else {
                              _notifications = await AndroidBridge.start();
                            }
                            if (mounted) setState(() {});
                            _message(
                              _notifications
                                  ? 'Background connection enabled. Screen-off delivery still depends on Android and Tailscale.'
                                  : 'Background notifications are off',
                            );
                          }),
                        );
                    }
                  },
                  itemBuilder: (_) => [
                    if (_desktop)
                      PopupMenuItem(
                        value: 'export',
                        enabled:
                            doc != null &&
                            client.connected &&
                            client.pendingCount == 0,
                        child: const Text('Export PNG'),
                      ),
                    if (_desktop)
                      PopupMenuItem(
                        value: 'pair',
                        enabled: client.connected,
                        child: const Text('Pair tablet'),
                      ),
                    if (!_desktop)
                      PopupMenuItem(
                        value: 'notifications',
                        child: Text(
                          _notifications
                              ? 'Disable background connection'
                              : 'Enable background connection',
                        ),
                      ),
                    PopupMenuItem(
                      value: 'close',
                      enabled:
                          doc != null &&
                          client.connected &&
                          client.pendingCount == 0,
                      child: const Text('Close session on both devices'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        if (_desktop) _toolbar(),
        if (!client.connected)
          Material(
            color: const Color(0xff51432d),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      'Offline — strokes stay on this device until reconnect. ${client.lastError ?? ''}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  TextButton(
                    onPressed: () => _run(client.connect),
                    child: const Text('Reconnect'),
                  ),
                ],
              ),
            ),
          ),
        Expanded(
          child: doc == null
              ? const Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.image_outlined,
                        size: 48,
                        color: Color(0xff777777),
                      ),
                      SizedBox(height: 16),
                      Text('Your screenshots will appear here'),
                      SizedBox(height: 8),
                      Text('Capture or open an image on your desktop.'),
                    ],
                  ),
                )
              : FutureBuilder<Uint8List>(
                  key: ValueKey(doc.id),
                  future: _images.putIfAbsent(
                    doc.id,
                    () => client.image(doc.id),
                  ),
                  builder: (context, snapshot) {
                    if (snapshot.hasError) {
                      return Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Text('Could not load the original image'),
                            TextButton(
                              onPressed: () =>
                                  setState(() => _images.remove(doc.id)),
                              child: const Text('Retry'),
                            ),
                          ],
                        ),
                      );
                    }
                    if (!snapshot.hasData) {
                      return const Center(child: CircularProgressIndicator());
                    }
                    return AnnotationCanvas(
                      key: ValueKey(doc.id),
                      document: doc,
                      image: snapshot.data!,
                      strokes: client.visibleStrokes(doc.id),
                      tool: _tool,
                      color: _color,
                      width: _width,
                      fingerDrawing: _finger,
                      previews: [
                        for (final entry in client.previews.entries)
                          if (entry.key.$1 == doc.id) entry.value,
                      ],
                      cursors: [
                        for (final cursor in client.cursors.values)
                          if (cursor['docId'] == doc.id)
                            Offset(
                              (cursor['x'] as num).toDouble(),
                              (cursor['y'] as num).toDouble(),
                            ),
                      ],
                      onStroke: (stroke) async {
                        await client.addStroke(doc.id, stroke);
                      },
                      onErase: (ids) async {
                        await client.erase(doc.id, ids);
                      },
                      onPreview: (stroke) => client.preview(doc.id, stroke),
                      onCancelPreview: (id) => client.cancelPreview(doc.id, id),
                      onCursor: (p) {
                        final now = DateTime.now();
                        if (p == null ||
                            now.difference(_lastCursor).inMilliseconds >= 32) {
                          client.cursor(
                            p == null ? null : doc.id,
                            x: p?.dx ?? 0,
                            y: p?.dy ?? 0,
                            hover: true,
                          );
                          _lastCursor = now;
                        }
                      },
                      onError: _message,
                    );
                  },
                ),
        ),
        if (!_desktop) _toolbar(),
        if (_desktop)
          Material(
            color: const Color(0xff2d2d2d),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(
                children: [
                  _connectionStatus(),
                  const Spacer(),
                  Text(
                    doc == null
                        ? ''
                        : '${doc.width} × ${doc.height} · Original image preserved',
                    style: const TextStyle(
                      fontSize: 12,
                      color: Color(0xffbcbcbc),
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget _toolbar() {
    final client = _client!, doc = _document;
    return Material(
      color: const Color(0xff353535),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          child: Row(
            children: [
              for (final entry in [
                (EditorTool.pen, Icons.edit_outlined, 'Pen'),
                (EditorTool.marker, Icons.brush_outlined, 'Marker'),
                (
                  EditorTool.highlighter,
                  Icons.border_color_outlined,
                  'Highlighter',
                ),
                (EditorTool.eraser, Icons.auto_fix_normal, 'Eraser'),
                (EditorTool.pan, Icons.pan_tool_outlined, 'Pan and zoom'),
              ])
                IconButton(
                  tooltip: entry.$3,
                  isSelected: _tool == entry.$1,
                  style: IconButton.styleFrom(
                    backgroundColor: _tool == entry.$1
                        ? const Color(0xff63517f)
                        : null,
                  ),
                  onPressed: () => setState(() => _tool = entry.$1),
                  icon: Icon(entry.$2, size: 22),
                ),
              const SizedBox(width: 12),
              for (final color in [
                '#e95656ff',
                '#f2d45cff',
                '#6bb7f1ff',
                '#fafafaff',
                '#252525ff',
              ])
                IconButton(
                  tooltip: 'Color ${color.substring(0, 7)}',
                  onPressed: () => setState(() => _color = color),
                  icon: Container(
                    width: 23,
                    height: 23,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: Color(
                        0xff000000 |
                            int.parse(color.substring(1, 7), radix: 16),
                      ),
                      border: Border.all(
                        width: 2,
                        color: color == _color
                            ? Colors.white
                            : const Color(0xff555555),
                      ),
                    ),
                  ),
                ),
              SizedBox(
                width: 110,
                child: Slider(
                  value: _width,
                  min: 1,
                  max: 32,
                  divisions: 31,
                  label: '${_width.round()} px',
                  onChanged: (v) => setState(() => _width = v),
                ),
              ),
              IconButton(
                tooltip: 'Undo',
                onPressed:
                    doc != null &&
                        client.connected &&
                        doc.canUndo &&
                        client.pendingCount == 0
                    ? () => _run(() => client.undo(doc.id))
                    : null,
                icon: const Icon(Icons.undo),
              ),
              IconButton(
                tooltip: 'Redo',
                onPressed:
                    doc != null &&
                        client.connected &&
                        doc.canRedo &&
                        client.pendingCount == 0
                    ? () => _run(() => client.redo(doc.id))
                    : null,
                icon: const Icon(Icons.redo),
              ),
              if (!_desktop) ...[
                IconButton(
                  tooltip: _finger
                      ? 'Disable finger drawing'
                      : 'Enable finger drawing',
                  isSelected: _finger,
                  onPressed: () => setState(() => _finger = !_finger),
                  icon: const Icon(Icons.touch_app_outlined),
                ),
                const SizedBox(width: 8),
                _connectionStatus(),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
