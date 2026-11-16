import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/exception/cancel_exception.dart';
import 'package:jhentai/src/service/archive_transfer.dart';
import 'package:jhentai/src/service/archive_zip_validation.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory directory;
  late File target;
  late File legacy;
  late List<int> zip;
  late HttpServer server;
  late List<String?> requests;
  late Future<void> Function(HttpRequest) respond;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('jh-archive-test-');
    target = File(p.join(directory.path, 'archive.zip'));
    legacy = await File('${target.path}.jdtemp').writeAsString('legacy checkpoint');
    final random = Random(311);
    final bytes = List<int>.generate(256 * 1024, (_) => random.nextInt(256));
    zip = ZipEncoder().encode(Archive()..addFile(ArchiveFile('page.jpg', bytes.length, bytes)))!;
    requests = [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      requests.add(request.headers.value(HttpHeaders.rangeHeader));
      expect(request.method, 'GET');
      expect(request.headers.value(HttpHeaders.acceptEncodingHeader), 'identity');
      request.response.headers.contentType = ContentType.binary;
      request.response.bufferOutput = false;
      try {
        await respond(request);
      } on IOException {
        // Cancellation may close the connection before the fixture writes.
      }
    });
  });

  tearDown(() async {
    await server.close(force: true);
    expect(await legacy.readAsString(), 'legacy checkpoint');
    await directory.delete(recursive: true);
  });

  ArchiveTransfer transfer({int workers = 1, void Function(int, int)? progress}) => ArchiveTransfer(
        url: 'http://127.0.0.1:${server.port}/archive',
        savePath: target.path,
        isolateCount: workers,
        proxyConfig: null,
        connectionTimeout: const Duration(seconds: 3),
        receiveTimeout: const Duration(seconds: 3),
        onProgress: progress ?? (_, __) {},
      );

  Future<void> full(HttpRequest request, {List<int>? bytes, bool unknownSize = false}) async {
    if (!unknownSize) {
      request.response.contentLength = (bytes ?? zip).length;
    }
    request.response.add(bytes ?? zip);
    await request.response.close();
  }

  Future<void> range(HttpRequest request, {String? etag = '"stable"', Completer<void>? stall, bool incorrect = false}) async {
    final match = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(request.headers.value(HttpHeaders.rangeHeader)!)!;
    final start = int.parse(match[1]!);
    final end = int.parse(match[2]!);
    final response = request.response;
    response.statusCode = 206;
    if (etag != null) {
      response.headers.set(HttpHeaders.etagHeader, etag);
    }
    response.headers.set(HttpHeaders.contentRangeHeader, 'bytes ${incorrect ? start + 1 : start}-$end/${zip.length}');
    if (stall != null) {
      response.add(zip.sublist(start, start + 8192));
      await response.flush();
      await stall.future;
    } else {
      response.contentLength = end - start + 1;
      response.add(zip.sublist(start, end + 1));
    }
    await response.close();
  }

  test('strict bytes header, parallel ranges, ZIP validation and progress', () async {
    respond = (request) {
      final header = request.headers.value(HttpHeaders.rangeHeader);
      if (header != 'bytes=0-0') {
        expect(request.headers.value(HttpHeaders.ifRangeHeader), '"stable"');
      }
      return range(request);
    };
    final task = transfer(workers: 3);
    await task.start();
    expect(requests, hasLength(4));
    expect(requests.first, 'bytes=0-0');
    expect(task.currentBytes, zip.length);
    expect(await target.readAsBytes(), zip);
    expect(validateArchiveZip(target.path), isTrue);
  });

  test('range ignored: reuse the single 200 ZIP body with unknown length', () async {
    respond = (request) => full(request, unknownSize: true);
    final progress = <(int, int)>[];
    await transfer(workers: 4, progress: (a, b) => progress.add((a, b))).start();
    expect(requests, ['bytes=0-0']);
    expect(progress, contains((0, 0)));
    expect(progress.last, (zip.length, zip.length));
    expect(await target.readAsBytes(), zip);
  });

  test('valid 206 without a strong validator starts a separate single stream', () async {
    respond = (request) => range(request, etag: 'W/"weak"');
    await transfer().start();
    expect(requests, ['bytes=0-0', 'bytes=0-${zip.length - 1}']);
    expect(await target.readAsBytes(), zip);
  });

  test('later range 200 aborts other writers and reuses the full body', () async {
    respond = (request) {
      final header = request.headers.value(HttpHeaders.rangeHeader)!;
      return header.startsWith('bytes=0-') ? range(request) : full(request);
    };
    await transfer(workers: 3).start();
    expect(requests, hasLength(4));
    expect(await target.readAsBytes(), zip);
  });

  test('pause and resume after matching the checkpoint identity', () async {
    final stall = Completer<void>();
    final written = Completer<void>();
    respond = (request) => range(request, stall: requests.length == 2 ? stall : null);
    final task = transfer(progress: (current, _) {
      if (current >= 8192 && !written.isCompleted) {
        written.complete();
      }
    });
    final download = expectLater(task.start(), throwsA(isA<CancelException>()));
    try {
      await written.future.timeout(const Duration(seconds: 3));
      await task.pause();
      await download;
    } finally {
      stall.complete();
    }
    expect(await target.exists(), isFalse);
    expect(task.currentBytes, 8192);
    await transfer().start();
    expect(requests, ['bytes=0-0', 'bytes=0-${zip.length - 1}', 'bytes=0-0', 'bytes=8192-${zip.length - 1}']);
    expect(await target.readAsBytes(), zip);
  });

  test('new ETag does not resume the old entity', () async {
    final stall = Completer<void>();
    final written = Completer<void>();
    respond = (request) => range(request, stall: requests.length == 2 ? stall : null);
    final task = transfer(progress: (current, _) {
      if (current > 0 && !written.isCompleted) {
        written.complete();
      }
    });
    final download = expectLater(task.start(), throwsA(isA<CancelException>()));
    try {
      await written.future.timeout(const Duration(seconds: 3));
      await task.pause();
      await download;
    } finally {
      stall.complete();
    }
    final previous = await directory.list().where((f) => p.basename(f.path).startsWith('.jhr-')).map((f) => f.path).toList();
    expect(previous, hasLength(2));
    respond = (request) => range(request, etag: '"new"');
    await transfer().start();
    expect(requests.last, 'bytes=0-${zip.length - 1}');
    for (final path in previous) {
      expect(await File(path).exists(), isTrue);
    }
  });

  for (final status in [403, 404, 410, 416, 429]) {
    test('HTTP $status is not retried or used as a fallback', () async {
      respond = (request) async {
        request.response.statusCode = status;
        await request.response.close();
      };
      await expectLater(transfer().start(), throwsA(isA<ArchiveTransferException>().having((e) => e.statusCode, 'status', status)));
      expect(requests, ['bytes=0-0']);
      expect(await target.exists(), isFalse);
    });
  }

  test('mismatched Content-Range is rejected', () async {
    respond = (request) => range(request, incorrect: true);
    await expectLater(transfer().start(), throwsA(isA<ArchiveTransferException>()));
    expect(requests, hasLength(1));
    expect(await target.exists(), isFalse);
  });

  for (final length in [0, 2]) {
    test('rejects a ${length == 0 ? "short" : "overlong"} 206 body', () async {
      respond = (request) async {
        request.response.statusCode = 206;
        request.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes 0-0/${zip.length}');
        request.response.add(zip.take(length).toList());
        await request.response.close();
      };
      await expectLater(transfer().start(), throwsA(isA<ArchiveTransferException>()));
      expect(requests, hasLength(1));
      expect(await target.exists(), isFalse);
    });
  }

  for (final format in ['HTML', 'truncated ZIP', 'bad ZIP checksum']) {
    test('200 $format is never promoted', () async {
      final corrupt = switch (format) {
        'HTML' => '<html>Forbidden</html>'.codeUnits,
        'truncated ZIP' => zip.sublist(0, zip.length - 10),
        _ => [...zip]..[100] ^= 0xff,
      };
      respond = (request) => full(request, bytes: corrupt);
      await expectLater(transfer().start(), throwsA(isA<ArchiveTransferException>()));
      expect(requests, hasLength(1));
      expect(await target.exists(), isFalse);
    });
  }

  test('pause a 200 stream without promoting a partial ZIP', () async {
    final stall = Completer<void>();
    final written = Completer<void>();
    respond = (request) async {
      request.response.add(zip.sublist(0, 8192));
      await request.response.flush();
      await stall.future;
      await request.response.close();
    };
    final task = transfer(progress: (current, _) {
      if (current > 0 && !written.isCompleted) {
        written.complete();
      }
    });
    final download = expectLater(task.start(), throwsA(isA<CancelException>()));
    try {
      await written.future.timeout(const Duration(seconds: 3));
      await task.pause();
      await download;
    } finally {
      stall.complete();
    }
    expect(await target.exists(), isFalse);
    expect(await directory.list().map((f) => f.path).toList(), [legacy.path]);
  });

  test('ZIP64 central directory beyond 4 GiB uses bounded reads', () async {
    final end = ByteData.sublistView(Uint8List.fromList(zip), zip.length - 22);
    final centralOffset = end.getUint32(16, Endian.little);
    final centralSize = end.getUint32(12, Endian.little);
    const sparseOffset = 0x100000100;
    final zip64 = ByteData(56 + 20 + 22)
      ..setUint32(0, 0x06064b50, Endian.little)
      ..setUint64(4, 44, Endian.little)
      ..setUint16(12, 45, Endian.little)
      ..setUint16(14, 45, Endian.little)
      ..setUint64(24, 1, Endian.little)
      ..setUint64(32, 1, Endian.little)
      ..setUint64(40, centralSize, Endian.little)
      ..setUint64(48, sparseOffset, Endian.little)
      ..setUint32(56, 0x07064b50, Endian.little)
      ..setUint64(64, sparseOffset + centralSize, Endian.little)
      ..setUint32(72, 1, Endian.little)
      ..setUint32(76, 0x06054b50, Endian.little)
      ..setUint16(84, 1, Endian.little)
      ..setUint16(86, 1, Endian.little)
      ..setUint32(88, centralSize, Endian.little)
      ..setUint32(92, 0xffffffff, Endian.little);
    final file = await target.open(mode: FileMode.write);
    try {
      await file.writeFrom(zip, 0, centralOffset);
      await file.setPosition(sparseOffset);
      await file.writeFrom(zip, centralOffset, centralOffset + centralSize);
      await file.writeFrom(zip64.buffer.asUint8List());
    } finally {
      await file.close();
    }
    expect(await target.length(), greaterThan(0xffffffff));
    expect(validateArchiveZip(target.path), isTrue);
  });
}
