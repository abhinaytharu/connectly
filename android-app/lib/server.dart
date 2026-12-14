import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_multipart/shelf_multipart.dart';

enum TransferMode { send, receive }

class FileInfo {
  final String name;
  final int size;

  const FileInfo(this.name, this.size);
}

class SharedFile {
  final String name;
  final int size;
  final Stream<List<int>> Function() openRead;

  const SharedFile({
    required this.name,
    required this.size,
    required this.openRead,
  });
}

/// Destination for an uploaded file's bytes. [close] returns the display
/// name the file was actually stored under (destinations such as Android
/// MediaStore may rename duplicates).
abstract class ReceiveFileWriter {
  Future<void> add(List<int> data);
  Future<String> close();
  Future<void> abort();
}

class _FileReceiveWriter implements ReceiveFileWriter {
  final File _file;
  final String _storedName;
  IOSink? _sink;

  _FileReceiveWriter(this._file, this._storedName);

  IOSink get _s => _sink ??= _file.openWrite();

  @override
  Future<void> add(List<int> data) async {
    _s.add(data);
  }

  @override
  Future<String> close() async {
    final sink = _sink;
    if (sink != null) {
      await sink.flush();
      await sink.close();
      _sink = null;
    }
    return _storedName;
  }

  @override
  Future<void> abort() async {
    try {
      await _sink?.close();
    } catch (_) {}
    _sink = null;
    try {
      await _file.delete();
    } catch (_) {}
  }
}

typedef ReceiveWriterFactory =
    Future<ReceiveFileWriter> Function(String storedName);

class ProgressInfo {
  final String direction;
  final String fileName;
  final int bytesDone;
  final int bytesTotal;
  final double percent;
  final int rateBytesPerSec;
  final int? etaSeconds;
  final bool active;

  const ProgressInfo({
    required this.direction,
    required this.fileName,
    required this.bytesDone,
    required this.bytesTotal,
    required this.percent,
    required this.rateBytesPerSec,
    required this.etaSeconds,
    required this.active,
  });
}

class SessionInfo {
  final String url;
  final String ip;
  final int port;
  final String token;
  final TransferMode mode;
  final String? saveDirectory;
  final bool reachable;

  const SessionInfo({
    required this.url,
    required this.ip,
    required this.port,
    required this.token,
    required this.mode,
    required this.saveDirectory,
    required this.reachable,
  });
}

class TransferProgress {
  String direction;
  String fileName;
  int bytesDone;
  int bytesTotal;
  final DateTime startedAt;
  DateTime updatedAt;
  final List<(DateTime, int)> _samples = [];

  TransferProgress({
    required this.direction,
    required this.fileName,
    required this.bytesDone,
    required this.bytesTotal,
  })  : startedAt = DateTime.now(),
        updatedAt = DateTime.now() {
    _samples.add((updatedAt, bytesDone));
  }

  void update(String fileName, int bytesDone) {
    this.fileName = fileName;
    if (bytesDone > this.bytesDone) {
      this.bytesDone = bytesDone;
    }
    _record(this.bytesDone);
  }

  void _record(int done) {
    final now = DateTime.now();
    updatedAt = now;
    _samples.add((now, done));
    while (_samples.length > 2 &&
        now.difference(_samples.first.$1) > const Duration(seconds: 5)) {
      _samples.removeAt(0);
    }
  }

  ProgressInfo snapshot() {
    final now = DateTime.now();
    var rate = 0.0;
    if (_samples.length >= 2) {
      final first = _samples.first;
      final last = _samples.last;
      final span = last.$1.difference(first.$1).inMicroseconds / 1e6;
      if (span >= 0.2 && last.$2 > first.$2) {
        rate = (last.$2 - first.$2) / span;
      }
    }
    if (rate == 0.0) {
      final elapsed = now.difference(startedAt).inMicroseconds / 1e6;
      if (elapsed >= 0.5 && bytesDone > 0) {
        rate = bytesDone / elapsed;
      }
    }
    final eta = rate > 0 && bytesTotal > bytesDone
        ? ((bytesTotal - bytesDone) / rate).ceil()
        : null;
    final percent = bytesTotal > 0
        ? ((bytesDone > bytesTotal ? bytesTotal : bytesDone) /
                    bytesTotal *
                    1000)
                .round() /
            10.0
        : 0.0;
    final active =
        now.difference(updatedAt) <= const Duration(seconds: 3) ||
            (bytesTotal > 0 && bytesDone >= bytesTotal);
    return ProgressInfo(
      direction: direction,
      fileName: fileName,
      bytesDone: bytesDone,
      bytesTotal: bytesTotal,
      percent: percent,
      rateBytesPerSec: rate.round(),
      etaSeconds: eta,
      active: active,
    );
  }
}

