import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;
import '../database/dao/gallery_image_dao.dart';
import '../database/database.dart';
import '../model/download_batch_update.dart';
import '../model/download_multi_select_toolbar.dart';
import '../model/gallery_detail.dart';
import '../model/gallery_image.dart';
import '../model/gallery_url.dart';
import '../network/eh_request.dart';
import '../utils/batch_update_control.dart';
import '../utils/convert_util.dart';
import '../utils/eh_spider_parser.dart';
import '../utils/file_util.dart';
import 'archive_download_service.dart';
import 'archive_quote_service.dart';
import 'background_task_service.dart';
import 'batch_update_background_bridge.dart';
import 'download_batch_update_service.dart';
import 'download_gallery_versions.dart';
import 'gallery_download/download_path_resolver.dart';
import 'gallery_download/gallery_download_service.dart';
import 'log.dart';

ArchiveDownloadedData buildArchiveUpdateData(BatchUpdateSource source,
        GalleryDetail target, ArchiveUpdateQuote quote, DateTime now) =>
    ArchiveDownloadedData(
      gid: target.galleryUrl.gid,
      token: target.galleryUrl.token,
      title: target.japaneseTitle ?? target.rawTitle,
      category: target.category,
      pageCount: target.pageCount,
      galleryUrl: target.galleryUrl.url,
      coverUrl: target.cover.url,
      uploader: target.uploader,
      size: quote.sizeBytes,
      publishTime: target.publishTime,
      archiveStatusCode: ArchiveStatus.unlocking.code,
      archivePageUrl: target.archivePageUrl,
      isOriginal: source.original,
      insertTime: now.toString(),
      sortOrder: 0,
      groupName: source.group,
      tags: tagMap2TagString(target.tags),
      tagRefreshTime: now.toString(),
      parseSource: source.parseSource,
    );

class DownloadBatchUpdateBackend extends BatchUpdateBackend {
  final BatchUpdateRequestGate _requests = BatchUpdateRequestGate();
  final BatchArchiveSlot _archiveSlot = BatchArchiveSlot();
  int? _botBalance;

  @override
  void beginSession() => _botBalance = null;
  @override
  bool get globallyPaused => backgroundTaskService.isGloballyPaused;

  @override
  bool eligible(BatchUpdateSource source) {
    if (GalleryUrl.tryParse(source.galleryUrl)?.gid != source.gid) {
      return false;
    }
    if (source.kind == DownloadToolbarKind.gallery) {
      final old = galleryDownloadService.galleryDownloadInfos[source.gid];
      return old != null &&
          old.galleryUrl == source.galleryUrl &&
          old.downloadProgress.downloadStatus == DownloadStatus.downloaded &&
          !galleryDownloadService.isUpdatingDependent(source.gid);
    }
    final old = archiveDownloadService.archives
        .where((item) => item.gid == source.gid)
        .firstOrNull;
    return old != null &&
        archiveDownloadService
                .archiveDownloadInfos[source.gid]?.archiveStatus ==
            ArchiveStatus.completed &&
        old.galleryUrl == source.galleryUrl &&
        old.groupName == source.group &&
        old.isOriginal == source.original &&
        old.parseSource == source.parseSource;
  }

  @override
  bool exists(BatchUpdateSource source, int targetGid) =>
      source.kind == DownloadToolbarKind.gallery
          ? galleryDownloadService.containGallery(targetGid)
          : archiveDownloadService.containArchive(targetGid);

  ArchiveDownloadedData? _archive(int gid) => archiveDownloadService.archives
      .where((item) => item.gid == gid)
      .firstOrNull;

  @override
  GalleryImage? sourceCover(BatchUpdateSource source) {
    if (source.kind == DownloadToolbarKind.gallery) {
      final gallery = galleryDownloadService.galleryDownloadInfos[source.gid];
      final cover = gallery?.coverImage;
      return gallery?.galleryUrl == source.galleryUrl &&
              cover?.downloadStatus == DownloadStatus.downloaded
          ? cover
          : null;
    }
    final archive = _archive(source.gid);
    return archive != null &&
            archive.galleryUrl == source.galleryUrl &&
            archive.coverUrl.isNotEmpty
        ? GalleryImage(url: archive.coverUrl)
        : null;
  }

