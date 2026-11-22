import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show compute, listEquals;
import 'package:flutter_socks_proxy/socks_proxy.dart';
import 'package:j_downloader/j_downloader.dart' show ProxyConfig;
import 'package:path/path.dart' as p;

import '../exception/cancel_exception.dart';
import 'archive_zip_validation.dart';

class ArchiveTransferException implements Exception {
  const ArchiveTransferException(this.message, {this.statusCode, this.resumeBlocked = false});

  final String message;
  final int? statusCode;
  final bool resumeBlocked;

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
  legacyRange,
  resumeBlocked,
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
    this.checkpointScope = '',
    this.isLegacyRangeHost = isOfficialArchiveHost,
  });

  final String url;
  final String savePath;
  final String checkpointScope;
  final bool Function(Uri) isLegacyRangeHost;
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

  static bool isOfficialArchiveHost(Uri uri) {
    if (uri.scheme != 'https' || uri.userInfo.isNotEmpty || uri.port != 443) return false;
    return ['e-hentai.org', 'exhentai.org', 'hath.network']
        .any((domain) => uri.host == domain || uri.host.endsWith('.$domain'));
  }

  /// Called only for a user-deleted task, after its writer has stopped.
  /// The previous downloader's .jdtemp and ranged checkpoints are untouched.
  static Future<void> discardSequentialCheckpoint(String savePath, String scope) async {
    for (final suffix in ['json', 'part', 'json.next', 'ranges', 'ranges.next']) {
      final file = _ArchiveRun.checkpointSidecar(File(savePath), scope, suffix);
      if (await FileSystemEntity.type(file.path, followLinks: false) == FileSystemEntityType.file) {
        await file.delete();
      }
    }
  }

  Future<void> start({bool restartFromZero = false}) {
    if (_completion case final running?) {
      return running;
    }
    final run = _run = _ArchiveRun(this);
    activeIsolateCount = isolateCount.clamp(1, 10);
    return _completion = run.download(restartFromZero: restartFromZero).whenComplete(() {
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
  Future<bool>? _locationErrorProbe;
  static const _locationErrorMessage = 'This archive session has been used from too many different locations.';
  static const _maxArchiveErrorBytes = 16 * 1024;
  static final _locationErrorPattern = RegExp(
    r'(?:this|the) archive session has been used from too many different locations',
    caseSensitive: false,
  );
  static final _range = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$');
  static final _strongETag = RegExp(r'^"[^"\x00-\x20\x7f]*"$');
  static final _digestPattern = RegExp(r'^[a-f0-9]{64}$');
  static const _resumeBlocked = ArchiveTransferException(
    'The archive server did not accept the saved download offset.',
    resumeBlocked: true,
  );

  static String _hash(Object value) => sha256.convert(utf8.encode(jsonEncode(value))).toString();

  String get _source => _hash(task.url);

  static File checkpointSidecar(File target, String scope, String suffix) {
    final key = _hash([p.basename(target.path), scope]);
    return File(p.join(target.parent.path, '.jht-${key.substring(0, 32)}.$suffix'));
  }

  File _sidecar(File target, String suffix) => checkpointSidecar(target, task.checkpointScope, suffix);

  File _rangedPointer(File target) => _sidecar(target, 'ranges');

  Future<bool> _isRegularOrMissing(File file) async {
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type != FileSystemEntityType.file && type != FileSystemEntityType.notFound) {
      throw const ArchiveTransferException('Archive checkpoint path is not a regular file.');
    }
    return type == FileSystemEntityType.file;
  }

  Future<void> _writeSidecar(File file, String content) async {
    final next = File('${file.path}.next');
    await _isRegularOrMissing(next);
    await next.writeAsString(content, flush: true);
    await next.rename(file.path);
  }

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

  Future<void> download({required bool restartFromZero}) async {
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

      if (restartFromZero) {
        final full = await _get(null);
        await _downloadFull(full, target, reason: ArchiveTransferDecision.fullResponse);
        return;
      }
      final linear = await _loadLinear(target);
      if (linear != null) {
        await _resumeLinear(target, linear);
        return;
      }

      final probe = await _get('bytes=0-0');
      if (probe.statusCode == HttpStatus.ok) {
        await _handleFullProbe(probe, target);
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
          await _fallbackFull(single, target, reason: reason);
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
        throw const ArchiveTransferException(
            'Could not read or write archive data. Check storage space and permissions.');
      }
      throw const ArchiveTransferException('Archive connection was interrupted.');
    } finally {
      _stopOtherRequests();
    }
  }

  Future<_ArchiveResponse> _get(
    String? range, {
    _ArchiveValidator? validator,
    Uri? endpoint,
    bool head = false,
  }) async {
    final response = await _openArchiveRequest(range, validator: validator, endpoint: endpoint, head: head);
    try {
      final status = response.statusCode;
      if (head && (status == HttpStatus.methodNotAllowed || status == HttpStatus.notImplemented)) {
        return response;
      }
      if (status != HttpStatus.ok && (head || status != HttpStatus.partialContent)) {
        _diagnose(ArchiveTransferDecision.httpRejected, status);
        var message = 'Archive server returned HTTP $status.';
        if (status == HttpStatus.notFound || status == HttpStatus.gone) {
          final confirmed = (!head && await _isLocationError(response)) ||
              ((head || range != null) &&
                  _canUseLegacy(response.uri) &&
                  await (_locationErrorProbe ??= _probeLocationError(response.uri)));
          _checkCancelled();
          if (confirmed) {
            message = _locationErrorMessage;
          }
        }
        throw ArchiveTransferException(message, statusCode: status);
      }
      final type = response.headers.value(HttpHeaders.contentTypeHeader)?.toLowerCase() ?? '';
      final encoding = response.headers.value(HttpHeaders.contentEncodingHeader)?.toLowerCase();
      if (type.contains('html') || type.contains('json') || (encoding != null && encoding != 'identity')) {
        throw const ArchiveTransferException('Archive server returned unexpected content instead of a ZIP.');
      }
      return response;
    } catch (_) {
      _closeClient(response.client);
      rethrow;
    }
  }

  Future<_ArchiveResponse> _openArchiveRequest(
    String? range, {
    _ArchiveValidator? validator,
    Uri? endpoint,
    bool head = false,
  }) async {
    _checkCancelled();
    final client = createProxyHttpClient()
      ..connectionTimeout = connectionTimeout
      ..autoUncompress = false
      ..findProxy = ProxyConfig.toFindProxy(proxyConfig);
    _clients.add(client);
    try {
      var uri = endpoint ?? Uri.parse(task.url);
      final request = await client.openUrl(head ? 'HEAD' : 'GET', uri).timeout(connectionTimeout);
      // Compatibility requests are sent directly to the already-resolved
      // trusted endpoint, and must not forward the legacy header elsewhere.
      if (endpoint != null) request.followRedirects = false;
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      if (range != null) {
        request.headers
            .set(endpoint == null ? HttpHeaders.rangeHeader : 'Range', range, preserveHeaderCase: endpoint != null);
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
      return response;
    } catch (_) {
      _closeClient(client);
      rethrow;
    }
  }

  Future<bool> _isLocationError(_ArchiveResponse response) async {
    final bytes = <int>[];
    Future<bool> read() async {
      await for (final chunk in response.body) {
        bytes.addAll(chunk.take(_maxArchiveErrorBytes - bytes.length));
        if (bytes.length >= _maxArchiveErrorBytes) break;
      }
      final text =
          utf8.decode(bytes, allowMalformed: true).replaceAll(RegExp(r'<[^>]*>'), ' ').replaceAll(RegExp(r'\s+'), ' ');
      return _locationErrorPattern.hasMatch(text);
    }

    try {
      return await read().timeout(receiveTimeout, onTimeout: () => false);
    } on IOException {
      return false;
    } finally {
      _closeClient(response.client);
    }
  }

  // Some upstream HEAD/Range errors omit the reason returned by a plain GET.
  // Probe once per run, against the same trusted URL only; no re-unlock, no ZIP
  // writes and no server-provided text enters a notification or log.
  Future<bool> _probeLocationError(Uri endpoint) async {
    _ArchiveResponse? response;
    try {
      response = await _openArchiveRequest(null, endpoint: endpoint);
      if (response.statusCode != HttpStatus.notFound && response.statusCode != HttpStatus.gone) return false;
      return await _isLocationError(response);
    } on IOException {
      return false;
    } on TimeoutException {
      return false;
    } finally {
      if (response != null) _closeClient(response.client);
    }
  }

  bool _canUseLegacy(Uri endpoint) => task.isLegacyRangeHost(Uri.parse(task.url)) && task.isLegacyRangeHost(endpoint);

  Future<int?> _legacySize(_ArchiveResponse full) async {
    final head = await _get(null, endpoint: full.uri, head: true);
    try {
      final size = head.statusCode == HttpStatus.ok && head.body.contentLength > 0
          ? head.body.contentLength
          : full.body.contentLength;
      return size > 0 ? size : null;
    } finally {
      _closeClient(head.client);
    }
  }

  Future<void> _handleFullProbe(_ArchiveResponse response, File target) async {
    final checkpoint = await _readRangedPointer(target);
    if (_canUseLegacy(response.uri)) {
      final total = await _legacySize(response);
      if (total != null) {
        if (checkpoint != null) {
          final validator = _validatorFor(response.headers);
          if (validator == null ||
              checkpoint.total != total ||
              _rangeCheckpointId(target, response.uri, validator, total, checkpoint.count) != checkpoint.id) {
            _report(checkpoint.restored, checkpoint.total);
            _blockResume(response, restored: checkpoint.restored);
          }
          _closeClient(response.client);
          return _downloadRanges(target, response.uri, validator, total, legacyCheckpointCount: checkpoint.count);
        }
        _closeClient(response.client);
        final legacy = await _get('0-${total - 1}', endpoint: response.uri);
        if (legacy.statusCode == HttpStatus.partialContent) {
          _checkRange(legacy, 0, total - 1, total: total, uri: response.uri);
          return _downloadFull(legacy, target, reason: ArchiveTransferDecision.legacyRange, exactRangeSize: total);
        }
        return _downloadFull(legacy, target, reason: ArchiveTransferDecision.rangeNotHonored);
      }
    }
    if (checkpoint != null) {
      _report(checkpoint.restored, checkpoint.total);
      _blockResume(response, restored: checkpoint.restored);
    }
    return _downloadFull(response, target, reason: ArchiveTransferDecision.fullResponse);
  }

  Future<void> _fallbackFull(_ArchiveResponse response, File target, {required ArchiveTransferDecision reason}) async {
    final checkpoint = await _readRangedPointer(target);
    if (checkpoint != null) {
      _report(checkpoint.restored, checkpoint.total);
      _blockResume(response, restored: checkpoint.restored);
    }
    return _downloadFull(response, target, reason: reason);
  }

  Never _blockResume(_ArchiveResponse response, {int restored = 0}) {
    _diagnose(ArchiveTransferDecision.resumeBlocked, response.statusCode, restoredBytes: restored);
    _closeClient(response.client);
    throw _resumeBlocked;
  }

  Future<_LinearCheckpoint?> _loadLinear(File target) async {
    final partial = _sidecar(target, 'part');
    final state = _sidecar(target, 'json');
    if (!await _isRegularOrMissing(partial)) return null;
    if (!await _isRegularOrMissing(state) || await state.length() > 4096) throw _resumeBlocked;
    try {
      final saved = jsonDecode(await state.readAsString());
      if (saved case [int offset, int? total, String source, String uri, String? tag, bool? date]
          when offset > 0 &&
              (total == null || offset <= total) &&
              offset <= await partial.length() &&
              _digestPattern.hasMatch(source) &&
              _digestPattern.hasMatch(uri)) {
        _ArchiveValidator? validator;
        if (tag != null) {
          if (date == null || (date ? _strictHttpDate([tag]) == null : !_strongETag.hasMatch(tag)))
            throw _resumeBlocked;
          validator = _ArchiveValidator(tag, isDate: date);
        } else if (date != null) {
          throw _resumeBlocked;
        }
        return _LinearCheckpoint(offset, total, source, uri, validator);
      }
    } on FormatException {
      // A malformed sidecar has no trusted offset.
    }
    throw _resumeBlocked;
  }

  Future<void> _resumeLinear(File target, _LinearCheckpoint saved) async {
    _report(saved.offset, saved.total ?? 0);
    if (saved.source != _source) throw _resumeBlocked;
    // Re-read a bounded overlap, even when the server has no strong validator.
    final overlap = (saved.offset ~/ 2).clamp(1, 32768);
    final start = saved.offset - overlap;
    final requestedEnd = saved.total == null ? '' : '${saved.total! - 1}';
    var response = await _get('bytes=$start-$requestedEnd', validator: saved.validator);
    if (saved.endpoint != _hash(response.uri.toString())) {
      _blockResume(response, restored: saved.offset);
    }
    var legacy = false;
    if (response.statusCode == HttpStatus.ok && _canUseLegacy(response.uri)) {
      final total = saved.total ?? await _legacySize(response);
      if (total != null && total >= saved.offset) {
        final uri = response.uri;
        _closeClient(response.client);
        response = await _get('$start-${total - 1}', endpoint: uri);
        legacy = true;
      }
    }
    if (response.statusCode == HttpStatus.ok) {
      _blockResume(response, restored: saved.offset);
    }
    final match = _rangeMatch(response);
    final total = int.tryParse(match?[3] ?? '');
    if (total == null ||
        total < saved.offset ||
        (legacy &&
            saved.validator != null &&
            _hash(_validatorFor(response.headers)?.checkpointKey ?? '') != _hash(saved.validator!.checkpointKey))) {
      _blockResume(response, restored: saved.offset);
    }
    _checkRange(response, start, total - 1,
        total: saved.total, validator: saved.validator, restoredOnMismatch: saved.offset);
    return _writeLinear(response, target,
        total: total, start: start, saved: saved, reason: ArchiveTransferDecision.resumed);
  }

  RegExpMatch? _rangeMatch(_ArchiveResponse response) {
    final values = response.headers[HttpHeaders.contentRangeHeader];
    return values?.length == 1 ? _range.firstMatch(values!.single) : null;
  }

  int _checkRange(
    _ArchiveResponse response,
    int start,
    int end, {
    int? total,
    Uri? uri,
    _ArchiveValidator? validator,
    int? restoredOnMismatch,
  }) {
    final match = _rangeMatch(response);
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
      if (restoredOnMismatch != null) _blockResume(response, restored: restoredOnMismatch);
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

  Future<({String id, int total, int restored, int count})?> _readRangedPointer(File target) async {
    final pointer = _rangedPointer(target);
    if (!await _isRegularOrMissing(pointer) || await pointer.length() != 32) return null;
    final id = await pointer.readAsString();
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) return null;
    final path = p.join(target.parent.path, '.jhr-$id');
    final partial = File(path);
    final state = File('$path.json');
    if (!await _isRegularOrMissing(partial) || !await _isRegularOrMissing(state) || await state.length() > 4096)
      return null;
    try {
      final offsets = jsonDecode(await state.readAsString());
      final total = await partial.length();
      if (offsets is! List || offsets.isEmpty || offsets.length > 10 || offsets.length > total) return null;
      final stride = total ~/ offsets.length;
      var restored = 0;
      for (var i = 0; i < offsets.length; i++) {
        final offset = offsets[i];
        final end = i == offsets.length - 1 ? total : (i + 1) * stride;
        if (offset is! int || offset < i * stride || offset > end) return null;
        restored += offset - i * stride;
      }
      return restored > 0 ? (id: id, total: total, restored: restored, count: offsets.length) : null;
    } on FormatException {
      return null;
    }
  }

  String _rangeCheckpointId(File target, Uri uri, _ArchiveValidator validator, int total, int count) =>
      _hash([p.basename(target.path), uri.toString(), validator.checkpointKey, total, count]).substring(0, 32);

  Future<_ArchiveResponse> _getSegment(int start, int end, Uri uri, _ArchiveValidator validator, bool legacy) =>
      legacy ? _get('$start-$end', endpoint: uri) : _get('bytes=$start-$end', validator: validator);

  void _checkSegment(_ArchiveResponse response, int start, int end, int total, Uri uri, _ArchiveValidator validator,
      bool legacy, int restored) {
    _checkRange(response, start, end,
        total: total, uri: uri, validator: validator, restoredOnMismatch: restored > 0 ? restored : null);
    if (legacy && _hash(_validatorFor(response.headers)?.checkpointKey ?? '') != _hash(validator.checkpointKey)) {
      _blockResume(response, restored: restored);
    }
  }

  Future<void> _downloadRanges(File target, Uri uri, _ArchiveValidator validator, int total,
      {int? legacyCheckpointCount}) async {
    final concurrency = task.activeIsolateCount.clamp(1, total);
    String checkpointId(int count) => _rangeCheckpointId(target, uri, validator, total, count);
    File partialOf(int count) => File(p.join(target.parent.path, '.jhr-${checkpointId(count)}'));
    // Reuse the old layout when the user changes the number of workers.
    // The worker limit is independent of the saved segment boundaries.
    var count = legacyCheckpointCount ?? concurrency;
    for (final candidate in [
      if (legacyCheckpointCount != null) legacyCheckpointCount,
      concurrency,
      for (var i = 1; i <= 10 && i <= total; i++)
        if (i != concurrency) i
    ]) {
      final existing = partialOf(candidate);
      final checkpoint = File('${existing.path}.json');
      if (await _isRegularOrMissing(existing) &&
          await existing.length() == total &&
          await _isRegularOrMissing(checkpoint) &&
          await checkpoint.length() <= 4096) {
        count = candidate;
        break;
      }
    }
    final stride = total ~/ count;
    // Same-volume, entity-specific checkpoint. No signed URL is stored.
    final partial = partialOf(count);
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
      var legacy = legacyCheckpointCount != null;
      var first = await _getSegment(firstStart, pending.first.end - 1, uri, validator, legacy);
      if (first.statusCode == HttpStatus.ok &&
          restored > 0 &&
          !legacy &&
          _canUseLegacy(first.uri) &&
          first.uri == uri) {
        _closeClient(first.client);
        first = await _getSegment(firstStart, pending.first.end - 1, uri, validator, true);
        legacy = true;
      }
      if (first.statusCode == HttpStatus.ok) {
        if (restored > 0) _blockResume(first, restored: restored);
        await _fallbackFull(first, target, reason: ArchiveTransferDecision.rangeNotHonored);
        return;
      }
      _checkSegment(first, firstStart, pending.first.end - 1, total, uri, validator, legacy, restored);
      _diagnose(restored == 0 ? ArchiveTransferDecision.segmented : ArchiveTransferDecision.resumed, first.statusCode,
          validator: validator,
          restoredBytes: restored,
          firstRangeStart: firstStart,
          streams: pending.length.clamp(1, concurrency));
      try {
        for (var base = 0; base < pending.length; base += concurrency) {
          _checkCancelled();
          if (_workerError != null || _fullResponse != null) break;
          await Future.wait([
            for (var i = base; i < pending.length && i < base + concurrency; i++)
              _worker(partial, pending[i], uri, validator, total, progress,
                  legacy: legacy, restored: restored, response: i == 0 ? first : null),
          ]);
        }
      } finally {
        // Commit offsets only after the writers have flushed and closed.
        await _writeSidecar(state, jsonEncode(segments.map((s) => s.offset).toList()));
        if (segments.any((s) => s.offset > s.start)) {
          final pointer = _rangedPointer(target);
          await _isRegularOrMissing(pointer);
          await _writeSidecar(pointer, checkpointId(count));
        }
      }
    } else {
      _diagnose(ArchiveTransferDecision.checkpointComplete, HttpStatus.partialContent,
          validator: validator, restoredBytes: restored);
    }
    _checkCancelled();
    if (_workerError case final error?) {
      throw error;
    }
    if (_fullResponse case final response?) {
      if (restored > 0) _blockResume(response, restored: restored);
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
    required bool legacy,
    required int restored,
    _ArchiveResponse? response,
  }) async {
    final initialOffset = segment.offset;
    RandomAccessFile? file;
    try {
      response ??= await _getSegment(segment.offset, segment.end - 1, uri, validator, legacy);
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
      _checkSegment(response, segment.offset, segment.end - 1, total, uri, validator, legacy, restored);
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
      final interrupted =
          error is SocketException || error is HttpException || error is TimeoutException || error is CancelException;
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

  Future<void> _downloadFull(_ArchiveResponse response, File target,
      {required ArchiveTransferDecision reason, int? exactRangeSize}) async {
    if (exactRangeSize == null &&
        (response.statusCode != HttpStatus.ok || response.headers.value(HttpHeaders.contentRangeHeader) != null)) {
      throw const ArchiveTransferException('Invalid full archive response.');
    }
    final length = exactRangeSize ?? response.body.contentLength;
    return _writeLinear(response, target, total: length < 0 ? null : length, start: 0, reason: reason);
  }

  Future<void> _writeLinear(
    _ArchiveResponse response,
    File target, {
    required int? total,
    required int start,
    required ArchiveTransferDecision reason,
    _LinearCheckpoint? saved,
  }) async {
    final partial = _sidecar(target, 'part');
    final state = _sidecar(target, 'json');
    final hasPartial = await _isRegularOrMissing(partial);
    final hasState = await _isRegularOrMissing(state);
    final retained = saved?.offset ?? 0;
    final validator = saved?.validator ?? _validatorFor(response.headers);
    final compareLength = retained - start;
    final compare = <int>[];
    if (saved != null) {
      if (!hasPartial || !hasState) throw _resumeBlocked;
      final reader = await partial.open();
      try {
        await reader.setPosition(start);
        compare.addAll(await reader.read(compareLength));
      } finally {
        await reader.close();
      }
      if (compare.length != compareLength) throw _resumeBlocked;
    } else {
      // The explicit restart is the only path that can reach here with a
      // known sequential checkpoint. Don't leave old offsets for a new file.
      if (hasState) await state.delete();
      if (hasPartial) await partial.delete();
      _diagnose(reason, response.statusCode, streams: 1);
      _report(0, total ?? 0);
    }

    RandomAccessFile? file;
    var received = start;
    var written = retained;
    var verified = 0;
    var preserve = false;
    var promoted = false;
    final prefix = <int>[];
    try {
      await for (final bytes in response.body.timeout(receiveTimeout)) {
        _checkCancelled();
        received += bytes.length;
        if (total != null && received > total) {
          if (saved != null) _blockResume(response, restored: retained);
          throw const ArchiveTransferException('Archive exceeded its declared size.');
        }
        var begin = 0;
        if (verified < compareLength) {
          final take = (compareLength - verified).clamp(0, bytes.length);
          if (!listEquals(bytes.sublist(0, take), compare.sublist(verified, verified + take))) {
            _blockResume(response, restored: retained);
          }
          verified += take;
          begin = take;
          if (verified == compareLength) {
            _diagnose(reason, response.statusCode,
                validator: validator, restoredBytes: retained, firstRangeStart: start, streams: 1);
          }
          if (begin == bytes.length) continue;
        }
        if (file == null) {
          if (saved != null) {
            file = await partial.open(mode: FileMode.writeOnlyAppend);
            await file.truncate(retained);
            await file.setPosition(retained);
          } else {
            final take = (4 - prefix.length).clamp(0, bytes.length);
            prefix.addAll(bytes.take(take));
            if (prefix.length < 4) continue;
            if (!listEquals(prefix, const [0x50, 0x4b, 3, 4])) {
              throw const ArchiveTransferException('Archive server did not return a ZIP file.');
            }
            file = await partial.open(mode: FileMode.writeOnly);
            await file.writeFrom(prefix);
            written += prefix.length;
            begin = take;
          }
        }
        await file.writeFrom(bytes, begin);
        written += bytes.length - begin;
        _report(written, total ?? 0);
      }
      _checkCancelled();
      if ((total != null && received != total) || verified != compareLength || written != received || written < 4) {
        if (saved != null) _blockResume(response, restored: retained);
        throw const ArchiveTransferException('Archive response is incomplete.');
      }
      await file?.flush();
      await file?.close();
      file = null;
      if (!await compute(validateArchiveZip, partial.path)) {
        if (saved != null) _blockResume(response, restored: retained);
        throw const ArchiveTransferException('Archive ZIP integrity check failed.');
      }
      await _promote(partial, target);
      promoted = true;
      if (await _isRegularOrMissing(state)) {
        try {
          await state.delete();
        } on FileSystemException {
          // A stale state file without its partial cannot be resumed.
        }
      }
      _report(received, received);
    } catch (error) {
      preserve =
          error is CancelException || error is SocketException || error is HttpException || error is TimeoutException;
      rethrow;
    } finally {
      _closeClient(response.client);
      try {
        await file?.flush();
      } finally {
        await file?.close();
      }
      // Only checkpoint data after the writer has flushed and closed.
      if (preserve && written > retained && verified == compareLength) {
        await _writeSidecar(
            state,
            jsonEncode([
              written,
              total,
              _source,
              _hash(response.uri.toString()),
              validator?.value,
              validator?.isDate,
            ]));
      } else if (!promoted && saved == null && await _isRegularOrMissing(partial)) {
        await partial.delete();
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

class _LinearCheckpoint {
  const _LinearCheckpoint(this.offset, this.total, this.source, this.endpoint, this.validator);
  final int offset;
  final int? total;
  final String source;
  final String endpoint;
  final _ArchiveValidator? validator;
}

class _Segment {
  _Segment(this.start, this.end) : offset = start;

  final int start;
  final int end;
  int offset;
}
