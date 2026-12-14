import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:path_provider/path_provider.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'server.dart';

void main() {
  // Initialize port for communication between TaskHandler and UI.
  FlutterForegroundTask.initCommunicationPort();
  runApp(const ConnectlyApp());
}

// The callback function should always be a top-level or static function.
@pragma('vm:entry-point')
void startCallback() {
  FlutterForegroundTask.setTaskHandler(ConnectlyTaskHandler());
}

/// Minimal handler: the foreground service keeps this process at elevated
/// priority while a sharing session runs (the HTTP server itself lives in
/// the main isolate). Periodic events only refresh the notification.
class ConnectlyTaskHandler extends TaskHandler {
  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {}

  @override
  void onRepeatEvent(DateTime timestamp) {}

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {}
}

/// Receive writer that streams uploaded bytes into the public Downloads
/// collection (Download/Connectly) via the platform MediaStore channel
/// implemented in MainActivity.kt — the same place browser downloads land.
class _MediaStoreReceiveWriter implements ReceiveFileWriter {
  static const _channel = MethodChannel('connectly/downloads');
  static const _relativePath = 'Download/Connectly';

  final String _displayName;
  String? _id;

  _MediaStoreReceiveWriter(this._displayName);

  Future<void> _ensureStarted() async {
    if (_id != null) return;
    _id = await _channel.invokeMethod<String>('begin', {
      'displayName': _displayName,
      'relativePath': _relativePath,
      'mimeType': _mimeFor(_displayName),
    });
  }

  @override
  Future<void> add(List<int> data) async {
    await _ensureStarted();
    await _channel.invokeMethod<void>('write', {
      'id': _id,
      'bytes': Uint8List.fromList(data),
    });
  }

  @override
  Future<String> close() async {
    await _ensureStarted();
    final result = await _channel.invokeMethod<Map<dynamic, dynamic>>(
      'finish',
      {'id': _id},
    );
    final name = result?['displayName'] as String?;
    return (name == null || name.isEmpty) ? _displayName : name;
  }

  @override
  Future<void> abort() async {
    final id = _id;
    if (id == null) return;
    try {
      await _channel.invokeMethod<void>('abort', {'id': id});
    } catch (_) {}
  }

  static String _mimeFor(String name) {
    final lower = name.toLowerCase();
    if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
    if (lower.endsWith('.png')) return 'image/png';
    if (lower.endsWith('.gif')) return 'image/gif';
    if (lower.endsWith('.webp')) return 'image/webp';
    if (lower.endsWith('.mp4')) return 'video/mp4';
    if (lower.endsWith('.mkv')) return 'video/x-matroska';
    if (lower.endsWith('.3gp')) return 'video/3gpp';
    if (lower.endsWith('.mp3')) return 'audio/mpeg';
    if (lower.endsWith('.wav')) return 'audio/x-wav';
    if (lower.endsWith('.pdf')) return 'application/pdf';
    if (lower.endsWith('.txt')) return 'text/plain';
    if (lower.endsWith('.zip')) return 'application/zip';
    if (lower.endsWith('.json')) return 'application/json';
    if (lower.endsWith('.apk')) {
      return 'application/vnd.android.package-archive';
    }
    return 'application/octet-stream';
  }
}

class ConnectlyApp extends StatelessWidget {
  const ConnectlyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Connectly',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF267750)),
        useMaterial3: true,
      ),
      home: const ConnectlyHomePage(),
    );
  }
}

class ConnectlyHomePage extends StatefulWidget {
  const ConnectlyHomePage({super.key});

  @override
  State<ConnectlyHomePage> createState() => _ConnectlyHomePageState();
}

class _ConnectlyHomePageState extends State<ConnectlyHomePage> {
  static const _green = Color(0xFF267750);

  final ConnectlyServer _server = ConnectlyServer();
  TransferMode _mode = TransferMode.receive;
  SessionInfo? _session;
  List<PlatformFile> _selected = const [];
  List<FileInfo> _received = const [];
  ProgressInfo? _progress;
  bool _phoneConnected = false;
  bool _busy = false;
  bool _copied = false;
  String? _error;
  Timer? _pollTimer;

