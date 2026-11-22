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
  late List<ArchiveTransferDiagnostic> diagnostics;
  late bool allowHead;
  late Future<void> Function(HttpRequest) respond;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('jh-archive-test-');
    target = File(p.join(directory.path, 'archive.zip'));
    legacy = await File('${target.path}.jdtemp').writeAsString('legacy checkpoint');
    final random = Random(311);
    final bytes = List<int>.generate(256 * 1024, (_) => random.nextInt(256));
    zip = ZipEncoder().encode(Archive()..addFile(ArchiveFile('page.jpg', bytes.length, bytes)))!;
    requests = [];
    diagnostics = [];
    allowHead = false;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      requests.add(request.headers.value(HttpHeaders.rangeHeader));
      expect(request.method, isIn(['GET', if (allowHead) 'HEAD']));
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

  ArchiveTransfer transfer({
    int workers = 1,
    void Function(int, int)? progress,
    bool legacyRange = false,
    Duration receiveTimeout = const Duration(seconds: 3),
  }) =>
      ArchiveTransfer(
        url: 'http://127.0.0.1:${server.port}/archive',
        savePath: target.path,
        isolateCount: workers,
        proxyConfig: null,
        connectionTimeout: const Duration(seconds: 3),
        receiveTimeout: receiveTimeout,
        onProgress: progress ?? (_, __) {},
        onDiagnostic: diagnostics.add,
        isLegacyRangeHost: legacyRange ? (uri) => uri.host == '127.0.0.1' : ArchiveTransfer.isOfficialArchiveHost,
      );

  Future<void> full(HttpRequest request, {List<int>? bytes, bool unknownSize = false}) async {
    if (!unknownSize) {
      request.response.contentLength = (bytes ?? zip).length;
    }
    request.response.add(bytes ?? zip);
    await request.response.close();
  }

  Future<void> range(HttpRequest request,
      {String? etag = '"stable"', Completer<void>? stall, bool incorrect = false, List<int>? data}) async {
    final match = RegExp(r'^(?:bytes=)?(\d+)-(\d+)$').firstMatch(request.headers.value(HttpHeaders.rangeHeader)!)!;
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
      response.add((data ?? zip).sublist(start, end + 1));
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
    await transfer(workers: 2).start();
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
    final previous =
        await directory.list().where((f) => p.basename(f.path).startsWith('.jhr-')).map((f) => f.path).toList();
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
      await expectLater(
          transfer().start(), throwsA(isA<ArchiveTransferException>().having((e) => e.statusCode, 'status', status)));
      expect(requests, ['bytes=0-0']);
      expect(await target.exists(), isFalse);
    });
  }

  const upstreamLocationError = 'This archive session has been used from too many different locations.';
  for (final status in [404, 410]) {
    test('HTTP $status reports the upstream location warning when confirmed', () async {
      respond = (request) async {
        request.response
          ..statusCode = status
          ..headers.contentType = ContentType.html;
        request.response
            .write('<p>The archive session has been used from <strong>too many different locations.</strong></p>');
        await request.response.close();
      };
      await expectLater(
          transfer().start(),
          throwsA(isA<ArchiveTransferException>()
              .having((e) => e.statusCode, 'status', status)
              .having((e) => e.message, 'message', upstreamLocationError)));
      expect(requests, ['bytes=0-0']);
      expect(await target.exists(), isFalse);
    });
  }

  for (final headFailed in [false, true]) {
    test('a trusted ${headFailed ? "HEAD" : "Range"} 404 can identify the reason with one plain GET', () async {
      allowHead = headFailed;
      respond = (request) async {
        final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
        if (headFailed && rangeHeader != null) {
          return full(request);
        }
        request.response.statusCode = 404;
        if (request.method == 'GET' && rangeHeader == null) {
          request.response.write(upstreamLocationError);
        }
        await request.response.close();
      };
      await expectLater(
          transfer(legacyRange: true).start(),
          throwsA(isA<ArchiveTransferException>()
              .having((e) => e.statusCode, 'status', 404)
              .having((e) => e.message, 'message', upstreamLocationError)));
      expect(requests, ['bytes=0-0', if (headFailed) null, null]);
      expect(await target.exists(), isFalse);
    });
  }

  test('a 200 diagnostic response cannot turn a 404 into a download', () async {
    respond = (request) async {
      if (request.headers.value(HttpHeaders.rangeHeader) == null) {
        return full(request);
      }
      request.response.statusCode = 404;
      await request.response.close();
    };
    await expectLater(
        transfer(legacyRange: true).start(),
        throwsA(
            isA<ArchiveTransferException>().having((e) => e.message, 'message', 'Archive server returned HTTP 404.')));
    expect(requests, ['bytes=0-0', null]);
    expect(await target.exists(), isFalse);
  });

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

  test('all 200 retains the checkpoint until explicit restart', () async {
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
    final partials = (await directory.list().map((f) => f.path).toList()).toSet();
    expect(partials, hasLength(3));
    allowHead = true;
    respond = (request) async {
      if (request.method == 'HEAD') {
        request.response.contentLength = zip.length;
        return request.response.close();
      }
      return full(request);
    };
    await expectLater(transfer(legacyRange: true).start(),
        throwsA(isA<ArchiveTransferException>().having((e) => e.resumeBlocked, 'resumeBlocked', true)));
    expect(requests.sublist(1), ['bytes=4096-', null, '4096-${zip.length - 1}']);
    expect(diagnostics.last.decision, ArchiveTransferDecision.resumeBlocked);
    expect(diagnostics.last.restoredBytes, 8192);
    expect((await directory.list().map((f) => f.path).toList()).toSet(), partials);
    expect(await target.exists(), isFalse);
    await transfer().start(restartFromZero: true);
    expect(requests.last, isNull);
    expect(await target.readAsBytes(), zip);
  });

  test('legacy header is restricted to official HTTPS endpoints', () {
    for (final host in ['e-hentai.org', 'archiver.exhentai.org', 'archive-test.hath.network']) {
      expect(ArchiveTransfer.isOfficialArchiveHost(Uri.https(host)), isTrue);
    }
    for (final url in [
      'http://archiver.exhentai.org',
      'https://hath.network.example',
      'https://example.com',
      'https://x.hath.network:8443',
      'https://user@e-hentai.org'
    ]) {
      expect(ArchiveTransfer.isOfficialArchiveHost(Uri.parse(url)), isFalse);
    }
  });

  for (final timeout in [false, true]) {
    test('legacy 206 resumes with weak ETag after ${timeout ? "timeout" : "pause"}', () async {
      allowHead = true;
      final stall = Completer<void>();
      final written = Completer<void>();
      var first = true;
      respond = (request) async {
        if (request.method == 'HEAD') {
          request.response.contentLength = zip.length;
          return request.response.close();
        }
        final header = request.headers.value(HttpHeaders.rangeHeader)!;
        if (header.startsWith('bytes=')) return full(request);
        expect(request.headers.value(HttpHeaders.ifRangeHeader), isNull);
        return range(request, etag: 'W/"stable"', stall: first ? stall : null);
      };
      final task = transfer(
        legacyRange: true,
        receiveTimeout: timeout ? const Duration(milliseconds: 350) : const Duration(seconds: 3),
        progress: (current, _) {
          if (current >= 8192 && !written.isCompleted) written.complete();
        },
      );
      final stopped = expectLater(
          task.start(),
          throwsA(
            timeout ? isA<ArchiveTransferException>() : isA<CancelException>(),
          ));
      try {
        await written.future.timeout(const Duration(seconds: 3));
        if (!timeout) await task.pause();
        await stopped;
      } finally {
        stall.complete();
      }
      expect(await target.exists(), isFalse);
      first = false;
      await transfer(workers: 4, legacyRange: true).start();
      expect(requests,
          ['bytes=0-0', null, '0-${zip.length - 1}', 'bytes=4096-${zip.length - 1}', '4096-${zip.length - 1}']);
      expect(diagnostics.first.decision, ArchiveTransferDecision.legacyRange);
      expect(diagnostics.last.decision, ArchiveTransferDecision.resumed);
      expect(diagnostics.last.status, 206);
      expect(diagnostics.last.restoredBytes, 8192);
      expect(diagnostics.last.firstRangeStart, 4096);
      expect(await target.readAsBytes(), zip);
    });
  }

  Future<void> pauseSequential() async {
    final stall = Completer<void>();
    final written = Completer<void>();
    respond = (request) => range(request, etag: null, stall: requests.length == 2 ? stall : null);
    final task = transfer(progress: (current, _) {
      if (current > 0 && !written.isCompleted) written.complete();
    });
    final stopped = expectLater(task.start(), throwsA(isA<CancelException>()));
    try {
      await written.future.timeout(const Duration(seconds: 3));
      await task.pause();
      await stopped;
    } finally {
      stall.complete();
    }
  }

  test('a matching size does not allow a changed overlap to be appended', () async {
    await pauseSequential();
    final changed = [...zip]..[4096] ^= 0xff;
    respond = (request) => range(request, etag: null, data: changed);
    await expectLater(transfer().start(),
        throwsA(isA<ArchiveTransferException>().having((e) => e.resumeBlocked, 'resumeBlocked', true)));
    expect(await target.exists(), isFalse);
    expect(diagnostics.last.decision, ArchiveTransferDecision.resumeBlocked);
    expect(diagnostics.where((event) => event.decision == ArchiveTransferDecision.resumed), isEmpty);
    respond = (request) => range(request, etag: null);
    await transfer().start();
    expect(await target.readAsBytes(), zip);
  });

  test('a resumed 206 with an invalid range retains the saved bytes', () async {
    await pauseSequential();
    final part = await directory.list().where((item) => item.path.endsWith('.part')).single as File;
    final before = await part.readAsBytes();
    respond = (request) => range(request, etag: null, incorrect: true);
    await expectLater(transfer().start(),
        throwsA(isA<ArchiveTransferException>().having((e) => e.resumeBlocked, 'resumeBlocked', true)));
    expect(await target.exists(), isFalse);
    expect(await part.readAsBytes(), before);
    expect(diagnostics.last.decision, ArchiveTransferDecision.resumeBlocked);
    respond = (request) => range(request, etag: null);
    await transfer().start();
    expect(await target.readAsBytes(), zip);
  });

  test('malformed checkpoint does not discard the partial without consent', () async {
    await pauseSequential();
    final part = await directory.list().where((item) => item.path.endsWith('.part')).single as File;
    final state = await directory.list().where((item) => item.path.endsWith('.json')).single as File;
    final before = await part.readAsBytes();
    await state.writeAsString('invalid');
    final previousRequestCount = requests.length;
    respond = (request) => full(request);
    await expectLater(transfer().start(),
        throwsA(isA<ArchiveTransferException>().having((e) => e.resumeBlocked, 'resumeBlocked', true)));
    expect(requests, hasLength(previousRequestCount));
    expect(await part.readAsBytes(), before);
    expect(await state.readAsString(), 'invalid');
    await transfer().start(restartFromZero: true);
    expect(await target.readAsBytes(), zip);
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
