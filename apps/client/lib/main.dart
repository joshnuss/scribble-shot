import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:scribbleshot_annotation/annotation.dart' as annotation;

import 'canvas.dart';
import 'color_picker.dart';
import 'connection.dart';
import 'editor_preferences.dart';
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
  final _closedTabs = <String>{};
  final _mcpDeliveries = <String>{};
  final _receivedDocuments = <String>{};
  final _address = TextEditingController(text: 'http://');
  final _code = TextEditingController();
  final _preferences = EditorPreferences();
  final _brushMenus = {
    for (final tool in [
      EditorTool.pen,
      EditorTool.marker,
      EditorTool.highlighter,
    ])
      tool: MenuController(),
  };
  Timer? _brushTimer;
  bool _adjustingBrush = false;
  String? _startupError, _active, _requestedDocument, _pendingCapture;
  String? _copyRequest, _copyDocument, _copyError;
  Timer? _copyTimer;
  bool _copyPending = false, _copied = false;
  bool _loading = true, _busy = false, _capture = true, _background = false;
  bool _resumeConnection = false;
  bool _notifications = false, _canvasOnly = false, _includePointer = false;
  String _mode = 'screen', _color = '#e95656ff';
  int _delay = 0;
  EditorTool _tool = EditorTool.pen;
  double _canvasScale = 1;
  DateTime _lastCursor = DateTime.fromMillisecondsSinceEpoch(0);

  bool get _desktop => defaultTargetPlatform == TargetPlatform.linux;
  annotation.Document? get _document => _client?.documents[_active];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    AndroidBridge.onDocumentOpened(_openDocument);
    DesktopBridge.onLaunch(_launchCapture);
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      if (_desktop) _pendingCapture ??= await DesktopBridge.initialCapture();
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
    await _run(() => _preferences.load(settings.directory));
    if (!mounted) {
      await client.dispose();
      return;
    }
    _client = client;
    _receivedDocuments.addAll(client.documents.keys);
    var initialWelcome = true;
    _changes = client.changes.listen((_) {
      if (!mounted) return;
      final docs = client.documents;
      if (!client.connected && _copyPending) {
        _finishCopy(
          error: 'Disconnected before the desktop confirmed the copy.',
        );
      }
      _images.removeWhere((id, _) => !docs.containsKey(id));
      _closedTabs.removeWhere((id) => !docs.containsKey(id));
      _mcpDeliveries.removeWhere((id) => !docs.containsKey(id));
      if (docs.containsKey(_requestedDocument)) {
        _closedTabs.remove(_requestedDocument);
        _active = _requestedDocument;
        _requestedDocument = null;
        _showEditor();
      }
      if (!docs.containsKey(_active)) {
        _active = docs.keys
            .where((id) => !_closedTabs.contains(id))
            .firstOrNull;
      }
      setState(() {});
      _captureWhenConnected();
    });
    _events = client.events.listen((event) {
      if (event['type'] == 'welcome') {
        // Restored/reconciled sessions are not fresh arrivals.
        _receivedDocuments.addAll(client.documents.keys);
      }
      if (event['type'] == 'welcome' && initialWelcome) {
        initialWelcome = false;
        if (client.documents.isNotEmpty) {
          _active ??= client.documents.keys
              .where((id) => !_closedTabs.contains(id))
              .firstOrNull;
          if (!_desktop) _showEditor();
        }
      } else if (event['type'] == 'doc_added') {
        final doc = event['document'] as Map<String, dynamic>;
        final fresh = _receivedDocuments.add(doc['id'] as String);
        if (fresh && _background && _notifications) {
          unawaited(
            _run(
              () => AndroidBridge.notifyDocument(
                doc['id'] as String,
                doc['title'] as String,
              ),
            ),
          );
        } else if (fresh && !_desktop && !_background) {
          unawaited(_arrivalSound(client, doc['id'] as String));
        }
        if (event['origin'] == 'mcp') {
          // MCP delivery must not open or raise the desktop editor.
          if (!_desktop) {
            _mcpDeliveries.add(doc['id'] as String);
            _openDocument(doc['id'] as String);
          }
        } else if (_active == null || _capture) {
          _active = doc['id'] as String;
          _showEditor();
        }
      } else if (event['type'] == 'clipboard_result') {
        if (event['requestId'] == _copyRequest) {
          _finishCopy(
            error: event['ok'] == true
                ? null
                : 'Copy failed: ${event['error']}',
          );
        }
      } else if ([
        'client_error',
        'rejected',
        'error',
      ].contains(event['type'])) {
        _message('${event['error'] ?? event['reason'] ?? event['message']}');
      }
    });
    _active = client.documents.keys.firstOrNull;
    if (_active != null && !_desktop) _showEditor();
    // connect() keeps retrying after its first failure; cached sessions remain editable.
    // Actionable failures arrive through client_error; transport retries only
    // update connection state. Do not also queue the thrown error as a snackbar.
    unawaited(client.connect().catchError((Object _) {}));
  }

  Future<void> _arrivalSound(annotation.SyncClient client, String id) async {
    try {
      // Metadata alone is not image receipt. Reuse the editor's verified fetch.
      await _images.putIfAbsent(id, () => client.image(id));
      if (mounted && !_background && client.documents.containsKey(id)) {
        await AndroidBridge.playArrivalSound();
      }
    } catch (_) {
      // Failed image receipt or unavailable system audio must not chime or
      // interrupt editing. Normal image-load errors still appear in the canvas.
    }
  }

  void _launchCapture(String? mode) {
    if (!_desktop || !mounted || _busy) return;
    _pendingCapture = mode;
    setState(() => _capture = true);
    unawaited(_run(() => DesktopBridge.invoke('capture')));
    if (mode == null) unawaited(_run(() => DesktopBridge.invoke('show')));
    _captureWhenConnected();
  }

  void _captureWhenConnected() {
    if (_pendingCapture == null || _busy || _client?.connected != true) return;
    _mode = _pendingCapture!;
    _pendingCapture = null;
    unawaited(_captureImage());
  }

  void _openDocument(String id) {
    _requestedDocument = id;
    if (_client?.documents.containsKey(id) == true) {
      _closedTabs.remove(id);
      _active = id;
      _requestedDocument = null;
      _showEditor();
    }
  }

  void _closeTab(String id) {
    final open = _client!.documents.keys
        .where((id) => !_closedTabs.contains(id))
        .toList();
    final index = open.indexOf(id);
    setState(() {
      _closedTabs.add(id);
      open.remove(id);
      if (_active == id) {
        _active = open.isEmpty
            ? null
            : open[index < open.length ? index : open.length - 1];
      }
    });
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
    if (_background) _resumeConnection = true;
    if (state == AppLifecycleState.resumed) {
      if (_resumeConnection) {
        _resumeConnection = false;
        unawaited(_client?.resume().catchError((Object _) {}));
      }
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
    DesktopBridge.onLaunch(null);
    _copyTimer?.cancel();
    _brushTimer?.cancel();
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

  void _copyImage(String docId) => unawaited(
    _run(() {
      final request = _client!.copyToDesktop(docId);
      _copyTimer?.cancel();
      setState(() {
        _copyRequest = request;
        _copyDocument = docId;
        _copyPending = true;
        _copied = false;
        _copyError = null;
      });
      _copyTimer = Timer(const Duration(seconds: 30), () {
        _finishCopy(
          error: 'The desktop has not confirmed the copy. You can retry.',
        );
      });
    }),
  );

  void _finishCopy({String? error}) {
    if (!mounted) return;
    _copyTimer?.cancel();
    setState(() {
      _copyPending = false;
      _copied = error == null;
      _copyError = error;
    });
    if (_copied) {
      _copyTimer = Timer(const Duration(seconds: 2), () {
        if (mounted) setState(() => _copied = false);
      });
    }
  }

  Future<void> _returnImage(String docId) async {
    _copyTimer?.cancel();
    setState(() {
      _copyRequest = null;
      _copyDocument = docId;
      _copyPending = true;
      _copied = false;
      _copyError = null;
    });
    try {
      final result = await _client!.returnToAssistant(docId);
      _finishCopy(
        error: result['clipboardCopied'] == true
            ? null
            : result['clipboardError'] as String? ??
                  'Desktop copy was not confirmed',
      );
    } catch (error) {
      _finishCopy(error: error.toString());
    }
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

  Future<void> _deleteSession() async {
    final doc = _document!;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete this image on both devices?'),
        content: const Text(
          'Export anything you need first. This removes the image and its annotations from both editors.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete image'),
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
      bottomNavigationBar:
          !_desktop && !_canvasOnly && !_loading && client != null
          ? SafeArea(top: false, child: _toolbar())
          : null,
      floatingActionButton: !_desktop && _canvasOnly
          ? FloatingActionButton.extended(
              tooltip: 'Show controls',
              onPressed: () => setState(() => _canvasOnly = false),
              icon: const Icon(Icons.fullscreen_exit),
              label: const Text('Show controls'),
            )
          : null,
      floatingActionButtonLocation: FloatingActionButtonLocation.startFloat,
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

  Widget _titleBar() => _capture && _client != null && !_loading
      ? _captureHeader()
      : Material(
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
                      padding: EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 12,
                      ),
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
                    onPressed: () =>
                        _run(() => DesktopBridge.invoke('maximize')),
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
        ? 'Reconnecting…'
        : 'Disconnected';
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

  Widget _captureHeader() => Container(
    height: 58,
    decoration: const BoxDecoration(
      color: Color(0xff2d2d2d),
      border: Border(bottom: BorderSide(color: Color(0xff484848))),
    ),
    padding: const EdgeInsets.symmetric(horizontal: 12),
    child: Row(
      children: [
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: const Color(0xff6db33f),
            foregroundColor: const Color(0xff111111),
            padding: const EdgeInsets.symmetric(horizontal: 12),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(4),
            ),
          ),
          onPressed: _busy || !_client!.connected ? null : _captureImage,
          child: Text(_busy ? 'Working…' : 'Take Screenshot', maxLines: 1),
        ),
        Expanded(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onPanStart: (_) =>
                unawaited(_run(() => DesktopBridge.invoke('drag'))),
            child: const SizedBox.expand(),
          ),
        ),
        PopupMenuButton<String>(
          tooltip: 'Capture menu',
          icon: const Icon(Icons.menu, size: 20, color: Color(0xffaaaaaa)),
          onSelected: (action) {
            if (action == 'pair') unawaited(_pairCode());
            if (action == 'editor') _showEditor();
          },
          itemBuilder: (_) => [
            PopupMenuItem(enabled: false, child: _connectionStatus()),
            PopupMenuItem(
              value: 'pair',
              enabled: _client!.connected,
              child: const Text('Pair tablet'),
            ),
            if (_client!.documents.isNotEmpty)
              const PopupMenuItem(
                value: 'editor',
                child: Text('Back to editor'),
              ),
          ],
        ),
        IconButton(
          tooltip: 'Minimize',
          onPressed: () => _run(() => DesktopBridge.invoke('minimize')),
          icon: const Icon(Icons.remove, size: 20, color: Color(0xffaaaaaa)),
        ),
        IconButton(
          tooltip: 'Close window',
          onPressed: () => _run(() => DesktopBridge.invoke('close')),
          icon: const Icon(Icons.close, size: 20, color: Color(0xffaaaaaa)),
        ),
      ],
    ),
  );

  Widget _capturePanel() => Material(
    color: const Color(0xff353535),
    child: SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(30, 28, 30, 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text('Capture Area'),
          const SizedBox(height: 10),
          Container(
            height: 104,
            clipBehavior: Clip.antiAlias,
            decoration: BoxDecoration(
              border: Border.all(color: const Color(0xff222222)),
              borderRadius: BorderRadius.circular(4),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final entry in [
                  ('screen', Icons.desktop_windows_outlined, 'Screen'),
                  ('window', Icons.web_asset_outlined, 'Window'),
                  ('region', Icons.crop_free, 'Selection'),
                ])
                  Expanded(
                    child: MergeSemantics(
                      child: Semantics(
                        selected: _mode == entry.$1,
                        child: Container(
                          decoration: BoxDecoration(
                            border: entry.$1 == 'region'
                                ? null
                                : const Border(
                                    right: BorderSide(color: Color(0xff262626)),
                                  ),
                          ),
                          child: TextButton(
                            style: TextButton.styleFrom(
                              foregroundColor: const Color(0xffe6e6e6),
                              backgroundColor: _mode == entry.$1
                                  ? const Color(0xff8c6ec6)
                                  : const Color(0xff414141),
                              shape: const RoundedRectangleBorder(),
                              padding: EdgeInsets.zero,
                            ),
                            onPressed: _busy
                                ? null
                                : () => setState(() => _mode = entry.$1),
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Icon(entry.$2, size: 28),
                                const SizedBox(height: 10),
                                Text(entry.$3, maxLines: 1),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 22),
          Container(
            decoration: BoxDecoration(
              color: const Color(0xff3b3b3b),
              border: Border.all(color: const Color(0xff252525)),
              borderRadius: BorderRadius.circular(4),
            ),
            child: Column(
              children: [
                SizedBox(
                  height: 50,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 15),
                    child: Row(
                      children: [
                        const Expanded(child: Text('Show Pointer')),
                        Transform.scale(
                          scale: .75,
                          alignment: Alignment.centerRight,
                          child: Switch(
                            value: _includePointer,
                            activeTrackColor: const Color(0xff8c6ec6),
                            inactiveTrackColor: const Color(0xff606060),
                            inactiveThumbColor: const Color(0xffdddddd),
                            trackOutlineColor: const WidgetStatePropertyAll(
                              Colors.transparent,
                            ),
                            onChanged: _busy
                                ? null
                                : (v) => setState(() => _includePointer = v),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const Divider(height: 1, color: Color(0xff2a2a2a)),
                SizedBox(
                  height: 60,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 15),
                    child: Row(
                      children: [
                        const Expanded(child: Text('Delay in Seconds')),
                        Container(
                          height: 36,
                          decoration: BoxDecoration(
                            border: Border.all(color: const Color(0xff2a2a2a)),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Row(
                            children: [
                              SizedBox(
                                width: 36,
                                child: Center(child: Text('$_delay')),
                              ),
                              IconButton(
                                tooltip: 'Decrease delay',
                                constraints: const BoxConstraints.tightFor(
                                  width: 36,
                                  height: 36,
                                ),
                                padding: EdgeInsets.zero,
                                onPressed: _busy || _delay == 0
                                    ? null
                                    : () => setState(() => _delay--),
                                icon: const Icon(Icons.remove, size: 22),
                              ),
                              IconButton(
                                tooltip: 'Increase delay',
                                constraints: const BoxConstraints.tightFor(
                                  width: 36,
                                  height: 36,
                                ),
                                padding: EdgeInsets.zero,
                                onPressed: _busy || _delay == 10
                                    ? null
                                    : () => setState(() => _delay++),
                                icon: const Icon(Icons.add, size: 22),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              TextButton.icon(
                style: TextButton.styleFrom(
                  foregroundColor: const Color(0xffe6e6e6),
                ),
                onPressed: _busy || !_client!.connected ? null : _openImage,
                icon: const Icon(Icons.folder_open, size: 18),
                label: const Text('Open image…', maxLines: 1),
              ),
              const SizedBox(width: 10),
              TextButton.icon(
                style: TextButton.styleFrom(
                  foregroundColor: const Color(0xffe6e6e6),
                ),
                onPressed: _busy || !_client!.connected
                    ? null
                    : () => _acquire(
                        () =>
                            _client!.request('POST', '/v1/docs/from-clipboard'),
                      ),
                icon: const Icon(Icons.content_paste, size: 18),
                label: const Text('Paste image', maxLines: 1),
              ),
            ],
          ),
        ],
      ),
    ),
  );

  Widget _editor() {
    final client = _client!, doc = _document;
    final copying = _copyDocument == doc?.id && _copyPending;
    final copied = _copyDocument == doc?.id && _copied;
    final copyError = _copyDocument == doc?.id ? _copyError : null;
    final annotationReturn = doc?.annotationReturn;
    final returning = annotationReturn != null;
    final returned = annotationReturn?.status == 'delivered';
    final returnPending = annotationReturn?.status == 'pending';
    final automaticReturn =
        returned || annotationReturn?.destinationBound == true;
    final manualReplyHelp = returnPending
        ? 'Reply saved. Ask the originating assistant to retrieve it; automatic return is not connected.'
        : 'Automatic return is not connected. Save a reply, then ask the originating assistant to retrieve it.';
    final returnHelp = returned
        ? 'Revision ${annotationReturn!.revision} was delivered to the originating assistant. Later edits are not included.'
        : !automaticReturn
        ? manualReplyHelp
        : returnPending
        ? 'Revision ${annotationReturn!.revision} is saved, awaiting receipt confirmation from the originating assistant.'
        : 'Copy to the desktop clipboard and return this revision only to the assistant that sent it';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_desktop || !_canvasOnly)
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
                          for (final d in client.documents.values.where(
                            (d) => !_closedTabs.contains(d.id),
                          ))
                            Padding(
                              padding: const EdgeInsets.only(left: 6),
                              child: Container(
                                decoration: BoxDecoration(
                                  color: d.id == _active
                                      ? const Color(0xff514260)
                                      : null,
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    TextButton(
                                      onPressed: () =>
                                          setState(() => _active = d.id),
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
                                    IconButton(
                                      tooltip: 'Close tab: ${d.title}',
                                      onPressed: () => _closeTab(d.id),
                                      icon: const Icon(Icons.close, size: 18),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  if (_closedTabs.isNotEmpty)
                    PopupMenuButton<String>(
                      tooltip: 'Closed tabs',
                      icon: const Icon(Icons.history),
                      onSelected: _openDocument,
                      itemBuilder: (_) => [
                        for (final d in client.documents.values.where(
                          (d) => _closedTabs.contains(d.id),
                        ))
                          PopupMenuItem(value: d.id, child: Text(d.title)),
                      ],
                    ),
                  if (_desktop)
                    IconButton(
                      tooltip: 'New screenshot',
                      onPressed: () => _launchCapture(null),
                      icon: const Icon(Icons.add_photo_alternate_outlined),
                    ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    child: Semantics(
                      liveRegion: true,
                      child: Tooltip(
                        message:
                            copyError ??
                            (returning
                                ? returnHelp
                                : 'Copy the annotated image to the desktop clipboard'),
                        child: FilledButton.icon(
                          key: const ValueKey('copy-to-desktop'),
                          style: FilledButton.styleFrom(
                            minimumSize: Size(_desktop ? 150 : 185, 40),
                            disabledForegroundColor: returned || returnPending
                                ? const Color(0xffeeeeee)
                                : null,
                          ),
                          onPressed:
                              doc != null &&
                                  client.connected &&
                                  client.pendingCount == 0 &&
                                  !_copyPending &&
                                  (!(returned || returnPending) ||
                                      copyError != null)
                              ? () => returning
                                    ? unawaited(_returnImage(doc.id))
                                    : _copyImage(doc.id)
                              : null,
                          icon: Icon(
                            copying
                                ? Icons.hourglass_top
                                : returned || (!returning && copied)
                                ? Icons.check
                                : copyError != null
                                ? Icons.error_outline
                                : returnPending
                                ? automaticReturn
                                      ? Icons.schedule
                                      : Icons.save_outlined
                                : returning
                                ? Icons.reply
                                : Icons.copy,
                            size: 18,
                          ),
                          label: Text(
                            copying
                                ? returning
                                      ? automaticReturn
                                            ? 'Returning…'
                                            : 'Saving reply…'
                                      : 'Copying…'
                                : returning
                                ? copyError != null
                                      ? automaticReturn
                                            ? 'Retry return'
                                            : 'Retry save'
                                      : returned
                                      ? 'Returned'
                                      : returnPending
                                      ? automaticReturn
                                            ? 'Return pending'
                                            : 'Reply saved'
                                      : automaticReturn
                                      ? 'Return to assistant'
                                      : 'Save reply'
                                : copied
                                ? 'Copied'
                                : copyError != null
                                ? 'Retry copy'
                                : _desktop
                                ? 'Copy image'
                                : 'Copy to Desktop',
                            maxLines: 1,
                          ),
                        ),
                      ),
                    ),
                  ),
                  PopupMenuButton<String>(
                    tooltip: 'Session actions',
                    onSelected: (value) {
                      switch (value) {
                        case 'copy':
                          _copyImage(doc!.id);
                        case 'export':
                          unawaited(_export());
                        case 'pair':
                          unawaited(_pairCode());
                        case 'delete':
                          unawaited(_deleteSession());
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
                      if (returning)
                        PopupMenuItem(
                          value: 'copy',
                          enabled:
                              client.connected &&
                              client.pendingCount == 0 &&
                              !_copyPending,
                          child: const Text('Copy image to Desktop'),
                        ),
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
                        value: 'delete',
                        enabled:
                            doc != null &&
                            client.connected &&
                            client.pendingCount == 0,
                        child: const Text('Delete image on both devices'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        if (returning && !automaticReturn && (_desktop || !_canvasOnly))
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Text(manualReplyHelp, style: const TextStyle(fontSize: 13)),
          ),
        if (_desktop) _toolbar(),
        if (!client.connected && (_desktop || !_canvasOnly))
          Material(
            color: const Color(0xff51432d),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '${client.state == annotation.ConnectionState.connecting ? 'Reconnecting…' : 'Disconnected'} — edits are saved on this device. ${client.lastError ?? ''}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  TextButton(
                    onPressed: () => client.connect().catchError((Object _) {}),
                    child: const Text('Reconnect'),
                  ),
                ],
              ),
            ),
          ),
        Expanded(
          key: const ValueKey('editor-canvas'),
          child: doc == null
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.image_outlined,
                        size: 48,
                        color: Color(0xff777777),
                      ),
                      const SizedBox(height: 16),
                      Text(
                        _closedTabs.isEmpty
                            ? 'Your screenshots will appear here'
                            : 'No open tabs',
                      ),
                      const SizedBox(height: 8),
                      Text(
                        _closedTabs.isEmpty
                            ? 'Capture or open an image on your desktop.'
                            : 'Reopen an image from Closed tabs.',
                      ),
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
                      onImageReady: () {
                        if (!_desktop &&
                            !_background &&
                            _active == doc.id &&
                            client.connected &&
                            _mcpDeliveries.remove(doc.id)) {
                          client.documentOpened(doc.id);
                        }
                      },
                      strokes: client.visibleStrokes(doc.id),
                      tool: _tool,
                      color: _color,
                      width: _preferences.widths[_tool] ?? 4,
                      onScaleChanged: (scale) {
                        if (_canvasScale != scale) {
                          setState(() => _canvasScale = scale);
                        }
                      },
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
                        _preferences.recordStroke(stroke.color);
                        if (mounted) setState(() {});
                        unawaited(_run(_preferences.save));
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

  void _selectColor(String color) {
    setState(() {
      _color = color;
      _preferences.selectColor(color);
    });
    unawaited(_run(_preferences.save));
  }

  Future<void> _pickColor() async {
    await showEditorColorPicker(
      context,
      current: _color,
      recent: _preferences.recent,
      onChanged: _selectColor,
    );
  }

  void _hideBrushAfterIdle() {
    _brushTimer?.cancel();
    if (_adjustingBrush) return;
    _brushTimer = Timer(const Duration(seconds: 2), () {
      for (final menu in _brushMenus.values) {
        menu.close();
      }
    });
  }

  void _toolSettings(EditorTool tool) {
    setState(() => _tool = tool);
    for (final entry in _brushMenus.entries) {
      if (entry.key != tool) entry.value.close();
    }
    _brushMenus[tool]?.open();
    _hideBrushAfterIdle();
  }

  Widget _toolButton(EditorTool tool, IconData icon, String label) {
    final button = IconButton(
      tooltip: label,
      isSelected: _tool == tool,
      style: IconButton.styleFrom(
        backgroundColor: _tool == tool ? const Color(0xff63517f) : null,
      ),
      onPressed: () => _toolSettings(tool),
      icon: Icon(icon, size: 22),
    );
    final controller = _brushMenus[tool];
    if (controller == null) return button;
    final visibleWidth =
        imageStrokeWidth(_preferences.widths[tool]!, _canvasScale) *
        _canvasScale;
    return MenuAnchor(
      controller: controller,
      consumeOutsideTap: false,
      style: const MenuStyle(padding: WidgetStatePropertyAll(EdgeInsets.zero)),
      menuChildren: [
        Listener(
          onPointerDown: (_) {
            _adjustingBrush = true;
            _brushTimer?.cancel();
          },
          onPointerUp: (_) {
            _adjustingBrush = false;
            _hideBrushAfterIdle();
          },
          onPointerCancel: (_) {
            _adjustingBrush = false;
            _hideBrushAfterIdle();
          },
          child: SizedBox(
            key: const ValueKey('brush-thickness'),
            width: 276,
            height: 48,
            child: Row(
              children: [
                const SizedBox(width: 10),
                SizedBox(
                  width: 64,
                  height: 40,
                  child: Tooltip(
                    message: 'On-screen width at full pressure',
                    child: CustomPaint(
                      painter: StrokePainter(
                        strokes: [
                          annotation.Stroke(
                            id: 'preview',
                            tool: annotation.Brush.values.byName(tool.name),
                            color: _color,
                            width: visibleWidth,
                            points: const [
                              annotation.Sample(16, 20, 1),
                              annotation.Sample(48, 20, 1),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                Expanded(
                  child: Slider(
                    semanticFormatterCallback: (value) =>
                        '${value.round()} pixels',
                    value: _preferences.widths[tool]!,
                    min: 1,
                    max: 32,
                    divisions: 31,
                    onChanged: (value) {
                      setState(() => _preferences.widths[tool] = value);
                      _hideBrushAfterIdle();
                      unawaited(_run(_preferences.save));
                    },
                  ),
                ),
                SizedBox(
                  width: 52,
                  child: Text(
                    '${visibleWidth.toStringAsFixed(1).replaceFirst(RegExp(r'\.0$'), '')} px',
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
      child: button,
    );
  }

  Widget _toolbar() {
    final client = _client!, doc = _document;
    return SizedBox(
      height: 58,
      child: Material(
        color: const Color(0xff353535),
        child: Row(
          children: [
            Expanded(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 5,
                  ),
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
                        (
                          EditorTool.pan,
                          Icons.pan_tool_outlined,
                          'Pan and zoom',
                        ),
                      ])
                        _toolButton(entry.$1, entry.$2, entry.$3),
                      IconButton(
                        tooltip: 'Tool settings',
                        onPressed: _preferences.widths.containsKey(_tool)
                            ? () => _toolSettings(_tool)
                            : null,
                        icon: const Icon(Icons.tune, size: 22),
                      ),
                      const SizedBox(width: 12),
                      for (final color in _preferences.quickColors)
                        IconButton(
                          tooltip: 'Color ${color.substring(0, 7)}',
                          onPressed: () => _selectColor(color),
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
                      IconButton(
                        tooltip: 'More colors',
                        onPressed: _pickColor,
                        icon: Badge(
                          backgroundColor: Color(
                            0xff000000 |
                                int.parse(_color.substring(1, 7), radix: 16),
                          ),
                          child: const Icon(Icons.palette_outlined),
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
                    ],
                  ),
                ),
              ),
            ),
            if (!_desktop) ...[
              IconButton(
                tooltip: 'Hide controls',
                onPressed: () => setState(() => _canvasOnly = true),
                icon: const Icon(Icons.fullscreen),
              ),
              Padding(
                padding: const EdgeInsets.only(left: 8, right: 16),
                child: _connectionStatus(),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