  bool get _sessionActive => _session != null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _initForegroundService());
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _server.stop();
    super.dispose();
  }

  // ---- Foreground service (Android only; keeps the server process alive) ----

  void _initForegroundService() {
    if (!Platform.isAndroid) return;
    try {
      FlutterForegroundTask.init(
        androidNotificationOptions: AndroidNotificationOptions(
          channelId: 'connectly_transfer',
          channelName: 'Connectly transfer',
          channelDescription:
              'Shown while a Connectly sharing session is running.',
          onlyAlertOnce: true,
        ),
        iosNotificationOptions: const IOSNotificationOptions(
          showNotification: false,
          playSound: false,
        ),
        foregroundTaskOptions: ForegroundTaskOptions(
          eventAction: ForegroundTaskEventAction.repeat(30000),
          autoRunOnBoot: false,
          autoRunOnMyPackageReplaced: false,
          allowWakeLock: true,
          allowWifiLock: true,
        ),
      );
    } catch (_) {
      // Foreground service is best-effort; the server still runs in-app.
    }
  }

  Future<void> _startForegroundService() async {
    if (!Platform.isAndroid) return;
    try {
      final permission = await FlutterForegroundTask.checkNotificationPermission();
      if (permission != NotificationPermission.granted) {
        await FlutterForegroundTask.requestNotificationPermission();
      }
      if (await FlutterForegroundTask.isRunningService) return;
      await FlutterForegroundTask.startService(
        serviceId: 256,
        notificationTitle: 'Connectly sharing',
        notificationText: 'Transfer server is running',
        callback: startCallback,
        serviceTypes: const [ForegroundServiceTypes.dataSync],
      );
    } catch (_) {
      // Best-effort only.
    }
  }

  Future<void> _stopForegroundService() async {
    if (!Platform.isAndroid) return;
    try {
      await FlutterForegroundTask.stopService();
    } catch (_) {}
  }

  // ---- Session control ----

  Future<void> _chooseFiles() async {
    if (_busy || _sessionActive) return;
    setState(() => _error = null);
    try {
      final files = await FilePicker.pickFiles(type: FileType.any);
      if (files.isEmpty) return;
      setState(() => _selected = files);
    } catch (e) {
      setState(() => _error = 'Could not open the file picker: $e');
    }
  }

  Future<String?> _baseReceiveDirectory() async {
    try {
      final external = await getExternalStorageDirectory();
      if (external != null) return external.path;
    } catch (_) {}
    final docs = await getApplicationDocumentsDirectory();
    return docs.path;
  }

  Future<void> _start() async {
    if (_busy || _sessionActive) return;
    if (_mode == TransferMode.send && _selected.isEmpty) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final sharedFiles = <SharedFile>[];
      if (_mode == TransferMode.send) {
        for (final pf in _selected) {
          final path = pf.path;
          final size = pf.lengthSync() ?? await pf.length() ?? 0;
          sharedFiles.add(
            SharedFile(
              name: pf.name,
              size: size,
              openRead: () =>
                  path != null ? File(path).openRead() : pf.xFile.openRead(),
            ),
          );
        }
      }
      final useMediaStore =
          _mode == TransferMode.receive && Platform.isAndroid;
      final baseDir = _mode == TransferMode.receive && !useMediaStore
          ? await _baseReceiveDirectory()
          : null;
      final session = await _server.start(
        mode: _mode,
        sharedFiles: sharedFiles,
        baseReceiveDirectory: baseDir,
        openReceiveWriter: useMediaStore
            ? (name) async => _MediaStoreReceiveWriter(name)
            : null,
      );
      await _startForegroundService();
      _pollTimer = Timer.periodic(
        const Duration(milliseconds: 500),
        (_) => _refreshFromServer(),
      );
      setState(() {
        _session = session;
        _phoneConnected = false;
        _progress = null;
        _received = const [];
      });
    } catch (e) {
      try {
        await _server.stop();
      } catch (_) {}
      setState(() => _error = 'Could not start sharing: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _stop() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      _pollTimer?.cancel();
      _pollTimer = null;
      await _server.stop();
      await _stopForegroundService();
      if (mounted) {
        setState(() {
          _session = null;
          _progress = null;
          _phoneConnected = false;
          _received = const [];
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = 'Could not stop sharing: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _refreshFromServer() {
    if (!mounted) return;
    final snap = _server.progressSnapshot();
    final visibleProgress = snap != null &&
            (snap.active ||
                (snap.bytesTotal > 0 && snap.bytesDone >= snap.bytesTotal))
        ? snap
        : null;
    setState(() {
      _progress = visibleProgress;
      _phoneConnected = _server.phoneConnected;
      if (_mode == TransferMode.receive) {
        _received = List.of(_server.receivedFiles);
      }
    });
  }

  Future<void> _copyLink() async {
    final session = _session;
    if (session == null) return;
    try {
      await Clipboard.setData(ClipboardData(text: session.url));
      setState(() => _copied = true);
      Future.delayed(const Duration(seconds: 2), () {
        if (mounted) setState(() => _copied = false);
      });
    } catch (e) {
      setState(() => _error = 'Could not copy the link: $e');
    }
  }

  Future<void> _selectMode(TransferMode next) async {
    if (_mode == next || _busy) return;
    if (_sessionActive) await _stop();
    setState(() {
      _mode = next;
      _error = null;
    });
  }

  static String formatSize(int size) {
    if (size < 1024) return '$size B';
    if (size < 1024 * 1024) return '${(size / 1024).toStringAsFixed(1)} KB';
    if (size < 1024 * 1024 * 1024) {
      return '${(size / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(size / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
  }

  static String formatEta(int seconds) {
    if (seconds < 60) return '${seconds < 1 ? 1 : seconds}s left';
    return '${seconds ~/ 60}m ${(seconds % 60).toString().padLeft(2, '0')}s left';
  }

  @override
  Widget build(BuildContext context) {
    final session = _session;
    return Scaffold(
      appBar: AppBar(
        title: const Text('connectly'),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: Chip(
              avatar: Icon(
                Icons.circle,
                size: 10,
                color: _sessionActive ? const Color(0xFF38A273) : Colors.grey,
              ),
              label: Text(_sessionActive ? 'Ready to connect' : 'On this device'),
            ),
          ),
        ],
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                'Files move better when they\u2019re together.',
                style: TextStyle(fontSize: 28, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 8),
              const Text(
                'Send directly between devices on the same Wi-Fi. No accounts, cables, or cloud uploads.',
                style: TextStyle(color: Colors.black54),
              ),
              const SizedBox(height: 20),
              SegmentedButton<TransferMode>(
                segments: const [
                  ButtonSegment(
                    value: TransferMode.receive,
                    label: Text('Receive'),
                    icon: Icon(Icons.arrow_downward),
                  ),
                  ButtonSegment(
                    value: TransferMode.send,
                    label: Text('Send'),
                    icon: Icon(Icons.arrow_upward),
                  ),
                ],
                selected: {_mode},
                onSelectionChanged: _busy
                    ? null
                    : (selection) => _selectMode(selection.first),
              ),
              const SizedBox(height: 20),
              if (_mode == TransferMode.receive) ...[
                const Text(
                  'PHONE TO PC',
                  style: TextStyle(
                    color: _green,
                    fontSize: 11,
                    letterSpacing: 1.2,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 6),
                const Text(
                  'Receive files',
                  style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700),
                ),
                const Text(
                  'Let another device send files straight to this phone.',
                  style: TextStyle(color: Colors.black54),
                ),
                if (session?.saveDirectory != null) ...[
                  const SizedBox(height: 12),
                  Text(
                    'Saving to: ${session!.saveDirectory}',
                    style: const TextStyle(fontSize: 12, color: Colors.black54),
                  ),
                ],
                if (_received.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Text(
                    'Received this session (${_received.length})',
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  for (final f in _received)
                    ListTile(
                      dense: true,
                      leading: const Icon(Icons.arrow_downward, size: 18),
                      title: Text(f.name),
                      trailing: Text(formatSize(f.size)),
                    ),
                ],
              ] else ...[
                const Text(
                  'PC TO PHONE',
                  style: TextStyle(
                    color: _green,
                    fontSize: 11,
                    letterSpacing: 1.2,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 6),
                const Text(
                  'Send files',
                  style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700),
                ),
                const Text(
                  'Pick files on this phone, then let another device download them.',
                  style: TextStyle(color: Colors.black54),
                ),
                const SizedBox(height: 12),
                OutlinedButton.icon(
                  onPressed: _busy || _sessionActive ? null : _chooseFiles,
                  icon: const Icon(Icons.add),
                  label: const Text('Choose files'),
                ),
                if (_selected.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text(
                    'Selected files (${_selected.length})',
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  for (final pf in _selected)
                    ListTile(
                      dense: true,
                      leading: const Icon(Icons.arrow_upward, size: 18),
                      title: Text(pf.name),
                      trailing: Text(
                        pf.lengthSync() != null
                            ? formatSize(pf.lengthSync()!)
                            : '',
                      ),
                    ),
                ],
              ],
              if (_progress != null) ...[
                const SizedBox(height: 16),
                _buildProgressBox(_progress!),
              ],
              const SizedBox(height: 16),
              if (_sessionActive)
                OutlinedButton(
                  onPressed: _busy ? null : _stop,
                  child: const Text('Stop sharing'),
                )
              else
                ElevatedButton(
                  onPressed: _busy ||
                          (_mode == TransferMode.send && _selected.isEmpty)
                      ? null
                      : _start,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: _green,
                    foregroundColor: Colors.white,
                  ),
                  child: Text(
                    _busy
                        ? 'Starting…'
                        : _mode == TransferMode.receive
                            ? 'Start receiving'
                            : 'Start sharing',
                  ),
                ),
              const SizedBox(height: 20),
              _buildQrPanel(session),
              if (_error != null) ...[
                const SizedBox(height: 16),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: const Color(0xFFFFF8F7),
                    border: Border.all(color: const Color(0xFFF0D7D4)),
                    borderRadius: BorderRadius.circular(11),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          _error!,
                          style: const TextStyle(color: Color(0xFF9B4139)),
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.close, size: 18),
                        onPressed: () => setState(() => _error = null),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildProgressBox(ProgressInfo progress) {
    final percent = progress.bytesTotal == 0
        ? 0.0
        : (progress.percent / 100).clamp(0.0, 1.0);
    final etaText = progress.etaSeconds != null
        ? formatEta(progress.etaSeconds!)
        : (progress.bytesTotal > 0 &&
                progress.bytesDone >= progress.bytesTotal
            ? 'done'
            : 'estimating…');
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFFF8FBF8),
        border: Border.all(color: const Color(0xFFE2EBE4)),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '${progress.direction == 'upload' ? 'Receiving' : 'Sending'}: ${progress.fileName}',
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
              ),
              Text('${progress.percent.round()}%'),
            ],
          ),
          const SizedBox(height: 8),
          LinearProgressIndicator(
            value: progress.bytesTotal == 0 ? null : percent,
            minHeight: 9,
            borderRadius: BorderRadius.circular(999),
          ),
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                progress.bytesTotal > 0
                    ? '${formatSize(progress.bytesDone)} / ${formatSize(progress.bytesTotal)}'
                    : formatSize(progress.bytesDone),
                style: const TextStyle(fontSize: 12, color: Colors.black54),
              ),
              Text(
                '${formatSize(progress.rateBytesPerSec)}/s',
                style: const TextStyle(fontSize: 12, color: Colors.black54),
              ),
              Text(
                etaText,
                style: const TextStyle(fontSize: 12, color: Colors.black54),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildQrPanel(SessionInfo? session) {
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: const Color(0xFFF5F8F5),
        borderRadius: BorderRadius.circular(15),
      ),
      child: session == null
          ? const Column(
              children: [
                Icon(Icons.qr_code_2, size: 56, color: Colors.black38),
                SizedBox(height: 8),
                Text(
                  'Your QR code appears here',
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                Text(
                  'Start a session to connect another device.',
                  style: TextStyle(color: Colors.black54),
                ),
              ],
            )
          : Column(
              children: [
                Text(
                  _phoneConnected
                      ? 'PHONE CONNECTED'
                      : 'YOUR QR CODE IS READY',
                  style: const TextStyle(
                    fontSize: 11,
                    letterSpacing: 1.3,
                    fontWeight: FontWeight.w700,
                    color: Colors.black54,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  _phoneConnected
                      ? '✓ Phone connected — devices can talk'
                      : session.reachable
                          ? 'Waiting for your phone to scan…'
                          : '⚠ Network check failed — this device may not be reachable',
                  style: TextStyle(
                    fontSize: 12,
                    color: _phoneConnected
                        ? _green
                        : session.reachable
                            ? Colors.black54
                            : const Color(0xFFA35B12),
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    border: Border.all(color: const Color(0xFFE8EDE8)),
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: QrImageView(data: session.url, size: 200),
                ),
                const SizedBox(height: 10),
                const Text(
                  'Open your phone camera and point it at this code.',
                  style: TextStyle(color: Colors.black54),
                ),
                TextButton(
                  onPressed: _copyLink,
                  child: Text(_copied ? 'Link copied' : 'Copy link'),
                ),
              ],
            ),
    );
  }
}