/// Dart port of the Windows app's Axum transfer server (src-tauri/src/lib.rs):
/// ephemeral HTTP server on the LAN with token-gated upload/download routes,
/// a phone browser page, phone-connected tracking and transfer progress.
class ConnectlyServer {
  HttpServer? _server;
  TransferMode? mode;
  String _token = '';
  String _ip = '';
  int _port = 0;
  List<SharedFile> _sharedFiles = const [];
  Directory? _receiveDirectory;
  ReceiveWriterFactory? _openReceiveWriter;
  String? _saveDirectoryLabel;

  bool phoneConnected = false;
  bool reachable = false;
  final List<FileInfo> receivedFiles = [];
  TransferProgress? progress;

  String get token => _token;
  String get url => 'http://$_ip:$_port/$_token';
  String? get saveDirectory => _receiveDirectory?.path ?? _saveDirectoryLabel;

  ProgressInfo? progressSnapshot() => progress?.snapshot();

  Future<SessionInfo> start({
    required TransferMode mode,
    required List<SharedFile> sharedFiles,
    required String? baseReceiveDirectory,
    ReceiveWriterFactory? openReceiveWriter,
  }) async {
    await stop();

    this.mode = mode;
    _sharedFiles = sharedFiles;
    receivedFiles.clear();
    phoneConnected = false;
    progress = null;
    _token = _newToken();

    final ip = await _findLanIpv4();
    if (ip == null) {
      throw StateError(
        "Could not find this device's Wi-Fi address. Connect to the same "
        'network as the other device and try again.',
      );
    }
    _ip = ip;

    if (mode == TransferMode.receive) {
      if (openReceiveWriter != null) {
        _openReceiveWriter = openReceiveWriter;
        _saveDirectoryLabel = 'Download/Connectly';
        _receiveDirectory = null;
      } else if (baseReceiveDirectory != null) {
        _openReceiveWriter = null;
        _saveDirectoryLabel = null;
        final dir = Directory(
          '$baseReceiveDirectory${Platform.pathSeparator}Connectly'
          '${Platform.pathSeparator}$_token',
        );
        await dir.create(recursive: true);
        _receiveDirectory = dir;
      } else {
        throw StateError('No receive destination available.');
      }
    } else {
      _receiveDirectory = null;
      _openReceiveWriter = null;
      _saveDirectoryLabel = null;
    }

    _server = await shelf_io.serve(_handler, InternetAddress.anyIPv4, 0);
    _port = _server!.port;
    reachable = await _checkReachable();

    return SessionInfo(
      url: url,
      ip: _ip,
      port: _port,
      token: _token,
      mode: mode,
      saveDirectory: saveDirectory,
      reachable: reachable,
    );
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
    progress = null;
    _openReceiveWriter = null;
    _saveDirectoryLabel = null;
  }

  String _newToken() {
    final random = Random.secure();
    return List.generate(16, (_) => random.nextInt(256))
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
  }