  @override
  bool targetCompleted(BatchUpdateItem item) {
    final source = item.source;
    final target = item.target;
    final registeredAt = item.registeredTargetInsertTime;
    if (item.status != BatchUpdateItemStatus.submitted ||
        target == null ||
        registeredAt == null ||
        target.galleryUrl.gid == source.gid ||
        target.pageCount <= 0) {
      return false;
    }
    final gid = target.galleryUrl.gid;
    if (source.kind == DownloadToolbarKind.gallery) {
      final replacement = galleryDownloadService.galleryDownloadInfos[gid];
      return replacement != null &&
          replacement.insertTime == registeredAt &&
          replacement.galleryUrl == target.galleryUrl.url &&
          replacement.oldVersionGalleryUrl == source.galleryUrl &&
          replacement.downloadOriginalImage == source.original &&
          replacement.pageCount == target.pageCount &&
          replacement.downloadProgress.downloadStatus ==
              DownloadStatus.downloaded;
    }
    final replacement = _archive(gid);
    return replacement != null &&
        replacement.insertTime == registeredAt &&
        replacement.galleryUrl == target.galleryUrl.url &&
        replacement.isOriginal == source.original &&
        replacement.pageCount == target.pageCount &&
        archiveDownloadService.archiveDownloadInfos[gid]?.archiveStatus ==
            ArchiveStatus.completed;
  }

  @override
  bool canDeleteOld(BatchUpdateItem item) {
    final source = item.source;
    if (source.insertTime == null ||
        !targetCompleted(item) ||
        !eligible(source)) {
      return false;
    }
    final newGid = item.target!.galleryUrl.gid;
    if (source.kind == DownloadToolbarKind.gallery) {
      final old = galleryDownloadService.galleryDownloadInfos[source.gid];
      // Another unfinished version may still be copying the old images.
      return !galleryDownloadService.isDeletionBusy(source.gid) &&
          !galleryDownloadService.isDeletionBusy(newGid) &&
          old?.insertTime == source.insertTime &&
          old?.downloadOriginalImage == source.original &&
          !galleryDownloadService.galleries.any((gallery) =>
              gallery.oldVersionGalleryUrl == source.galleryUrl &&
              gallery.downloadProgress.downloadStatus !=
                  DownloadStatus.downloaded);
    }
    return !archiveDownloadService.isDeletionBusy(source.gid) &&
        !archiveDownloadService.isDeletionBusy(newGid) &&
        _archive(source.gid)?.insertTime == source.insertTime;
  }

