import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter_socks_proxy/socks_proxy.dart';
import 'package:j_downloader/j_downloader.dart' show ProxyConfig;
import 'package:path/path.dart' as p;

import '../exception/cancel_exception.dart';
import 'archive_zip_validation.dart';

class ArchiveTransferException implements Exception {
  const ArchiveTransferException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => message;
}

enum ArchiveTransferDecision {
  segmented,
  resumed,
  checkpointComplete,
  fullResponse,
  missingValidator,
  weakOrInvalidValidator,
  rangeNotHonored,
  httpRejected,
}

/// These events intentionally cannot contain URLs, paths, or header values.
typedef ArchiveTransferDiagnostic = ({
  ArchiveTransferDecision decision,
  bool? dateValidator,
  int status,
  int restoredBytes,
  int? firstRangeStart,
  int streams,
});

/// Transfers an already unlocked archive. Never requests a new session
/// or accesses the legacy JDownloader .jdtemp file.
class ArchiveTransfer {
  ArchiveTransfer({
    required this.url,
    required this.savePath,
    required this.isolateCount,
    required this.proxyConfig,
    required this.connectionTimeout,
    required this.receiveTimeout,
    required this.onProgress,
    this.onDiagnostic,
  });

  final String url;
  final String savePath;
  int isolateCount;
  ProxyConfig? proxyConfig;
  Duration connectionTimeout;
  Duration receiveTimeout;
  final void Function(int current, int total) onProgress;
  final void Function(ArchiveTransferDiagnostic event)? onDiagnostic;
  int currentBytes = 0;
  int activeIsolateCount = 0;
  _ArchiveRun? _run;
  Future<void>? _completion;

  Future<void> start() {
    if (_completion case final running?) {
      return running;
    }
    final run = _run = _ArchiveRun(this);
    activeIsolateCount = isolateCount.clamp(1, 10);
    return _completion = run.download().whenComplete(() {
      activeIsolateCount = 0;
      _run = null;
      _completion = null;
    });
  }

  Future<void> pause() async {
    _run?.cancel();
    try {
      await _completion;
    } catch (_) {
      // The caller of start() owns error reporting.
    }
  }
}

class _ArchiveResponse {
  _ArchiveResponse(this.body, this.uri, this.client);

  final HttpClientResponse body;
  final Uri uri;
  final HttpClient client;

  int get statusCode => body.statusCode;
  HttpHeaders get headers => body.headers;
}

class _ArchiveValidator {
  const _ArchiveValidator(this.value, {this.isDate = false});

  final String value;
  final bool isDate;

  // Preserve the exact existing strong-ETag checkpoint key.
  Object get checkpointKey => isDate ? ['last-modified', value] : value;

  bool acceptsPartial(HttpHeaders headers) {
    final etags = headers[HttpHeaders.etagHeader];
    if (!isDate) {
      return etags == null || (etags.length == 1 && etags.single == value);
    }
    final modified = headers[HttpHeaders.lastModifiedHeader];
    // A valid If-Range 206 may omit representation headers. If supplied,
    // they must not contradict the validator used for this download.
    return etags == null && (modified == null || (modified.length == 1 && modified.single == value));
  }
}

class _ArchiveRun {
  _ArchiveRun(this.task)
      : proxyConfig = task.proxyConfig,
        connectionTimeout = task.connectionTimeout,
        receiveTimeout = task.receiveTimeout;

  final ArchiveTransfer task;
  final ProxyConfig? proxyConfig;
  final Duration connectionTimeout;
  final Duration receiveTimeout;
  final Set<HttpClient> _clients = {};
  bool _cancelled = false;
  _ArchiveResponse? _fullResponse;
  Object? _workerError;
  static final _range = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$');
  static final _strongETag = RegExp(r'^"[^"\x00-\x20\x7f]*"$');

  static DateTime? _strictHttpDate(List<String>? values) {
    if (values == null || values.length != 1) {
      return null;
    }
    final value = values.single;
    try {
      final parsed = HttpDate.parse(value);
      return HttpDate.format(parsed) == value ? parsed : null;
    } on HttpException {
      return null;
    }
  }