  Future<String?> _findLanIpv4() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      final candidates = <InternetAddress>[];
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          if (!addr.isLoopback && !addr.isLinkLocal) {
            candidates.add(addr);
          }
        }
      }
      if (candidates.isEmpty) return null;
      int score(InternetAddress a) {
        if (a.address.startsWith('192.168.')) return 0;
        if (a.address.startsWith('10.')) return 1;
        if (a.address.startsWith('172.')) return 2;
        return 3;
      }

      candidates.sort((a, b) => score(a).compareTo(score(b)));
      return candidates.first.address;
    } catch (_) {
      return null;
    }
  }

  Future<bool> _checkReachable() async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      final request = await client
          .getUrl(Uri.parse(url))
          .timeout(const Duration(seconds: 2));
      final response =
          await request.close().timeout(const Duration(seconds: 2));
      final ok = response.statusCode == 200;
      await response.drain<void>();
      return ok;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  Future<shelf.Response> _handler(shelf.Request request) async {
    final segments = request.url.pathSegments;
    if (segments.isEmpty || segments[0] != _token) {
      return shelf.Response.notFound('Not found');
    }
    if (segments.length == 1 && request.method == 'GET') {
      return _phonePage();
    }
    if (segments.length == 2 && segments[1] == 'status') {
      phoneConnected = true;
      return shelf.Response.ok(
        jsonEncode({'connected': true}),
        headers: {'content-type': 'application/json'},
      );
    }
    if (segments.length == 2 &&
        segments[1] == 'upload' &&
        request.method == 'POST') {
      return _upload(request);
    }
    if (segments.length == 3 &&
        segments[1] == 'download' &&
        request.method == 'GET') {
      return _download(segments[2]);
    }
    return shelf.Response.notFound('Not found');
  }

  shelf.Response _phonePage() {
    final String heading;
    final String description;
    final String content;
    if (mode == TransferMode.receive) {
      heading = 'Send files to this device';
      description =
          'Choose files below and keep this page open until they finish uploading.';
      content = '''
<form id="upload-form">
  <label class="file-picker" for="files">Choose files</label>
  <input id="files" name="files" type="file" multiple required>
  <p id="file-names" class="muted">No files selected</p>
  <button id="submit" type="submit">Send to device</button>
  <progress id="progress" max="100" value="0" hidden></progress>
  <p id="progress-text" class="muted" role="status"></p>
</form>
<p id="status" class="status" role="status"></p>''';
    } else {
      heading = 'Files shared from this device';
      description = 'Tap a file to download it to your device.';
      final links = StringBuffer();
      for (var i = 0; i < _sharedFiles.length; i++) {
        final f = _sharedFiles[i];
        links.write(
          '<a class="download" href="/$_token/download/$i" '
          'download="${escapeHtml(f.name)}"><span>${escapeHtml(f.name)}</span>'
          '<small>${formatSize(f.size)}</small></a>',
        );
      }
      content = '<div class="downloads">$links</div>';
    }

    final page = phonePageTemplate
        .replaceAll('{{HEADING}}', heading)
        .replaceAll('{{DESCRIPTION}}', description)
        .replaceAll('{{CONTENT}}', content)
        .replaceAll('{{TOKEN}}', _token);
    return shelf.Response.ok(
      page,
      headers: {'content-type': 'text/html; charset=utf-8'},
    );
  }

  Future<shelf.Response> _upload(shelf.Request request) async {
    if (mode != TransferMode.receive) {
      return shelf.Response(405, body: 'This session is not receiving files.');
    }
    final directory = _receiveDirectory;
    final openWriter = _openReceiveWriter;
    if (directory == null && openWriter == null) {
      return shelf.Response(500, body: 'Receive destination is unavailable.');
    }
    final form = request.formData();
    if (form == null) {
      return shelf.Response.badRequest(body: 'Expected multipart form data.');
    }

    final totalBytes =
        int.tryParse(request.headers['content-length'] ?? '') ?? 0;
    var receivedBytes = 0;
    var reportedBytes = 0;
    progress = TransferProgress(
      direction: 'upload',
      fileName: 'Receiving files…',
      bytesDone: 0,
      bytesTotal: totalBytes,
    );

    final uploaded = <FileInfo>[];
    final usedNames = receivedFiles.map((f) => f.name).toSet();
    ReceiveFileWriter? currentWriter;
    try {
      await for (final part in form.formData) {
        final filename = part.filename;
        if (filename == null || filename.isEmpty) continue;
        final safeName = _safeFileName(filename);
        final storedName = _uniqueName(safeName, usedNames);
        final ReceiveFileWriter writer;
        if (openWriter != null) {
          writer = await openWriter(storedName);
        } else {
          final (file, name) = await _createUploadFile(directory!, storedName);
          writer = _FileReceiveWriter(file, name);
        }
        currentWriter = writer;
        progress?.update(storedName, receivedBytes);

        var size = 0;
        await for (final chunk in part.part) {
          await writer.add(chunk);
          size += chunk.length;
          receivedBytes += chunk.length;
          if (receivedBytes - reportedBytes >= 256 * 1024) {
            reportedBytes = receivedBytes;
            progress?.update(storedName, receivedBytes);
          }
        }
        final finalName = await writer.close();
        currentWriter = null;
        usedNames.add(finalName);
        uploaded.add(FileInfo(finalName, size));
      }
    } catch (e) {
      progress = null;
      final writer = currentWriter;
      if (writer != null) {
        try {
          await writer.abort();
        } catch (_) {}
      }
      return shelf.Response.internalServerError(body: 'Upload failed: $e');
    }

    if (uploaded.isEmpty) {
      progress = null;
      return shelf.Response.badRequest(
        body: 'Choose at least one file to send.',
      );
    }
    receivedFiles.addAll(uploaded);
    progress = null;
    return shelf.Response.ok('Files received. You can close this page.');
  }

  shelf.Response _download(String indexText) {
    if (mode != TransferMode.send) {
      return shelf.Response.notFound('Not found');
    }
    final index = int.tryParse(indexText) ?? -1;
    if (index < 0 || index >= _sharedFiles.length) {
      return shelf.Response.notFound('Not found');
    }
    final file = _sharedFiles[index];
    final transfer = TransferProgress(
      direction: 'download',
      fileName: file.name,
      bytesDone: 0,
      bytesTotal: file.size,
    );
    progress = transfer;

    var done = 0;
    var reported = 0;
    final stream = file.openRead().transform(
          StreamTransformer<List<int>, List<int>>.fromHandlers(
            handleData: (data, sink) {
              done += data.length;
              transfer.bytesDone = done;
              if (done - reported >= 256 * 1024 ||
                  (transfer.bytesTotal > 0 && done >= transfer.bytesTotal)) {
                reported = done;
                transfer.update(file.name, done);
              }
              sink.add(data);
            },
          ),
        );

    return shelf.Response.ok(
      stream,
      headers: {
        'content-type': 'application/octet-stream',
        'content-length': '${file.size}',
      },
    );
  }

  String _candidateName(String originalName, int suffix) {
    if (suffix == 0) return originalName;
    final dot = originalName.lastIndexOf('.');
    final stem = dot > 0 ? originalName.substring(0, dot) : originalName;
    final ext = dot > 0 ? originalName.substring(dot + 1) : null;
    return ext != null ? '$stem ($suffix).$ext' : '$stem ($suffix)';
  }

  String _uniqueName(String originalName, Set<String> used) {
    for (var suffix = 0; suffix < 10000; suffix++) {
      final candidate = _candidateName(originalName, suffix);
      if (!used.contains(candidate)) return candidate;
    }
    return originalName;
  }

  Future<(File, String)> _createUploadFile(
    Directory directory,
    String originalName,
  ) async {
    for (var suffix = 0; suffix < 10000; suffix++) {
      final name = _candidateName(originalName, suffix);
      final file = File('${directory.path}${Platform.pathSeparator}$name');
      try {
        await file.create(exclusive: true);
        return (file, name);
      } on PathExistsException {
        continue;
      }
    }
    throw StateError('Could not find an unused filename.');
  }

  String _safeFileName(String original) {
    final normalized = original.replaceAll('\\', '/');
    final base = normalized.split('/').last.trim();
    if (base.isEmpty || base == '.' || base == '..') {
      return 'Received file';
    }
    return base;
  }

  static String escapeHtml(String value) {
    return value
        .replaceAll('&', '&amp;')
        .replaceAll('<', '&lt;')
        .replaceAll('>', '&gt;')
        .replaceAll('"', '&quot;')
        .replaceAll("'", '&#39;');
  }

  static String formatSize(int size) {
    if (size < 1024) return '$size B';
    if (size < 1024 * 1024) return '${(size / 1024).toStringAsFixed(1)} KB';
    if (size < 1024 * 1024 * 1024) {
      return '${(size / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(size / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
  }
}

