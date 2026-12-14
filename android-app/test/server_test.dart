import 'dart:convert';
import 'dart:io';

import 'package:connectly_android/server.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ConnectlyServer', () {
    test('receive: page, status and multipart upload', () async {
      final base = await Directory.systemTemp.createTemp('connectly_test_');
      addTearDown(() async {
        if (await base.exists()) await base.delete(recursive: true);
      });

      final server = ConnectlyServer();
      final session = await server.start(
        mode: TransferMode.receive,
        sharedFiles: const [],
        baseReceiveDirectory: base.path,
      );
      addTearDown(server.stop);

      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      // Phone page.
      var request = await client.getUrl(Uri.parse(session.url));
      var response = await request.close();
      final page = await utf8.decoder.bind(response).join();
      expect(response.statusCode, 200);
      expect(page, contains('Send files to this device'));
      expect(page, contains('id="progress"'));

      // Status ping (what the phone page script sends on load).
      request = await client.getUrl(Uri.parse('${session.url}/status'));
      response = await request.close();
      await response.drain<void>();
      expect(server.phoneConnected, isTrue);

      // Multipart upload of a small file.
      const boundary = '----connectlyTestBoundary1234';
      const content = 'hello connectly';
      final body = utf8.encode(
        '--$boundary\r\n'
        'Content-Disposition: form-data; name="files"; filename="note.txt"\r\n'
        'Content-Type: text/plain\r\n'
        '\r\n'
        '$content\r\n'
        '--$boundary--\r\n',
      );
      request = await client.postUrl(Uri.parse('${session.url}/upload'));
      request.headers.set(
        HttpHeaders.contentTypeHeader,
        'multipart/form-data; boundary=$boundary',
      );
      request.headers.set(HttpHeaders.contentLengthHeader, '${body.length}');
      request.add(body);
      response = await request.close();
      final uploadText = await utf8.decoder.bind(response).join();
      expect(response.statusCode, 200);
      expect(uploadText, contains('Files received'));

      expect(server.receivedFiles, hasLength(1));
      expect(server.receivedFiles.single.name, 'note.txt');
      expect(server.receivedFiles.single.size, content.length);
      final saved = File(
        '${session.saveDirectory}${Platform.pathSeparator}note.txt',
      );
      expect(await saved.readAsString(), content);
    });

    test('send: page lists file and download streams with progress', () async {
      final base = await Directory.systemTemp.createTemp('connectly_send_');
      addTearDown(() async {
        if (await base.exists()) await base.delete(recursive: true);
      });

      final file = File('${base.path}${Platform.pathSeparator}hello.txt');
      await file.writeAsString('download me please');

      final server = ConnectlyServer();
      final session = await server.start(
        mode: TransferMode.send,
        sharedFiles: [
          SharedFile(
            name: 'hello.txt',
            size: await file.length(),
            openRead: () => file.openRead(),
          ),
        ],
        baseReceiveDirectory: null,
      );
      addTearDown(server.stop);

      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      var request = await client.getUrl(Uri.parse(session.url));
      var response = await request.close();
      final page = await utf8.decoder.bind(response).join();
      expect(response.statusCode, 200);
      expect(page, contains('hello.txt'));

      request = await client.getUrl(Uri.parse('${session.url}/download/0'));
      response = await request.close();
      final bytes = await response.fold<List<int>>(
        <int>[],
        (all, chunk) => all..addAll(chunk),
      );
      expect(response.statusCode, 200);
      expect(utf8.decode(bytes), 'download me please');

      final snap = server.progressSnapshot();
      expect(snap, isNotNull);
      expect(snap!.direction, 'download');
      expect(snap.bytesDone, bytes.length);
      expect(snap.percent, 100);
    });
  });
}