  static _ArchiveValidator? _validatorFor(HttpHeaders headers) {
    final etags = headers[HttpHeaders.etagHeader];
    if (etags != null) {
      // A date If-Range is not valid when an entity tag exists, even if weak.
      return etags.length == 1 && _strongETag.hasMatch(etags.single) ? _ArchiveValidator(etags.single) : null;
    }
    final modified = _strictHttpDate(headers[HttpHeaders.lastModifiedHeader]);
    final date = _strictHttpDate(headers[HttpHeaders.dateHeader]);
    if (modified == null ||
        date == null ||
        date.isAfter(DateTime.now().toUtc()) ||
        date.difference(modified) < const Duration(minutes: 1)) {
      return null;
    }
    // Conservative client-side qualification per RFC 9110 §8.8.2.2.
    return _ArchiveValidator(HttpDate.format(modified), isDate: true);
  }

  void cancel() {
    _cancelled = true;
    _stopOtherRequests();
  }

  void _checkCancelled() {
    if (_cancelled) {
      throw CancelException();
    }
  }

  Future<void> download() async {
    try {
      final target = File(task.savePath);
      final existing = await FileSystemEntity.type(target.path, followLinks: false);
      if (existing != FileSystemEntityType.notFound) {
        // A validated ZIP can already have been promoted just before a pause.
        if (existing != FileSystemEntityType.file || !await compute(validateArchiveZip, target.path)) {
          throw const ArchiveTransferException('Existing archive ZIP is invalid; it was not overwritten.');
        }
        _checkCancelled();
        final size = await target.length();
        _report(size, size);
        return;
      }

      final probe = await _get('bytes=0-0');
      if (probe.statusCode == HttpStatus.ok) {
        await _downloadFull(probe, target, reason: ArchiveTransferDecision.fullResponse);
        return;
      }
      final total = _checkRange(probe, 0, 0);
      await _readExact(probe, 1);
      final validator = _validatorFor(probe.headers);
      if (validator == null) {
        // Without a strong validator, don't join data from multiple requests.
        final reason = probe.headers[HttpHeaders.etagHeader] == null
            ? ArchiveTransferDecision.missingValidator
            : ArchiveTransferDecision.weakOrInvalidValidator;
        final single = await _get('bytes=0-${total - 1}');
        if (single.statusCode == HttpStatus.partialContent) {
          _checkRange(single, 0, total - 1, total: total);
          await _downloadFull(single, target, reason: reason, exactRangeSize: total);
        } else {
          await _downloadFull(single, target, reason: reason);
        }
        return;
      }
      await _downloadRanges(target, probe.uri, validator, total);
    } on TimeoutException {
      _checkCancelled();
      throw const ArchiveTransferException('Archive request timed out.');
    } on IOException catch (e) {
      _checkCancelled();
      if (e is FileSystemException) {
        throw const ArchiveTransferException('Could not read or write archive data. Check storage space and permissions.');
      }
      throw const ArchiveTransferException('Archive connection was interrupted.');
    } finally {
      _stopOtherRequests();
    }
  }