  /// Guard destructive cleanup against missing output, aliases and stale
  /// records. This does not modify files until the normal delete API is called.
  @override
  Future<bool> deleteOld(BatchUpdateItem item) async {
    if (!canDeleteOld(item)) {
      return false;
    }
    final source = item.source;
    final target = item.target!;
    final gid = target.galleryUrl.gid;
    if (source.kind == DownloadToolbarKind.gallery) {
      final old = galleryDownloadService.galleryDownloadInfos[source.gid]!;
      final replacement = galleryDownloadService.galleryDownloadInfos[gid]!;
      final oldDir = DownloadPathResolver.computeGalleryDownloadAbsolutePath(
          old.toGalleryDownloadedData());
      final newDir = DownloadPathResolver.computeGalleryDownloadAbsolutePath(
          replacement.toGalleryDownloadedData());
      if (!await _distinctDirectories(oldDir, newDir)) {
        return false;
      }
      final images = await GalleryImageDao.selectImagesByGalleryId(gid);
      if (images.length != target.pageCount) {
        return false;
      }
      for (var i = 0; i < images.length; i++) {
        final image = images[i];
        final path = image.path;
        if (image.serialNo != i ||
            image.downloadStatusIndex != DownloadStatus.downloaded.index ||
            path.isEmpty) {
          return false;
        }
        final absolute = p.normalize(DownloadPathResolver
            .computeImageDownloadAbsolutePathFromRelativePath(path));
        if (!p.equals(p.normalize(newDir), p.dirname(absolute)) ||
            !await _nonEmptyFile(absolute)) {
          return false;
        }
      }
      if (!canDeleteOld(item) ||
          !identical(
              galleryDownloadService.galleryDownloadInfos[source.gid], old) ||
          !identical(
              galleryDownloadService.galleryDownloadInfos[gid], replacement) ||
          !p.equals(
              oldDir,
              DownloadPathResolver.computeGalleryDownloadAbsolutePath(
                  old.toGalleryDownloadedData())) ||
          !p.equals(
              newDir,
              DownloadPathResolver.computeGalleryDownloadAbsolutePath(
                  replacement.toGalleryDownloadedData()))) {
        return false;
      }
      await galleryDownloadService.deleteGallery(old, keepGid: gid);
      return !galleryDownloadService.containGallery(source.gid);
    }

    final old = _archive(source.gid)!;
    final replacement = _archive(gid)!;
    final oldDir = archiveDownloadService.computeArchiveUnpackingPath(old);
    final newDir =
        archiveDownloadService.computeArchiveUnpackingPath(replacement);
    if (!await _distinctDirectories(oldDir, newDir)) {
      return false;
    }
    var files = 0;
    await for (final entry in Directory(newDir).list(followLinks: false)) {
      if (entry is File &&
          FileUtil.isImageExtension(entry.path) &&
          await _nonEmptyFile(entry.path)) {
        files++;
      }
    }
    if (files < target.pageCount ||
        !canDeleteOld(item) ||
        !p.equals(
            oldDir,
            archiveDownloadService
                .computeArchiveUnpackingPath(_archive(source.gid)!)) ||
        !p.equals(
            newDir,
            archiveDownloadService
                .computeArchiveUnpackingPath(_archive(gid)!))) {
      return false;
    }
    await archiveDownloadService.deleteArchive(source.gid, keepGid: gid);
    return !archiveDownloadService.containArchive(source.gid);
  }

  Future<bool> _distinctDirectories(String old, String replacement) async {
    if (await FileSystemEntity.type(old, followLinks: false) !=
            FileSystemEntityType.directory ||
        await FileSystemEntity.type(replacement, followLinks: false) !=
            FileSystemEntityType.directory) {
      return false;
    }
    final source = await Directory(old).resolveSymbolicLinks();
    final target = await Directory(replacement).resolveSymbolicLinks();
    return p.equals(p.dirname(source), p.dirname(target)) &&
        !p.equals(source, target) &&
        !await FileSystemEntity.identical(source, target);
  }

  Future<bool> _nonEmptyFile(String path) async =>
      await FileSystemEntity.type(path, followLinks: false) ==
          FileSystemEntityType.file &&
      await File(path).length() > 0;

  Future<T> _read<T>(CancelToken cancel, Future<T> Function() request) async {
    for (int attempt = 0;; attempt++) {
      try {
        return await _requests.request(cancel, request);
      } on DioException catch (error) {
        if (attempt >= 1 ||
            cancel.isCancelled ||
            error.type == DioExceptionType.cancel) {
          rethrow;
        }
      }
    }
  }

  @override
  Future<GalleryDetail> detail(GalleryUrl url, CancelToken cancel) async {
    final response = await _read(
        cancel,
        () => ehRequest.requestDetailPage(
            galleryUrl: url.url,
            useCacheIfAvailable: false,
            cancelToken: cancel,
            parser: EHSpiderParser.detailPage2GalleryAndDetailAndApikey));
    return response.galleryDetails;
  }