const phonePageTemplate = r'''<!doctype html>
<html lang="en">
  <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <meta name="theme-color" content="#f5f7f5">
    <title>Connectly</title>
    <style>
      :root { color-scheme: light; font-family: system-ui, -apple-system, "Segoe UI", sans-serif; color: #17231f; background: #f5f7f5; }
      * { box-sizing: border-box; }
      body { margin: 0; min-height: 100vh; display: grid; place-items: center; padding: 24px; }
      main { width: min(100%, 460px); padding: 30px; border: 1px solid #e1e8e3; border-radius: 24px; background: #fff; box-shadow: 0 18px 60px #193b2910; }
      .brand { display: flex; align-items: center; gap: 10px; color: #2e7c5b; font-size: 13px; font-weight: 800; letter-spacing: .12em; text-transform: uppercase; }
      .mark { display: grid; width: 30px; height: 30px; place-items: center; border-radius: 10px; background: #e7f4ec; font-size: 16px; }
      h1 { margin: 24px 0 8px; font-size: clamp(26px, 7vw, 34px); letter-spacing: -.04em; line-height: 1.1; }
      .muted { color: #708078; line-height: 1.55; }
      form { margin-top: 24px; }
      input[type=file] { position: absolute; width: 1px; height: 1px; overflow: hidden; clip: rect(0, 0, 0, 0); }
      .file-picker { display: grid; min-height: 120px; place-items: center; padding: 20px; border: 1px dashed #9cb8a7; border-radius: 16px; color: #2e7c5b; font-weight: 700; cursor: pointer; }
      button { width: 100%; margin-top: 16px; padding: 14px 18px; border: 0; border-radius: 12px; color: white; background: #277653; font: inherit; font-weight: 700; cursor: pointer; }
      button:disabled { opacity: .55; cursor: wait; }
      progress { width: 100%; margin-top: 16px; accent-color: #277653; }
      #progress-text { min-height: 20px; margin: 6px 0 0; }
      .status { min-height: 24px; margin-bottom: 0; color: #277653; }
      .downloads { display: grid; gap: 10px; margin-top: 24px; }
      .download { display: flex; justify-content: space-between; gap: 14px; padding: 15px; border: 1px solid #e1e8e3; border-radius: 12px; color: inherit; text-decoration: none; }
      .download span { overflow-wrap: anywhere; font-weight: 650; }
      .download small { flex: 0 0 auto; align-self: center; color: #708078; }
      @media (max-width: 420px) { main { padding: 23px; } }
    </style>
  </head>
  <body>
    <main>
      <div class="brand"><span class="mark" aria-hidden="true">↗</span> Connectly</div>
      <h1>{{HEADING}}</h1>
      <p class="muted">{{DESCRIPTION}}</p>
      {{CONTENT}}
    </main>
    <script>
      fetch(`/${"{{TOKEN}}"}/status`).catch(() => {});
      const form = document.querySelector("#upload-form");
      if (form) {
        const picker = document.querySelector("#files");
        const submit = document.querySelector("#submit");
        const status = document.querySelector("#status");
        const fileNames = document.querySelector("#file-names");
        picker.addEventListener("change", () => {
          fileNames.textContent = picker.files.length
            ? Array.from(picker.files, (file) => file.name).join(", ")
            : "No files selected";
        });
        function formatBytes(value) {
          if (value < 1024) return `${value} B`;
          if (value < 1024 * 1024) return `${(value / 1024).toFixed(1)} KB`;
          if (value < 1024 * 1024 * 1024) return `${(value / (1024 * 1024)).toFixed(1)} MB`;
          return `${(value / (1024 * 1024 * 1024)).toFixed(2)} GB`;
        }
        function formatEta(seconds) {
          if (!isFinite(seconds) || seconds < 0) return "";
          const whole = Math.ceil(seconds);
          if (whole < 60) return `about ${whole}s left`;
          return `about ${Math.floor(whole / 60)}m ${String(whole % 60).padStart(2, "0")}s left`;
        }
        form.addEventListener("submit", (event) => {
          event.preventDefault();
          if (!picker.files.length) return;
          submit.disabled = true;
          status.textContent = "Sending files…";
          const progress = document.querySelector("#progress");
          const progressText = document.querySelector("#progress-text");
          const total = Array.from(picker.files, (file) => file.size).reduce(
            (sum, size) => sum + size,
            0,
          );
          const startedAt = performance.now();
          const xhr = new XMLHttpRequest();
          xhr.open("POST", `/${"{{TOKEN}}"}/upload`);
          xhr.upload.onprogress = (event) => {
            if (!event.lengthComputable) return;
            const loaded = Math.min(event.loaded, total);
            const percent = total > 0 ? Math.min(100, Math.round((loaded / total) * 100)) : 0;
            const elapsed = (performance.now() - startedAt) / 1000;
            const rate = elapsed > 0 ? loaded / elapsed : 0;
            const eta = rate > 0 ? (total - loaded) / rate : Infinity;
            progress.hidden = false;
            progress.value = percent;
            progressText.textContent =
              `${percent}% — ${formatBytes(loaded)} of ${formatBytes(total)}` +
              (isFinite(eta) && loaded < total ? ` — ${formatEta(eta)}` : "");
          };
          xhr.onload = () => {
            submit.disabled = false;
            if (xhr.status >= 200 && xhr.status < 300) {
              status.textContent = "Files sent. You can close this page.";
              progress.hidden = false;
              progress.value = 100;
              progressText.textContent = "";
              form.reset();
              fileNames.textContent = "No files selected";
            } else {
              status.textContent = `Could not send files: ${xhr.responseText || xhr.statusText}`;
            }
          };
          xhr.onerror = () => {
            submit.disabled = false;
            status.textContent = "Could not send files: network error";
          };
          xhr.send(new FormData(form));
        });
      }
    </script>
  </body>
</html>
''';