  Future<_ArchiveResponse> _get(String? range, {_ArchiveValidator? validator}) async {
    _checkCancelled();
    final client = createProxyHttpClient()
      ..connectionTimeout = connectionTimeout
      ..autoUncompress = false
      ..findProxy = ProxyConfig.toFindProxy(proxyConfig);
    _clients.add(client);
    try {
      var uri = Uri.parse(task.url);
      final request = await client.getUrl(uri);
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      if (range != null) {
        request.headers.set(HttpHeaders.rangeHeader, range);
      }
      if (validator != null) {
        request.headers.set(HttpHeaders.ifRangeHeader, validator.value);
      }
      final body = await request.close().timeout(receiveTimeout);
      for (final redirect in body.redirects) {
        uri = uri.resolveUri(redirect.location);
      }
      final response = _ArchiveResponse(body, uri, client);
      _checkCancelled();
      final status = response.statusCode;
      if (status != HttpStatus.ok && status != HttpStatus.partialContent) {
        _diagnose(ArchiveTransferDecision.httpRejected, status);
        throw ArchiveTransferException('Archive server returned HTTP $status.', statusCode: status);
      }
      final type = response.headers.value(HttpHeaders.contentTypeHeader)?.toLowerCase() ?? '';
      final encoding = response.headers.value(HttpHeaders.contentEncodingHeader)?.toLowerCase();
      if (type.contains('html') || type.contains('json') || (encoding != null && encoding != 'identity')) {
        throw const ArchiveTransferException('Archive server returned unexpected content instead of a ZIP.');
      }
      return response;
    } catch (_) {
      _closeClient(client);
      rethrow;
    }
  }

  int _checkRange(_ArchiveResponse response, int start, int end, {int? total, Uri? uri, _ArchiveValidator? validator}) {
    final match = _range.firstMatch(response.headers.value(HttpHeaders.contentRangeHeader) ?? '');
    final actualTotal = int.tryParse(match?[3] ?? '');
    final length = response.body.contentLength;
    if (response.statusCode != HttpStatus.partialContent ||
        int.tryParse(match?[1] ?? '') != start ||
        int.tryParse(match?[2] ?? '') != end ||
        actualTotal == null ||
        actualTotal <= end ||
        (total != null && total != actualTotal) ||
        (uri != null && uri != response.uri) ||
        (validator != null && !validator.acceptsPartial(response.headers)) ||
        (length >= 0 && length != end - start + 1)) {
      throw const ArchiveTransferException('Invalid archive Content-Range or file identity.');
    }
    return actualTotal;
  }

  void _closeClient(HttpClient client) {
    if (_clients.remove(client)) {
      client.close(force: true);
    }
  }

  Future<void> _readExact(_ArchiveResponse response, int expected, {Future<void> Function(List<int>)? write}) async {
    var length = 0;
    try {
      await for (final bytes in response.body.timeout(receiveTimeout)) {
        _checkCancelled();
        length += bytes.length;
        if (length > expected) {
          throw const ArchiveTransferException('Archive range body exceeded its declared size.');
        }
        await write?.call(bytes);
      }
      _checkCancelled();
      if (length != expected) {
        throw const ArchiveTransferException('Archive range body was truncated.');
      }
    } finally {
      _closeClient(response.client);
    }
  }