  @override
  Future<ArchiveUpdateQuote?> quote(BatchUpdateSource source,
      GalleryDetail target, CancelToken cancel) async {
    if (source.kind == DownloadToolbarKind.gallery) {
      return null;
    }
    final archive = await _read(
        cancel,
        () => archiveQuoteService.official(target.archivePageUrl,
            cancelToken: cancel));
    final size = parseArchiveSizeBytes(
        source.original ? archive.originalSize : archive.resampleSize ?? '');
    if (size == null) {
      throw StateError('batchUpdateQuoteFailed');
    }
    if (source.parseSource == ArchiveParseSource.bot.code) {
      _botBalance ??= await _read(cancel, archiveQuoteService.botBalance);
      final cost = await _read(
          cancel,
          () => archiveQuoteService.botCost(
              target.galleryUrl.gid, target.galleryUrl.token));
      if (cost > _botBalance!) {
        throw StateError('batchUpdateInsufficientFunds');
      }
      return ArchiveUpdateQuote(
          sizeBytes: size,
          cost: '$cost GP',
          botGp: cost,
          botBalance: _botBalance);
    }
    final cost =
        source.original ? archive.originalCost : archive.resampleCost ?? '';
    if (!canAffordOfficialArchive(archive, source.original)) {
      throw StateError('batchUpdateInsufficientFunds');
    }
    if (!isKnownArchiveCost(cost)) {
      throw StateError('batchUpdateQuoteFailed');
    }
    return ArchiveUpdateQuote(sizeBytes: size, cost: cost);
  }

  @override
  Future<void> checkBudget(
      List<BatchUpdateItem> selected, CancelToken cancel) async {
    final botCost =
        selected.fold<int>(0, (sum, item) => sum + (item.quote?.botGp ?? 0));
    if (selected.any((item) => item.quote?.botGp != null)) {
      _botBalance = await _read(cancel, archiveQuoteService.botBalance);
      if (botCost > _botBalance!) {
        throw StateError('batchUpdateInsufficientFunds');
      }
    }
  }

  @override
  Future<void> waitForArchiveSlot(CancelToken cancel) =>
      _archiveSlot.wait(cancel);

  @override
  Future<UpdateSubmissionResult> submit(
      BatchUpdateItem item, CancelToken cancel) async {
    if (cancel.isCancelled || globallyPaused || !eligible(item.source)) {
      return const UpdateSubmissionResult(
          UpdateSubmissionStatus.failed, 'batchUpdateIneligible');
    }
    if (item.source.kind == DownloadToolbarKind.gallery) {
      final result = await galleryDownloadService.submitGalleryUpdate(
          galleryDownloadService.galleryDownloadInfos[item.source.gid]!,
          item.target!,
          shouldProceed: () => !cancel.isCancelled && !globallyPaused);
      if (result.status == UpdateSubmissionStatus.submitted) {
        item.registeredTargetInsertTime = galleryDownloadService
            .galleryDownloadInfos[item.target!.galleryUrl.gid]?.insertTime;
      }
      return result;
    }
    final quote = item.quote!;
    final result = await archiveDownloadService.registerArchiveUpdate(
        buildArchiveUpdateData(
            item.source, item.target!, quote, DateTime.now()),
        shouldProceed: () =>
            !cancel.isCancelled && !globallyPaused && eligible(item.source));
    if (result.status == UpdateSubmissionStatus.submitted &&
        quote.botGp != null) {
      _botBalance = (_botBalance ?? 0) - quote.botGp!;
    }
    if (result.status == UpdateSubmissionStatus.submitted) {
      item.registeredTargetInsertTime =
          _archive(item.target!.galleryUrl.gid)?.insertTime;
    }
    return result;
  }

  @override
  Future<void> runArchive(int gid) => _archiveSlot.run(() async {
        final cancelToken =
            archiveDownloadService.archiveDownloadInfos[gid]?.cancelToken;
        try {
          await archiveDownloadService.runRegisteredArchiveUpdate(gid);
        } catch (error, stack) {
          log.error('Batch archive pipeline stopped: $gid', error, stack);
          // A paused task replaces its cancel token. Do not let a stale failure
          // pause a new pipeline the user has explicitly resumed in the meantime.
          if (identical(
              archiveDownloadService.archiveDownloadInfos[gid]?.cancelToken,
              cancelToken)) {
            await archiveDownloadService.pauseDownloadArchive(gid);
          }
          rethrow;
        }
      });
}

final downloadBatchUpdateService = DownloadBatchUpdateService(
    DownloadBatchUpdateBackend(),
    backgroundProgress: batchUpdateBackgroundSnapshot,
    onNewerVersion: (older, newer) =>
        unawaited(downloadGalleryVersions.record([(older, newer)])));