  Future<void> _downloadRanges(File target, Uri uri, _ArchiveValidator validator, int total) async {
    final count = task.activeIsolateCount.clamp(1, total);
    final stride = total ~/ count;
    final identity = sha256
        .convert(utf8.encode(jsonEncode([p.basename(target.path), uri.toString(), validator.checkpointKey, total, count])))
        .toString();
    // Same-volume, entity-specific checkpoint. No signed URL is stored.
    final partial = File(p.join(target.parent.path, '.jhr-${identity.substring(0, 32)}'));
    final state = File('${partial.path}.json');
    for (final path in [partial.path, state.path, '${state.path}.next']) {
      final type = await FileSystemEntity.type(path, followLinks: false);
      if (type != FileSystemEntityType.notFound && type != FileSystemEntityType.file) {
        throw const ArchiveTransferException('Archive checkpoint path is not a regular file.');
      }
    }
    final segments = List.generate(count, (i) => _Segment(i * stride, i == count - 1 ? total : (i + 1) * stride));
    if (await partial.exists() && await partial.length() == total) {
      try {
        if (await state.exists() && await state.length() <= 4096) {
          final saved = jsonDecode(await state.readAsString());
          if (saved is List && saved.length == count) {
            for (var i = 0; i < count; i++) {
              final offset = saved[i];
              final segment = segments[i];
              if (offset is int && offset >= segment.start && offset <= segment.end) {
                segment.offset = offset;
              }
            }
          }
        }
      } on FormatException {
        // A malformed checkpoint has no verified offsets.
      }
    } else {
      // Clear an orphan checkpoint before creating a matching empty file.
      if (await state.exists()) {
        await state.delete();
      }
      final file = await partial.open(mode: FileMode.write);
      try {
        await file.truncate(total);
      } finally {
        await file.close();
      }
    }
    void progress() => _report(segments.fold(0, (sum, part) => sum + part.offset - part.start), total);
    progress();

    final pending = segments.where((segment) => segment.offset < segment.end).toList();
    final restored = task.currentBytes;
    if (pending.isNotEmpty) {
      // Negotiate with one remaining range before launching other requests.
      final firstStart = pending.first.offset;
      final first = await _get('bytes=$firstStart-${pending.first.end - 1}', validator: validator);
      if (first.statusCode == HttpStatus.ok) {
        await _downloadFull(first, target, reason: ArchiveTransferDecision.rangeNotHonored);
        return;
      }
      _checkRange(first, firstStart, pending.first.end - 1, total: total, uri: uri, validator: validator);
      _diagnose(restored == 0 ? ArchiveTransferDecision.segmented : ArchiveTransferDecision.resumed, first.statusCode,
          validator: validator, restoredBytes: restored, firstRangeStart: firstStart, streams: pending.length);
      try {
        await Future.wait([
          for (var i = 0; i < pending.length; i++)
            _worker(partial, pending[i], uri, validator, total, progress, response: i == 0 ? first : null),
        ]);
      } finally {
        // Commit offsets only after the writers have flushed and closed.
        final next = File('${state.path}.next');
        await next.writeAsString(jsonEncode(segments.map((s) => s.offset).toList()), flush: true);
        await next.rename(state.path);
      }
    } else {
      _diagnose(ArchiveTransferDecision.checkpointComplete, HttpStatus.partialContent, validator: validator, restoredBytes: restored);
    }
    _checkCancelled();
    if (_workerError case final error?) {
      throw error;
    }
    if (_fullResponse case final response?) {
      await _downloadFull(response, target, reason: ArchiveTransferDecision.rangeNotHonored);
      return;
    }
    if (!await compute(validateArchiveZip, partial.path)) {
      if (await state.exists()) {
        await state.delete();
      }
      throw const ArchiveTransferException('Archive ZIP integrity check failed.');
    }
    await _promote(partial, target);
    // Once promoted, a leftover checkpoint is harmless without its file.
    try {
      if (await state.exists()) {
        await state.delete();
      }
    } on FileSystemException {
      // Best effort after the final ZIP has already been committed.
    }
  }

  Future<void> _worker(
    File partial,
    _Segment segment,
    Uri uri,
    _ArchiveValidator validator,
    int total,
    void Function() progress, {
    _ArchiveResponse? response,
  }) async {
    final initialOffset = segment.offset;
    RandomAccessFile? file;
    try {
      response ??= await _get('bytes=${segment.offset}-${segment.end - 1}', validator: validator);
      if (response.statusCode == HttpStatus.ok) {
        if (_workerError == null && _fullResponse == null) {
          _fullResponse = response;
          _stopOtherRequests(keep: response);
        }
        return;
      }
      if (_fullResponse != null || _workerError != null) {
        return;
      }
      _checkRange(response, segment.offset, segment.end - 1, total: total, uri: uri, validator: validator);
      file = await partial.open(mode: FileMode.writeOnlyAppend);
      await file.setPosition(segment.offset);
      await _readExact(response, segment.end - segment.offset, write: (bytes) async {
        await file!.writeFrom(bytes);
        segment.offset += bytes.length;
        progress();
      });
      await file.flush();
    } catch (error) {
      // Never checkpoint a complete segment before exact EOF; malformed
      // responses and failed disk writes don't advance the checkpoint.
      final interrupted = error is SocketException || error is HttpException || error is TimeoutException || error is CancelException;
      if (!interrupted || segment.offset == segment.end) {
        segment.offset = initialOffset;
      } else if (file != null) {
        try {
          await file.flush();
        } on FileSystemException {
          segment.offset = initialOffset;
        }
      }
      if (_fullResponse == null && _workerError == null) {
        _workerError = error;
        _stopOtherRequests();
      }
    } finally {
      if (response != null && !identical(response, _fullResponse)) {
        _closeClient(response.client);
      }
      try {
        await file?.close();
      } on FileSystemException catch (error) {
        segment.offset = initialOffset;
        _workerError ??= error;
        _stopOtherRequests();
      }
    }
  }

  void _stopOtherRequests({_ArchiveResponse? keep}) {
    for (final client in _clients.toList()) {
      if (!identical(client, keep?.client)) {
        _closeClient(client);
      }
    }
  }

  Future<void> _downloadFull(_ArchiveResponse response, File target, {required ArchiveTransferDecision reason, int? exactRangeSize}) async {
    if (exactRangeSize == null &&
        (response.statusCode != HttpStatus.ok || response.headers.value(HttpHeaders.contentRangeHeader) != null)) {
      throw const ArchiveTransferException('Invalid full archive response.');
    }
    final length = exactRangeSize ?? response.body.contentLength;
    _diagnose(reason, response.statusCode, streams: 1);
    final scratch = await target.parent.createTemp('.jh-archive-');
    final partial = File(p.join(scratch.path, 'archive.zip'));
    RandomAccessFile? file;
    try {
      var received = 0;
      final prefix = <int>[];
      _report(0, length > 0 ? length : 0);
      await for (final bytes in response.body.timeout(receiveTimeout)) {
        _checkCancelled();
        received += bytes.length;
        if (length >= 0 && received > length) {
          throw const ArchiveTransferException('Archive exceeded its declared size.');
        }
        if (file == null) {
          final take = (4 - prefix.length).clamp(0, bytes.length);
          prefix.addAll(bytes.take(take));
          if (prefix.length < 4) {
            continue;
          }
          if (prefix[0] != 0x50 || prefix[1] != 0x4b || prefix[2] != 3 || prefix[3] != 4) {
            throw const ArchiveTransferException('Archive server did not return a ZIP file.');
          }
          file = await partial.open(mode: FileMode.writeOnly);
          await file.writeFrom(prefix);
          await file.writeFrom(bytes, take);
        } else {
          await file.writeFrom(bytes);
        }
        _report(received, length > 0 ? length : 0);
      }
      await file?.close();
      file = null;
      _checkCancelled();
      if ((length >= 0 && received != length) || !await compute(validateArchiveZip, partial.path)) {
        throw const ArchiveTransferException('Archive ZIP integrity check failed.');
      }
      await _promote(partial, target);
      _report(received, received);
    } finally {
      _closeClient(response.client);
      try {
        await file?.close();
      } finally {
        // Only scratch data created by this run is removed.
        if (await partial.exists()) {
          await partial.delete();
        }
        await scratch.delete();
      }
    }
  }

  Future<void> _promote(File partial, File target) async {
    if (await FileSystemEntity.type(target.path, followLinks: false) != FileSystemEntityType.notFound) {
      throw const ArchiveTransferException('Archive destination already exists; it was not overwritten.');
    }
    _checkCancelled();
    await partial.rename(target.path);
  }

  void _report(int current, int total) {
    task.currentBytes = current;
    task.onProgress(current, total);
  }

  void _diagnose(
    ArchiveTransferDecision decision,
    int status, {
    _ArchiveValidator? validator,
    int restoredBytes = 0,
    int? firstRangeStart,
    int streams = 0,
  }) {
    task.onDiagnostic?.call((
      decision: decision,
      dateValidator: validator?.isDate,
      status: status,
      restoredBytes: restoredBytes,
      firstRangeStart: firstRangeStart,
      streams: streams,
    ));
  }
}

class _Segment {
  _Segment(this.start, this.end) : offset = start;

  final int start;
  final int end;
  int offset;
}
