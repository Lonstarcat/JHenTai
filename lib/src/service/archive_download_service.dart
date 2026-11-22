import 'dart:async';
import '../model/download_batch_update.dart';
import '../utils/download_order_persistence_util.dart';
import 'dart:convert';
import 'dart:io';

import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:dio/dio.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:get/get_core/src/get_main.dart';
import 'package:get/get_instance/get_instance.dart';
import 'package:get/get_rx/get_rx.dart';
import 'package:get/get_state_manager/src/simple/get_controllers.dart';
import 'package:get/get_utils/get_utils.dart';
import 'package:intl/intl.dart';
import 'package:jhentai/src/database/dao/archive_group_dao.dart';
import 'package:jhentai/src/database/database.dart';
import 'package:jhentai/src/exception/eh_site_exception.dart';
import 'package:jhentai/src/extension/dio_exception_extension.dart';
import 'package:jhentai/src/model/archive_bot_response/archive_bot_response.dart';
import 'package:jhentai/src/model/archive_bot_response/archive_resolve_vo.dart';
import 'package:jhentai/src/model/archive_unlock_result.dart';
import 'package:jhentai/src/network/archive_bot_request.dart';
import 'package:jhentai/src/network/eh_request.dart';
import 'package:jhentai/src/service/path_service.dart';
import 'package:jhentai/src/service/super_resolution_service.dart';
import 'package:jhentai/src/setting/archive_bot_setting.dart';
import 'package:jhentai/src/setting/download_setting.dart';
import 'package:jhentai/src/setting/network_setting.dart';
import 'package:jhentai/src/utils/eh_spider_parser.dart';
import 'package:jhentai/src/utils/speed_computer.dart';
import 'package:path/path.dart';
import 'package:retry/retry.dart';

import '../consts/locale_consts.dart';
import '../database/dao/archive_dao.dart';
import '../exception/cancel_exception.dart';
import '../model/comic_info.dart';
import '../model/gallery_detail.dart';
import '../model/gallery_image.dart';
import '../pages/download/grid/mixin/grid_download_page_service_mixin.dart';
import '../utils/archive_util.dart';
import '../utils/archive_page_poller.dart';
import '../utils/file_util.dart';
import '../utils/snack_util.dart';
import 'archive_transfer.dart';
import 'gallery_download/download_path_resolver.dart';
import 'gallery_download/gallery_download_service.dart';
import 'jh_service.dart';
import 'log.dart';

ArchiveDownloadService archiveDownloadService = ArchiveDownloadService();

class ArchiveDownloadService extends GetxController
    with GridBasePageServiceMixin, JHLifeCircleBeanErrorCatch
    implements JHLifeCircleBean {
  ArchiveDownloadService(
      {this.archivePageRequester,
      this.archiveStatusWriter,
      this.archivePageErrorReporter,
      this.archivePagePoller = const ArchivePagePoller()});

  /// Small injectable boundaries keep real status transitions testable without
  /// touching account credentials, a user's database, or paid endpoints.
  @visibleForTesting
  final Future<ArchiveUnlockResult> Function(
      ArchiveDownloadedData, CancelToken)? archivePageRequester;
  @visibleForTesting
  final Future<void> Function(int)? archiveStatusWriter;
  @visibleForTesting
  final void Function(String)? archivePageErrorReporter;
  final ArchivePagePoller archivePagePoller;

  @visibleForTesting
  Future<void> resolveArchivePageForTesting(ArchiveDownloadedData archive) =>
      _resolveArchivePages(archive);

  Future<void> _resolveArchivePages(ArchiveDownloadedData archive) async {
    final info = archiveDownloadInfos[archive.gid];
    if (info == null) {
      return;
    }
    final token = info.cancelToken;
    await _unlock(archive);
    if (!identical(archiveDownloadInfos[archive.gid], info) ||
        !identical(info.cancelToken, token) ||
        token.isCancelled) {
      return;
    }
    await _getDownloadPageUrl(archive);
  }

  static const String archiveStatusId = 'archiveStatusId';
  static const String archiveSpeedComputerId = 'archiveSpeedComputerId';
  static const String activeDownloadTaskChangedId =
      'activeDownloadTaskChangedId';

  @override
  void update([List<Object>? ids, bool condition = true]) {
    super.update(ids, condition);
    if (condition &&
        ids != null &&
        ids.any((id) =>
            id == galleryCountChangedId ||
            id.toString().startsWith(archiveStatusId))) {
      super.update([activeDownloadTaskChangedId]);
    }
  }

  static const int _maxRetryTimes = 3;
  static const String metadataFileName = 'ametadata';
  static const int _maxIsolateCountsTotal = 10;

  final Completer<bool> _completer = Completer();

  Future<bool> get completed => _completer.future;

  List<String> allGroups = [];
  List<ArchiveDownloadedData> archives = <ArchiveDownloadedData>[];
  Map<int, ArchiveDownloadInfo> archiveDownloadInfos = {};

  List<ArchiveDownloadedData> archivesWithGroup(String group) => archives
      .where((g) => archiveDownloadInfos[g.gid]!.group == group)
      .toList();

  late Worker isolateCountListener;
  late Worker proxyConfigListener;
  late Worker timeoutListener;

  @override
  List<JHLifeCircleBean> get initDependencies =>
      super.initDependencies..addAll([downloadSetting, networkSetting]);

  @override
  Future<void> doInitBean() async {
    Get.put(this, permanent: true);

    await _instantiateFromDB();

    log.debug('Archive download tasks count: ${archives.length}');

    for (ArchiveDownloadedData archive in archives) {
      if (archive.archiveStatusCode >= ArchiveStatus.unlocking.code &&
          archive.archiveStatusCode <= ArchiveStatus.unpacking.code) {
        downloadArchive(archive, resume: true);
      }
    }

    _completer.complete(true);

    isolateCountListener = ever(downloadSetting.archiveDownloadIsolateCount,
        (_) => _onIsolateCountChange());
    proxyConfigListener = everAll([
      networkSetting.proxyAddress,
      networkSetting.proxyUsername,
      networkSetting.proxyPassword
    ], (_) => _onProxyConfigChange());
    timeoutListener = everAll(
        [networkSetting.connectTimeout, networkSetting.receiveTimeout],
        (_) => _onTimeoutChange());

    if (downloadSetting.restoreTasksAutomatically.isTrue) {
      await restoreTasks();
    }
  }

  @override
  Future<void> doAfterBeanReady() async {}

  @override
  void onClose() {
    _batchServiceClosing = true;
    for (final info in archiveDownloadInfos.values) {
      info.cancelToken.cancel();
      unawaited(info.downloadTask?.pause());
      info.speedComputer.dispose();
    }
    super.dispose();

    isolateCountListener.dispose();
    proxyConfigListener.dispose();
    timeoutListener.dispose();
  }

  bool containArchive(int gid) {
    return archiveDownloadInfos.containsKey(gid);
  }

  final Set<int> _batchRegisteringGids = {};
  final Set<int> _batchBoundedGids = {};
  bool _batchServiceClosing = false;

  @visibleForTesting
  bool isBatchUpdateManaged(int gid) => _batchBoundedGids.contains(gid);

  /// Registration only: no unlock/resolve (which may charge money). The batch
  /// manager starts the pipeline only after explicit quote confirmation.
  Future<UpdateSubmissionResult> registerArchiveUpdate(
      ArchiveDownloadedData archive,
      {required bool Function() shouldProceed}) async {
    if (containArchive(archive.gid) ||
        !_batchRegisteringGids.add(archive.gid)) {
      return const UpdateSubmissionResult(
          UpdateSubmissionStatus.alreadyPresent);
    }
    try {
      if (!shouldProceed()) {
        return const UpdateSubmissionResult(
            UpdateSubmissionStatus.failed, 'batchUpdateCancelled');
      }
      await _ensureDownloadDirExists();
      if (!shouldProceed()) {
        return const UpdateSubmissionResult(
            UpdateSubmissionStatus.failed, 'batchUpdateCancelled');
      }
      if (containArchive(archive.gid)) {
        return const UpdateSubmissionResult(
            UpdateSubmissionStatus.alreadyPresent);
      }
      final initialized = await _initArchiveInfo(archive);
      if (initialized == null || !containArchive(archive.gid)) {
        return const UpdateSubmissionResult(
            UpdateSubmissionStatus.failed, 'batchUpdateRegistrationFailed');
      }
      _generateComicInfoInDisk(initialized);
      if (!shouldProceed()) {
        await pauseDownloadArchive(initialized.gid);
      }
      return const UpdateSubmissionResult(UpdateSubmissionStatus.submitted);
    } catch (error, stack) {
      log.error('Register archive update failed: ${archive.gid}', error, stack);
      return const UpdateSubmissionResult(
          UpdateSubmissionStatus.failed, 'batchUpdateRegistrationFailed');
    } finally {
      _batchRegisteringGids.remove(archive.gid);
    }
  }

  Future<void> runRegisteredArchiveUpdate(int gid) async {
    final archive = archives.firstWhereOrNull((item) => item.gid == gid);
    final info = archiveDownloadInfos[gid];
    if (archive == null ||
        info == null ||
        info.archiveStatus != ArchiveStatus.unlocking) {
      throw StateError('batchUpdateArchiveStopped');
    }
    _batchBoundedGids.add(gid);
    final ownedToken = info.cancelToken;
    try {
      await downloadArchive(archive, resume: true);
      // The first pipeline may return at waitingIsolate. Own the logical task
      // including scheduler wakeups, not just that first Future.
      while (!_batchServiceClosing) {
        final current = archiveDownloadInfos[gid];
        if (current?.archiveStatus == ArchiveStatus.completed) {
          return;
        }
        if (current == null ||
            current.archiveStatus.code <= ArchiveStatus.paused.code ||
            !identical(current.cancelToken, ownedToken)) {
          throw StateError('batchUpdateArchiveStopped');
        }
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      throw StateError('batchUpdateArchiveStopped');
    } finally {
      _batchBoundedGids.remove(gid);
    }
  }

  Future<void> downloadArchive(ArchiveDownloadedData archive,
      {bool resume = false, bool reParse = false}) async {
    await _ensureDownloadDirExists();

    if (!resume) {
      if (archiveDownloadInfos.containsKey(archive.gid) ||
          !_batchRegisteringGids.add(archive.gid)) {
        return;
      }
      final registeringGid = archive.gid;
      try {
        ArchiveDownloadedData? archiveWithSanitizedTitle =
            await _initArchiveInfo(archive);
        if (archiveWithSanitizedTitle == null) {
          return;
        }
        archive = archiveWithSanitizedTitle;

        _generateComicInfoInDisk(archive);
      } finally {
        _batchRegisteringGids.remove(registeringGid);
      }
    }

    log.info(
        'Begin to handle archive: ${archive.title}, original: ${archive.isOriginal}, parseSource: ${archive.parseSource}');

    /// step 1: request to unlock archive: if we have unlocked before or unlock has completed,
    /// we can get [downloadPageUrl] immediately, otherwise we must wait for a second
    final info = archiveDownloadInfos[archive.gid]!;
    final ownedToken = info.cancelToken;
    bool ownsTask() =>
        !_batchServiceClosing &&
        identical(archiveDownloadInfos[archive.gid], info) &&
        identical(info.cancelToken, ownedToken) &&
        !ownedToken.isCancelled;
    await _resolveArchivePages(archive);
    if (!ownsTask()) {
      return;
    }

    /// step 3: parse download url
    await _getDownloadUrl(archive, reParse: reParse);
    if (!ownsTask()) {
      return;
    }

    /// step 4: do download
    await _transferArchive(archive);
    if (!ownsTask()) {
      return;
    }

    /// step 5: unpacking files
    await _unpackingArchive(archive);
  }

  final Set<int> _deletionLocks = {};

  bool isDeletionBusy(int gid) => _deletionLocks.contains(gid);

  Future<void> deleteArchive(int gid, {int? keepGid}) async {
    if (isDeletionBusy(gid) || (keepGid != null && isDeletionBusy(keepGid))) {
      return;
    }
    ArchiveDownloadedData? archive =
        archives.firstWhereOrNull((archive) => archive.gid == gid);
    if (archive != null) {
      final protected = {gid, if (keepGid != null) keepGid};
      _deletionLocks.addAll(protected);
      try {
        log.info(
            'Delete archive: ${archive.title}, original: ${archive.isOriginal}');
        await pauseDownloadArchive(gid);
        await superResolutionService.deleteSuperResolve(
            gid, SuperResolutionType.archive);
        await _deleteArchiveInfoInDatabase(gid);
        await _deleteArchiveInDisk(archive);
        await _deleteArchiveInMemory(gid);
        update(['$archiveStatusId::${archive.gid}']);
      } finally {
        _deletionLocks.removeAll(protected);
      }
    }
  }

  Future<void> pauseAllDownloadArchive() async {
    await Future.wait(
        archives.map((a) => a.gid).map(pauseDownloadArchive).toList());
  }

  Future<void> pauseDownloadArchive(int gid,
      {bool needReUnlock = false}) async {
    ArchiveDownloadedData? archive =
        archives.firstWhereOrNull((archive) => archive.gid == gid);
    if (archive != null) {
      ArchiveDownloadInfo archiveDownloadInfo = archiveDownloadInfos[gid]!;
      if (archiveDownloadInfo.archiveStatus.code <= ArchiveStatus.paused.code ||
          archiveDownloadInfo.archiveStatus.code >=
              ArchiveStatus.downloaded.code) {
        return;
      }

      log.info(
          'Pause archive: ${archive.title}, original: ${archive.isOriginal}');

      archiveDownloadInfo.cancelToken.cancel();
      archiveDownloadInfo.cancelToken = CancelToken();
      await archiveDownloadInfo.downloadTask?.pause();
      archiveDownloadInfo.speedComputer.pause();

      await _updateArchiveStatus(gid,
          needReUnlock ? ArchiveStatus.needReUnlock : ArchiveStatus.paused);

      _tryWakeWaitingTasks();
    }
  }

  Future<void> resumeAllDownloadArchive() async {
    await Future.wait(
        archives.map((a) => a.gid).map(resumeDownloadArchive).toList());
  }

  Future<void> resumeDownloadArchive(int gid) => _resumeDownloadArchive(gid);

  Future<void> _resumeDownloadArchive(int gid, {bool restartFromZero = false}) async {
    ArchiveDownloadedData? archive =
        archives.firstWhereOrNull((archive) => archive.gid == gid);
    if (archive != null) {
      ArchiveDownloadInfo archiveDownloadInfo =
          archiveDownloadInfos[archive.gid]!;
      if (archiveDownloadInfo.archiveStatus != ArchiveStatus.paused) {
        return;
      }
      archiveDownloadInfo.restartTransfer = restartFromZero;

      log.info(
          'Resume archive: ${archive.title}, original: ${archive.isOriginal}');

      await _updateArchiveStatus(gid, ArchiveStatus.unlocking);

      downloadArchive(archive, resume: true);
    }
  }

  /// cancel archive to deal with 410
  Future<void> cancelArchive(int gid) async {
    ArchiveDownloadedData? archive =
        archives.firstWhereOrNull((a) => a.gid == gid);
    if (archive != null) {
      ArchiveDownloadInfo archiveDownloadInfo =
          archiveDownloadInfos[archive.gid]!;
      if (archiveDownloadInfo.archiveStatus.code >=
          ArchiveStatus.downloaded.code) {
        return;
      }

      log.download(
          'Cancel archive: ${archive.title}, original: ${archive.isOriginal}');

      archiveDownloadInfo.archiveStatus = ArchiveStatus.unlocking;
      archiveDownloadInfo.downloadPageUrl = null;
      archiveDownloadInfo.downloadUrl = null;
      final previousTask = archiveDownloadInfo.downloadTask;
      archiveDownloadInfo.downloadTask = null;
      archiveDownloadInfo.cancelToken.cancel();
      archiveDownloadInfo.cancelToken = CancelToken();
      await previousTask?.pause();

      await _updateArchiveInDatabase(archive.gid);
      update(['$archiveStatusId::${archive.gid}']);

      /// skip when use bot
      if (archiveDownloadInfo.parseSource == ArchiveParseSource.official.code) {
        try {
          await retry(
            () => ehRequest.requestCancelArchive(
              url: archive.archivePageUrl.replaceFirst('--', '-'),
              cancelToken: archiveDownloadInfo.cancelToken,
            ),
            retryIf: (e) =>
                e is DioException && e.type != DioExceptionType.cancel,
            onRetry: (e) => log.download(
                'Cancel archive: ${archive.title} failed, retry. Reason: ${(e as DioException).message}'),
            maxAttempts: _maxRetryTimes,
          );
        } on DioException catch (e) {
          if (e.type == DioExceptionType.cancel) {
            return;
          }

          log.download('Cancel archive error, reason: ${e.toString()}');
          return pauseDownloadArchive(archive.gid);
        }
      }
    }
  }

  Future<bool> updateArchiveGroup(int gid, String group) async {
    ArchiveDownloadInfo? archiveDownloadInfo = archiveDownloadInfos[gid];
    if (archiveDownloadInfo == null) {
      return false;
    }

    archiveDownloadInfo.group = group;

    if (!allGroups.contains(group)) {
      if (!await _addGroup(group)) {
        return false;
      }
    }

    _sortArchives();

    bool success = await _updateArchiveInDatabase(gid);
    if (!success) {
      return false;
    }

    _updateArchiveInfoInDisk(gid);

    return true;
  }

  Future<void> renameGroup(String oldGroup, String newGroup) async {
    List<ArchiveDownloadedData> archiveDownloadedDatas = archives
        .where((a) => archiveDownloadInfos[a.gid]!.group == oldGroup)
        .toList();

    await appDb.transaction(() async {
      if (!allGroups.contains(newGroup)) {
        int index = allGroups.indexOf(oldGroup);
        allGroups[index] = newGroup;
        await ArchiveGroupDao.insertArchiveGroup(
            ArchiveGroupData(groupName: newGroup, sortOrder: index));
      }

      for (ArchiveDownloadedData a in archiveDownloadedDatas) {
        archiveDownloadInfos[a.gid]!.group = newGroup;
        await _updateArchiveInDatabase(a.gid);
      }

      await deleteGroup(oldGroup);
    });

    for (ArchiveDownloadedData a in archiveDownloadedDatas) {
      await _updateArchiveInfoInDisk(a.gid);
    }

    _sortArchives();
  }

  Future<bool> deleteGroup(String group) async {
    allGroups.remove(group);

    try {
      return (await ArchiveGroupDao.deleteArchiveGroup(group) > 0);
    } on SqliteException catch (e) {
      log.info(e);
      return false;
    }
  }

  Future<void> updateGroupOrder(int beforeIndex, int afterIndex) async {
    if (afterIndex == allGroups.length - 1) {
      allGroups.add(allGroups.removeAt(beforeIndex));
    } else {
      allGroups.insert(afterIndex, allGroups.removeAt(beforeIndex));
    }

    log.info('Update group order: $allGroups');

    await appDb.transaction(() async {
      for (int i = 0; i < allGroups.length; i++) {
        await ArchiveGroupDao.updateArchiveGroupOrder(allGroups[i], i);
      }
    });
  }

  Future<void> changeParseSource(
      int gid, ArchiveParseSource parseSource) async {
    log.info('Update parse source: $gid $parseSource');

    ArchiveDownloadInfo? archiveDownloadInfo = archiveDownloadInfos[gid];
    if (archiveDownloadInfo == null) {
      return;
    }

    if (archiveDownloadInfo.archiveStatus.code >=
        ArchiveStatus.downloaded.code) {
      return;
    }

    archiveDownloadInfo.downloadUrl = null;
    archiveDownloadInfo.parseSource = parseSource.code;

    await _updateArchiveInDatabase(gid);

    update(['$archiveStatusId::$gid']);
  }

  Future<void> batchUpdateArchiveInDatabase(
      List<ArchiveDownloadedData> archives) async {
    await appDb.transaction(() async {
      for (ArchiveDownloadedData archive in archives) {
        await _updateArchiveInDatabase(archive.gid);
      }
    });

    _sortArchives();

    for (ArchiveDownloadedData archive in archives) {
      await _updateArchiveInfoInDisk(archive.gid);
    }
  }

  final DownloadOrderWriter _orderWriter = DownloadOrderWriter();

  /// Order-only updates cannot overwrite a concurrent download status/group.
  Future<void> updateArchiveOrder(Map<int, int> values) =>
      _orderWriter.save(values, (orders) async {
        await appDb.transaction(() async {
          for (final entry in orders.entries) {
            if (!archiveDownloadInfos.containsKey(entry.key)) {
              continue;
            }
            await ArchiveDao.updateArchive(ArchiveDownloadedCompanion(
                gid: Value(entry.key), sortOrder: Value(entry.value)));
          }
        });
        _sortArchives();
        for (final gid in orders.keys) {
          if (archiveDownloadInfos.containsKey(gid)) {
            await _updateArchiveInfoInDisk(gid);
          }
        }
      });

  /// Use meta in each archive folder to restore download tasks, then sync to database.
  /// this is used after re-install app, or share download folder to another user.
  Future<int> restoreTasks() async {
    await completed;

    Directory downloadDir = Directory(downloadSetting.downloadPath.value);
    if (!await downloadDir.exists()) {
      return 0;
    }

    int restoredCount = 0;
    await for (FileSystemEntity galleryDir in downloadDir.list()) {
      File metadataFile = File(join(galleryDir.path, metadataFileName));

      /// metadata file does not exist
      if (!await metadataFile.exists()) {
        continue;
      }

      Map metadata = jsonDecode(metadataFile.readAsStringSync());

      /// compatible with new field
      metadata.putIfAbsent('sortOrder', () => 0);
      metadata.putIfAbsent(
          'archiveStatusCode', () => ArchiveStatus.completed.code);
      if (metadata['groupName'] == null) {
        metadata['groupName'] = 'default'.tr;
      }
      if (metadata['tags'] == null) {
        metadata['tags'] = '';
      }
      if (metadata['tagRefreshTime'] == null) {
        metadata['tagRefreshTime'] = DateTime.now().toString();
      }
      if (metadata['parseSource'] == null) {
        metadata['parseSource'] = ArchiveParseSource.official.code;
      }

      ArchiveDownloadedData archive =
          ArchiveDownloadedData.fromJson(metadata as Map<String, dynamic>);

      archive =
          archive.copyWith(archiveStatusCode: ArchiveStatus.completed.code);

      /// The scanned unpacking directory is where the unpacked image bytes
      /// actually live. Metadata written before sanitizedTitle has no such field,
      /// and restoring one of those files with the newer byte-based rule (issue
      /// #823) can store a title that points at a directory which never existed.
      /// Reconcile the title to the real on-disk directory in both cases.
      final String restoredSanitizedTitle =
          DownloadPathResolver.resolveArchiveSanitizedTitleForRestore(
        gid: archive.gid,
        rawTitle: archive.title,
        persistedSanitizedTitle: archive.sanitizedTitle,
        archiveDirectoryPath: galleryDir.path,
      );

      final ArchiveDownloadInfo? existingInfo =
          archiveDownloadInfos[archive.gid];
      if (existingInfo != null) {
        /// A stale record restored once under the bug keeps a sanitizedTitle that
        /// points at a missing directory. If the scanned metadata now resolves to
        /// a real unpacking directory, patch that record in place instead of
        /// skipping it. Archive images are never persisted — readers list the
        /// unpacking directory live — so only the stored title must change and no
        /// disk data is ever touched.
        if (!_shouldRepairRestoredArchivePath(
            existingInfo, archive, restoredSanitizedTitle)) {
          continue;
        }

        log.info('Repair stale restored archive path, gid: ${archive.gid}');

        await _repairRestoredArchiveInfo(archive.gid, restoredSanitizedTitle);
        restoredCount++;
        continue;
      }

      archive = archive.copyWith(sanitizedTitle: Value(restoredSanitizedTitle));

      if (!await _saveArchiveAndGroupInDatabase(archive)) {
        log.error('Restore archive failed: $archive');
        await deleteArchive(archive.gid);
        continue;
      }

      _initArchiveInMemory(archive, sort: false);

      /// Persist the corrected snapshot back to the real unpacking directory's
      /// metadata file so future installs / transfers no longer need to re-apply
      /// the legacy naming compatibility. A metadata write failure is logged and
      /// does not roll back the successful restore.
      try {
        await _saveArchiveInfoInDisk(archive);
      } catch (e, st) {
        log.error('Save restored archive metadata failed, gid: ${archive.gid}',
            e, st);
      }

      restoredCount++;
    }

    if (restoredCount > 0) {
      _sortArchives();
    }

    return restoredCount;
  }

  /// Return true only for the stale-path shape created by the old restore bug:
  /// an already-completed record points at an unpacking directory that holds no
  /// image bytes, while the metadata being scanned resolves to an existing
  /// directory that does contain at least one image file.
  bool _shouldRepairRestoredArchivePath(
    ArchiveDownloadInfo existingInfo,
    ArchiveDownloadedData restoredArchive,
    String restoredSanitizedTitle,
  ) {
    if (existingInfo.archiveStatus != ArchiveStatus.completed) {
      return false;
    }

    final ArchiveDownloadedData? existingData =
        archives.firstWhereOrNull((a) => a.gid == restoredArchive.gid);
    if (existingData == null) {
      return false;
    }

    final String existingPath =
        normalize(computeArchiveUnpackingPath(existingData));
    final String restoredPath = normalize(computeArchiveUnpackingPath(
        restoredArchive.copyWith(
            sanitizedTitle: Value(restoredSanitizedTitle))));

    if (existingPath == restoredPath ||
        !_unpackingDirectoryHasImage(restoredPath)) {
      return false;
    }

    /// A previous bad restore can later materialize the wrong directory just by
    /// writing metadata. Existing image bytes therefore take precedence when
    /// they are actually readable; only an existing directory without any image
    /// inside is treated as stale.
    return !_unpackingDirectoryHasImage(existingPath);
  }

  bool _unpackingDirectoryHasImage(String directoryPath) {
    final Directory directory = Directory(directoryPath);
    if (!directory.existsSync()) {
      return false;
    }
    return directory
        .listSync()
        .whereType<File>()
        .any((file) => FileUtil.isImageExtension(file.path));
  }

  /// Patch a stale archive's stored title in database, memory and its metadata
  /// file, keeping the existing record's own data intact (group, sort order,
  /// tags, ...). Only the title changes and no unpacked image bytes on disk are
  /// ever deleted.
  Future<void> _repairRestoredArchiveInfo(
      int gid, String restoredSanitizedTitle) async {
    final ArchiveDownloadedData? existingData =
        archives.firstWhereOrNull((a) => a.gid == gid);
    if (existingData == null) {
      return;
    }

    final ArchiveDownloadedData repaired =
        existingData.copyWith(sanitizedTitle: Value(restoredSanitizedTitle));
    final int index = archives.indexWhere((a) => a.gid == gid);
    if (index >= 0) {
      archives[index] = repaired;
    }

    await ArchiveDao.updateArchive(
      ArchiveDownloadedCompanion(
        gid: Value(gid),
        sanitizedTitle: Value(restoredSanitizedTitle),
      ),
    );

    try {
      await _saveArchiveInfoInDisk(repaired);
    } catch (e, st) {
      log.error('Save repaired archive metadata failed, gid: $gid', e, st);
    }
  }

  Future<List<GalleryImage>> getUnpackedImages(int gid,
      {bool computeHash = false}) async {
    ArchiveDownloadedData archive = archives.firstWhere((a) => a.gid == gid);
    Directory directory = Directory(computeArchiveUnpackingPath(archive));

    return directory.list().toList().then((files) {
      List<File> imageFiles = files
          .whereType<File>()
          .where((file) => FileUtil.isImageExtension(file.path))
          .toList();
      imageFiles.sort(FileUtil.naturalCompareFile);
      return imageFiles;
    }).then((imageFiles) {
      return imageFiles
          .map(
            (file) => GalleryImage(
              url: '',
              path: relative(file.path, from: pathService.getVisibleDir().path),
              downloadStatus: DownloadStatus.downloaded,
            ),
          )
          .toList();
    }).then((images) {
      if (!computeHash) {
        return images;
      }

      List<Future> futures = [];
      for (GalleryImage image in images) {
        futures.add(FileUtil.computeSha1Hash(
                File(join(pathService.getVisibleDir().path, image.path)))
            .then((value) => image.imageHash = value));
      }
      return Future.wait(futures).then((_) => images);
    });
  }

  Future<void> _generateComicInfoInDisk(ArchiveDownloadedData archive) async {
    GalleryDetail galleryDetail;
    try {
      ({GalleryDetail galleryDetails, String apikey}) detailPageInfo =
          await retry(
        () => ehRequest.requestDetailPage(
            galleryUrl: archive.galleryUrl,
            parser: EHSpiderParser.detailPage2GalleryAndDetailAndApikey),
        retryIf: (e) => e is DioException,
        maxAttempts: _maxRetryTimes,
      );
      galleryDetail = detailPageInfo.galleryDetails;
    } catch (e) {
      log.error('Get gallery detail failed, gallery: ${archive.gid}', e);
      return;
    }

    if (!archiveDownloadInfos.containsKey(archive.gid)) {
      return;
    }

    EHGalleryComicInfo galleryComicInfo = EHGalleryComicInfo(
      rawTitle: galleryDetail.rawTitle,
      japaneseTitle: galleryDetail.japaneseTitle,
      category: galleryDetail.category,
      pageCount: galleryDetail.pageCount,
      galleryUrl: galleryDetail.galleryUrl.url,
      uploader: galleryDetail.uploader,
      publishTime: galleryDetail.publishTime,
      languageAbbreviation: LocaleConsts
          .language2Abbreviation[galleryDetail.language]
          ?.toLowerCase(),
      tagDatas: galleryDetail.tags.values.flattened
          .map((galleryTag) => galleryTag.tagData)
          .toList(),
      rating: galleryDetail.realRating,
    );

    try {
      File file =
          File(join(computeArchiveUnpackingPath(archive), 'ComicInfo.xml'));
      if (!await file.exists()) {
        await file.create(recursive: true);
      }
      await file.writeAsString(
          galleryComicInfo.toXmlDocument().toXmlString(pretty: true));
    } catch (e) {
      log.error('Write comic info failed, gallery: ${archive.gid}', e);
    }
  }

  static const int _maxFileNameBytes = 200;

  /// Compute the sanitized title for the first time. Strips illegal file-name
  /// characters then truncates to fit within [_maxFileNameBytes] bytes minus
  /// [reservedBytes] (the byte length of the surrounding prefix / suffix).
  String _computeSanitizedArchiveTitle(String rawTitle, int reservedBytes) {
    String title = rawTitle.replaceAll(RegExp(r'[/|?,:*"<>\\.]'), ' ').trim();
    return FileUtil.truncateTitleToBytes(
        title, _maxFileNameBytes - reservedBytes);
  }

  String computePackingFileDownloadPath(ArchiveDownloadedData archive) {
    /// File name format: 'ArchiveV2 - {gid} - {title}.zip'
    return join(downloadSetting.downloadPath.value,
        'ArchiveV2 - ${archive.gid} - ${archive.sanitizedTitle}.zip');
  }

  String computeArchiveUnpackingPath(ArchiveDownloadedData archive) {
    /// Directory name format: 'Archive - {gid} - {title}'
    return join(downloadSetting.downloadPath.value,
        'Archive - ${archive.gid} - ${archive.sanitizedTitle}');
  }

  void _sortArchives() {
    archives.sort((a, b) {
      ArchiveDownloadInfo aInfo = archiveDownloadInfos[a.gid]!;
      ArchiveDownloadInfo bInfo = archiveDownloadInfos[b.gid]!;

      if (!(aInfo.group == 'default'.tr && bInfo.group == 'default'.tr)) {
        if (aInfo.group == 'default'.tr) {
          return 1;
        }
        if (bInfo.group == 'default'.tr) {
          return -1;
        }
      }

      int gResult = aInfo.group.compareTo(bInfo.group);
      if (gResult != 0) {
        return gResult;
      }

      int aOrder = aInfo.sortOrder;
      int bOrder = bInfo.sortOrder;
      if (aOrder - bOrder != 0) {
        return aOrder - bOrder;
      }

      DateTime aTime = DateFormat('yyyy-MM-dd HH:mm:ss').parse(a.insertTime);
      DateTime bTime = DateFormat('yyyy-MM-dd HH:mm:ss').parse(b.insertTime);

      return bTime.difference(aTime).inMilliseconds;
    });
  }

  ArchiveTransfer _generateDownloadTask(
      String url, ArchiveDownloadedData archive) {
    final info = archiveDownloadInfos[archive.gid]!;
    return ArchiveTransfer(
      url: url,
      savePath: computePackingFileDownloadPath(archive),
      checkpointScope: '${archive.gid}:${archive.isOriginal}:${info.parseSource}',
      isolateCount:
          downloadSetting.archiveDownloadIsolateCount.value.clamp(1, 10),
      proxyConfig: ehRequest.currentProxyConfig(),
      connectionTimeout:
          Duration(milliseconds: networkSetting.connectTimeout.value),
      receiveTimeout:
          Duration(milliseconds: networkSetting.receiveTimeout.value),
      onDiagnostic: (event) {
        final validator = switch (event.dateValidator) {
          true => 'last-modified',
          false => 'etag',
          null => 'none',
        };
        log.download(
            'Archive transfer: ${event.decision.name}, HTTP ${event.status}, validator=$validator, '
            'restoredBytes=${event.restoredBytes}, firstRangeStart=${event.firstRangeStart ?? '-'}, streams=${event.streams}');
      },
      onProgress: (current, total) {
        if (current < info.speedComputer.downloadedBytes) {
          info.speedComputer.resetDownloadedBytes(current);
        }
        info.speedComputer.downloadedBytes = current;
        info.size = total;
      },
    );
  }

  Future<void> _tryWakeWaitingTasks() async {
    int currentActiveIsolateCount = archiveDownloadInfos.values
        .where((a) => a.archiveStatus == ArchiveStatus.downloading)
        .fold(
            0,
            (previousValue, a) =>
                previousValue + (a.downloadTask?.activeIsolateCount ?? 0));
    if (currentActiveIsolateCount >= _maxIsolateCountsTotal) {
      return;
    }

    List<int> gids = archiveDownloadInfos.entries
        .where((e) => e.value.archiveStatus == ArchiveStatus.waitingIsolate)
        .map((e) => e.key)
        .toList();
    List<ArchiveDownloadedData> waitingArchives =
        archives.where((a) => gids.contains(a.gid)).toList();
    waitingArchives.sort((a, b) => a.insertTime.compareTo(b.insertTime));

    for (ArchiveDownloadedData a in waitingArchives) {
      ArchiveDownloadInfo archiveDownloadInfo = archiveDownloadInfos[a.gid]!;
      if (currentActiveIsolateCount +
              archiveDownloadInfo.downloadTask!.isolateCount <=
          _maxIsolateCountsTotal) {
        log.download('Archive ${a.title} gain isolates.');
        await _updateArchiveStatus(a.gid, ArchiveStatus.downloading);
        if (_batchBoundedGids.contains(a.gid)) {
          final ownedToken = archiveDownloadInfo.cancelToken;
          unawaited(downloadArchive(a, resume: true).then<void>((_) {},
              onError: (Object error, StackTrace stack) async {
            log.error(
                'Batch archive wake pipeline failed: ${a.gid}', error, stack);
            final current = archiveDownloadInfos[a.gid];
            if (current != null &&
                identical(current.cancelToken, ownedToken) &&
                current.archiveStatus != ArchiveStatus.completed) {
              await pauseDownloadArchive(a.gid);
              if (current.archiveStatus.code >= ArchiveStatus.downloaded.code &&
                  current.archiveStatus != ArchiveStatus.completed) {
                await _updateArchiveStatus(a.gid, ArchiveStatus.paused);
              }
            }
          }));
        } else {
          downloadArchive(a, resume: true);
        }
        return;
      }
    }
  }

  void _onIsolateCountChange() {
    for (ArchiveDownloadInfo archiveDownloadInfo
        in archiveDownloadInfos.values) {
      if (archiveDownloadInfo.archiveStatus.code <=
              ArchiveStatus.unpacking.code &&
          archiveDownloadInfo.downloadTask != null) {
        archiveDownloadInfo.downloadTask!.isolateCount =
            downloadSetting.archiveDownloadIsolateCount.value.clamp(1, 10);
      }
    }
  }

  void _onProxyConfigChange() {
    for (ArchiveDownloadInfo archiveDownloadInfo
        in archiveDownloadInfos.values) {
      if (archiveDownloadInfo.archiveStatus.code <=
              ArchiveStatus.downloading.code &&
          archiveDownloadInfo.downloadTask != null) {
        archiveDownloadInfo.downloadTask!.proxyConfig =
            ehRequest.currentProxyConfig();
      }
    }
  }

  void _onTimeoutChange() {
    for (ArchiveDownloadInfo archiveDownloadInfo
        in archiveDownloadInfos.values) {
      if (archiveDownloadInfo.archiveStatus.code <=
              ArchiveStatus.unpacking.code &&
          archiveDownloadInfo.downloadTask != null) {
        archiveDownloadInfo.downloadTask!.connectionTimeout =
            Duration(milliseconds: networkSetting.connectTimeout.value);
        archiveDownloadInfo.downloadTask!.receiveTimeout =
            Duration(milliseconds: networkSetting.receiveTimeout.value);
      }
    }
  }

  bool _isTaskInStatus(int gid, List<ArchiveStatus> statuses) {
    return archiveDownloadInfos.containsKey(gid) &&
        statuses.contains(archiveDownloadInfos[gid]!.archiveStatus);
  }

  Future<void> _updateArchiveStatus(int gid, ArchiveStatus archiveStatus,
      {ArchiveDownloadInfo? expectedInfo, CancelToken? expectedToken}) async {
    final archiveDownloadInfo = archiveDownloadInfos[gid];
    bool current() =>
        archiveDownloadInfo != null &&
        identical(archiveDownloadInfos[gid], archiveDownloadInfo) &&
        (expectedInfo == null ||
            identical(archiveDownloadInfo, expectedInfo)) &&
        (expectedToken == null ||
            (!expectedToken.isCancelled &&
                identical(archiveDownloadInfo.cancelToken, expectedToken)));
    if (!current() || archiveDownloadInfo == null) {
      return;
    }

    if (archiveDownloadInfo.archiveStatus != archiveStatus) {
      archiveDownloadInfo.archiveStatus = archiveStatus;
      if (archiveStatusWriter != null) {
        await archiveStatusWriter!(gid);
      } else {
        await _updateArchiveInDatabase(gid);
      }
      if (current()) {
        update(['$archiveStatusId::$gid']);
      }
    }
  }

  // TASKS

  bool _ownsArchivePage(ArchiveDownloadedData archive, ArchiveDownloadInfo info,
      CancelToken token, List<ArchiveStatus> statuses) {
    return !_batchServiceClosing &&
        !token.isCancelled &&
        identical(archiveDownloadInfos[archive.gid], info) &&
        identical(info.cancelToken, token) &&
        statuses.contains(info.archiveStatus);
  }

  Future<ArchiveUnlockResult> _requestArchivePage(
      ArchiveDownloadedData archive, CancelToken token) {
    if (archivePageRequester != null) {
      return archivePageRequester!(archive, token);
    }
    return ehRequest.requestUnlockArchive(
      url: archive.archivePageUrl.replaceFirst('--', '-'),
      isOriginal: archive.isOriginal,
      cancelToken: token,
      parser: EHSpiderParser.unlockArchivePage2DownloadArchivePageUrl,
    );
  }

  Future<void> _resolveArchivePage(ArchiveDownloadedData archive,
      {required bool resolveDownloadPage}) async {
    final info = archiveDownloadInfos[archive.gid];
    if (info == null) {
      return;
    }
    final token = info.cancelToken;
    final statuses = resolveDownloadPage
        ? [ArchiveStatus.unlocked, ArchiveStatus.parsingDownloadPageUrl]
        : [ArchiveStatus.unlocking];
    bool owned() => _ownsArchivePage(archive, info, token, statuses);
    if (!owned()) {
      return;
    }
    final next = resolveDownloadPage
        ? ArchiveStatus.parsedDownloadPageUrl
        : ArchiveStatus.unlocked;
    if (info.downloadPageUrl != null ||
        info.parseSource == ArchiveParseSource.bot.code) {
      await _updateArchiveStatus(archive.gid, next,
          expectedInfo: info, expectedToken: token);
      return;
    }
    if (resolveDownloadPage) {
      await _updateArchiveStatus(
          archive.gid, ArchiveStatus.parsingDownloadPageUrl,
          expectedInfo: info, expectedToken: token);
    }
    if (!owned()) {
      return;
    }
    try {
      // Both phases use the upstream unlock POST, including its form fields.
      // Preparation checks can resubmit that form; they are not read-only GETs.
      // Keep the bounded wait/cancellation guards without changing the request.
      final result = resolveDownloadPage
          ? await archivePagePoller.run(
              query: () => _requestArchivePage(archive, token),
              cancelToken: token,
              isCurrent: owned,
            )
          : await _requestArchivePage(archive, token);
      if (!owned()) {
        return;
      }
      if (result.state == ArchiveUnlockState.error) {
        await _archivePageFailed(archive.gid, result.msg);
        return;
      }
      if (result.url != null) {
        final uri = Uri.parse(archive.archivePageUrl.replaceFirst('--', '-'))
            .resolve(result.url!);
        // Use platform TLS validation and never send cookies over an HTTP URL.
        if (uri.scheme != 'https' ||
            uri.host.isEmpty ||
            uri.userInfo.isNotEmpty) {
          await _archivePageFailed(
              archive.gid, 'archiveUnlockUnexpectedPage'.tr);
          return;
        }
        info.downloadPageUrl = uri.toString();
      }
      await _updateArchiveStatus(archive.gid, next,
          expectedInfo: info, expectedToken: token);
    } on CancelException {
      return;
    } on EHSiteException catch (error) {
      if (!owned()) {
        return;
      }
      await _archivePageFailed(archive.gid, error.message,
          pauseAll: error.shouldPauseAllDownloadTasks);
    } on TimeoutException {
      if (owned()) {
        await _archivePageFailed(archive.gid, 'archiveUnlockTimeout'.tr);
      }
    } catch (error) {
      if (!owned()) {
        return;
      }
      // Do not log response bodies, signed download URLs, cookies or headers.
      log.download(
          'Archive page request failed: gid=${archive.gid}, type=${error.runtimeType}');
      await _archivePageFailed(
          archive.gid,
          error is DioException
              ? 'archiveUnlockNetworkError'.tr
              : 'archiveUnlockUnexpectedPage'.tr);
    }
  }

  Future<void> _archivePageFailed(int gid, String message,
      {bool pauseAll = false}) async {
    if (archivePageErrorReporter != null) {
      archivePageErrorReporter!(message);
    } else {
      snack('archiveError'.tr, message, isShort: true);
    }
    if (pauseAll) {
      await pauseAllDownloadArchive();
    } else {
      await pauseDownloadArchive(gid);
    }
  }

  Future<void> _unlock(ArchiveDownloadedData archive) =>
      _resolveArchivePage(archive, resolveDownloadPage: false);

  Future<void> _getDownloadPageUrl(ArchiveDownloadedData archive) =>
      _resolveArchivePage(archive, resolveDownloadPage: true);

  Future<void> _getDownloadUrl(ArchiveDownloadedData archive,
      {bool reParse = false}) async {
    ArchiveDownloadInfo archiveDownloadInfo =
        archiveDownloadInfos[archive.gid]!;
    if (!_isTaskInStatus(archive.gid, [
      ArchiveStatus.parsedDownloadPageUrl,
      ArchiveStatus.parsingDownloadUrl
    ])) {
      return;
    }
    if (archiveDownloadInfo.downloadUrl != null) {
      archiveDownloadInfo.archiveStatus = ArchiveStatus.parsedDownloadUrl;
      return;
    }

    /// changed parse source from bot to official
    if (archiveDownloadInfo.parseSource == ArchiveParseSource.official.code &&
        archiveDownloadInfo.downloadPageUrl == null) {
      archiveDownloadInfo.archiveStatus = ArchiveStatus.unlocked;
      return downloadArchive(archive);
    }

    log.download(
        'Begin to parse fetch archive download url: ${archive.title}, original: ${archive.isOriginal}, parseSource: ${archive.parseSource}');

    await _updateArchiveStatus(archive.gid, ArchiveStatus.parsingDownloadUrl);

    String downloadPath;

    if (archiveDownloadInfo.parseSource == ArchiveParseSource.official.code) {
      try {
        downloadPath = await retry(
          () => ehRequest.get(
            url: archiveDownloadInfo.downloadPageUrl!,
            cancelToken: archiveDownloadInfo.cancelToken,
            parser: EHSpiderParser.downloadArchivePage2DownloadUrl,
          ),
          retryIf: (e) =>
              e is DioException && e.type != DioExceptionType.cancel,
          onRetry: (e) => log.download(
              'Parse archive download url: ${archive.title} failed, retry. Reason: ${(e as DioException).errorMsg}'),
          maxAttempts: _maxRetryTimes,
        );
      } on DioException catch (e) {
        if (e.type == DioExceptionType.cancel) {
          return;
        }

        if (_batchBoundedGids.contains(archive.gid)) {
          await pauseDownloadArchive(archive.gid);
          return;
        }
        return await _getDownloadUrl(archive);
      } on EHSiteException catch (e) {
        log.download('Download error, reason: ${e.message}');
        snack('archiveError'.tr, e.message, isShort: true);

        if (e.shouldPauseAllDownloadTasks) {
          return pauseAllDownloadArchive();
        } else {
          return pauseDownloadArchive(archive.gid);
        }
      } catch (e) {
        log.download('Parse archive download url error, reason: $e');
        snack('archiveError'.tr, e.toString(), isShort: true);
        return pauseDownloadArchive(archive.gid);
      }
    } else {
      if (!archiveBotSetting.isReady) {
        snack('archiveError'.tr, 'pauseDownloadByInvalidArchiveBotKey'.tr);
        return pauseDownloadArchive(archive.gid);
      }

      try {
        ArchiveBotResponse response = await retry(
          () => archiveBotRequest.requestResolve(
            botType: archiveBotSetting.botType.value,
            apiAddress: archiveBotSetting.apiAddress.value!,
            apiKey: archiveBotSetting.apiKey.value!,
            gid: archive.gid,
            token: archive.token,
            reParse: reParse,
            cancelToken: archiveDownloadInfo.cancelToken,
          ),
          retryIf: (e) =>
              e is DioException && e.type != DioExceptionType.cancel,
          onRetry: (e) => log.download(
              'Parse archive download url: ${archive.title} failed, retry. Reason: ${(e as DioException).message}'),
          maxAttempts: _maxRetryTimes,
        );
        log.download('Parse archive download url via bot, response: $response');

        if (response.isSuccess) {
          ArchiveResolveVO archiveResolveVO =
              archiveBotSetting.botType.value.parseResolve(response.data);
          downloadPath = archiveResolveVO.url;
        } else {
          snack('archiveError'.tr, response.errorMessage);
          return pauseDownloadArchive(archive.gid);
        }
      } on DioException catch (e) {
        if (e.type == DioExceptionType.cancel) {
          return;
        }

        if (_batchBoundedGids.contains(archive.gid)) {
          await pauseDownloadArchive(archive.gid);
          return;
        }
        return await _getDownloadUrl(archive);
      } catch (e) {
        log.download('Parse archive download url error, reason: $e');
        snack('archiveError'.tr, e.toString(), isShort: true);
        return pauseDownloadArchive(archive.gid);
      }
    }

    /// add start=1
    Uri uri = Uri.parse(downloadPath);
    Map<String, String> queryParameters = Map.from(uri.queryParameters);
    queryParameters.remove('autostart');
    queryParameters.putIfAbsent('start', () => '1');
    Uri replacedUri = uri.replace(queryParameters: queryParameters);
    downloadPath = replacedUri.toString();

    /// the bot protocol only returns the original archive url; the resample variant lives at the same path with trailing '/2' replaced by '/3'
    if (archiveDownloadInfo.parseSource != ArchiveParseSource.official.code &&
        !archive.isOriginal) {
      List<String> segments = List.of(replacedUri.pathSegments);
      if (segments.isNotEmpty && segments.last == '2') {
        segments[segments.length - 1] = '3';
        downloadPath = replacedUri.replace(pathSegments: segments).toString();
      } else {
        log.warning(
            'Bot returned archive URL without trailing /2 segment; falling back to the original variant.');
      }
    }

    if (archiveDownloadInfo.parseSource == ArchiveParseSource.official.code) {
      archiveDownloadInfo.downloadUrl = 'https://' +
          Uri.parse(archiveDownloadInfo.downloadPageUrl!).host +
          downloadPath;
    } else {
      archiveDownloadInfo.downloadUrl = downloadPath;
    }

    log.trace(
        'Parsed archive download URL; original variant: ${archive.isOriginal}');
    return _updateArchiveStatus(archive.gid, ArchiveStatus.parsedDownloadUrl);
  }

  Future<void> _transferArchive(ArchiveDownloadedData archive) async {
    final info = archiveDownloadInfos[archive.gid]!;
    final url = info.downloadUrl;
    if (url == null ||
        !_isTaskInStatus(archive.gid,
            [ArchiveStatus.parsedDownloadUrl, ArchiveStatus.downloading])) {
      return;
    }
    final token = info.cancelToken;
    bool ownsTask() =>
        !_batchServiceClosing &&
        identical(archiveDownloadInfos[archive.gid], info) &&
        identical(info.cancelToken, token) &&
        !token.isCancelled;

    var task = info.downloadTask;
    if (task == null ||
        task.url != url ||
        task.savePath != computePackingFileDownloadPath(archive)) {
      task = info.downloadTask = _generateDownloadTask(url, archive);
    }
    if (task.activeIsolateCount > 0) {
      return;
    }
    if (downloadSetting.manageArchiveDownloadConcurrency.isTrue) {
      final reserved = archiveDownloadInfos.entries
          .where((entry) =>
              entry.key != archive.gid &&
              entry.value.archiveStatus == ArchiveStatus.downloading)
          .fold(0, (sum, entry) {
        final other = entry.value.downloadTask;
        if (other == null) {
          return sum;
        }
        return sum +
            (other.activeIsolateCount > 0
                ? other.activeIsolateCount
                : other.isolateCount);
      });
      if (reserved + task.isolateCount > _maxIsolateCountsTotal) {
        log.download('Archive ${archive.title} is waiting for download slots.');
        return _updateArchiveStatus(archive.gid, ArchiveStatus.waitingIsolate);
      }
    }

    await _updateArchiveStatus(archive.gid, ArchiveStatus.downloading);
    if (!ownsTask() || task.activeIsolateCount > 0) {
      return;
    }
    info.speedComputer
      ..resetDownloadedBytes(task.currentBytes)
      ..start();
    try {
      final restartFromZero = info.restartTransfer;
      info.restartTransfer = false;
      await task.start(restartFromZero: restartFromZero);
    } on CancelException {
      return;
    } on ArchiveTransferException catch (e) {
      if (!ownsTask()) {
        return;
      }
      log.download('Archive transfer failed (${archive.gid}): ${e.message}');
      if (e.resumeBlocked) {
        await pauseDownloadArchive(archive.gid);
        if (identical(archiveDownloadInfos[archive.gid], info) && info.archiveStatus == ArchiveStatus.paused) {
          showNotifier(
            'archiveResumeBlocked'.tr,
            NotificationLevel.warning,
            title: 'archiveError'.tr,
            actionLabel: 'reDownload'.tr,
            action: () {
              if (identical(archiveDownloadInfos[archive.gid], info)) {
                unawaited(_resumeDownloadArchive(archive.gid, restartFromZero: true));
              }
            },
          );
        }
        return;
      }
      snack('archiveError'.tr, e.statusCode == 429 ? '429Hints'.tr : e.message,
          isShort: true);
      // An expired/invalid URL needs an explicit user action. Never
      // re-parse, re-unlock, or spend credits from the transfer fallback.
      return pauseDownloadArchive(archive.gid,
          needReUnlock: e.statusCode == 404 || e.statusCode == 410);
    } catch (e) {
      if (!ownsTask()) {
        return;
      }
      // Network exceptions may contain the signed archive URL.
      log.download(
          'Archive transfer failed (${archive.gid}): ${e.runtimeType}');
      snack('archiveError'.tr, 'failedToDealWith'.tr, isShort: true);
      return pauseDownloadArchive(archive.gid);
    }
    if (!ownsTask()) {
      return;
    }
    log.download(
        'Download archive success: ${archive.title}, original: ${archive.isOriginal}');
    info.speedComputer.dispose();
    return _updateArchiveStatus(archive.gid, ArchiveStatus.downloaded);
  }

  Future<void> _unpackingArchive(ArchiveDownloadedData archive) async {
    ArchiveDownloadInfo archiveDownloadInfo =
        archiveDownloadInfos[archive.gid]!;
    if (!_isTaskInStatus(
        archive.gid, [ArchiveStatus.downloaded, ArchiveStatus.unpacking])) {
      return;
    }

    log.info(
        'Unpacking archive: ${archive.title}, original: ${archive.isOriginal}');

    bool success = await extractZipArchive(
      computePackingFileDownloadPath(archive),
      computeArchiveUnpackingPath(archive),
    );

    if (!success) {
      log.error('Unpacking archive error!');
      log.uploadError(Exception('Unpacking error!'),
          extraInfos: {'archive': archive});
      snack('unpackingArchiveError'.tr,
          '${'failedToDealWith'.tr}:${archive.title}',
          isShort: true);

      archiveDownloadInfo.archiveStatus = ArchiveStatus.downloading;
      archiveDownloadInfo.downloadTask = null;
      await _deletePackingFileInDisk(archive);
      return pauseDownloadArchive(archive.gid);
    }

    if (downloadSetting.deleteArchiveFileAfterDownload.isTrue) {
      _deletePackingFileInDisk(archive);
    }

    await _saveArchiveInfoInDisk(archive);

    await _updateArchiveStatus(archive.gid, ArchiveStatus.completed);

    _tryWakeWaitingTasks();
  }

  // ALL

  Future<void> _instantiateFromDB() async {
    allGroups = (await ArchiveGroupDao.selectArchiveGroups())
        .map((e) => e.groupName)
        .toList();
    log.debug('init Archive groups: $allGroups');

    List<ArchiveDownloadedData> archives = await ArchiveDao.selectArchives();

    for (ArchiveDownloadedData archive in archives) {
      _initArchiveInMemory(archive, sort: false);
    }
    _sortArchives();
  }

  Future<ArchiveDownloadedData?> _initArchiveInfo(
      ArchiveDownloadedData archive) async {
    /// Compute and attach the sanitized title before the first DB write so the
    /// path is frozen for the lifetime of this download task.
    final int reservedBytes = utf8.encode('Archive - ${archive.gid} - ').length;
    archive = archive.copyWith(
        sanitizedTitle:
            Value(_computeSanitizedArchiveTitle(archive.title, reservedBytes)));

    if (!await _saveArchiveAndGroupInDatabase(archive)) {
      return null;
    }

    _initArchiveInMemory(archive);
    return archive;
  }

  Future<bool> _addGroup(String group) async {
    if (!allGroups.contains(group)) {
      allGroups.add(group);
    }

    return (await ArchiveGroupDao.insertArchiveGroup(
            ArchiveGroupData(groupName: group, sortOrder: 0)) >
        0);
  }

  // DB

  Future<bool> _saveArchiveAndGroupInDatabase(
      ArchiveDownloadedData archive) async {
    return appDb.transaction(() async {
      await ArchiveGroupDao.insertArchiveGroup(
          ArchiveGroupData(groupName: archive.groupName, sortOrder: 0));

      return await ArchiveDao.insertArchive(
            ArchiveDownloadedCompanion.insert(
              gid: Value(archive.gid),
              token: archive.token,
              title: archive.title,
              category: archive.category,
              pageCount: archive.pageCount,
              galleryUrl: archive.galleryUrl,
              coverUrl: archive.coverUrl,
              uploader: Value(archive.uploader),
              size: archive.size,
              publishTime: archive.publishTime,
              archiveStatusCode: archive.archiveStatusCode,
              archivePageUrl: archive.archivePageUrl,
              downloadPageUrl: const Value(null),
              downloadUrl: const Value(null),
              sortOrder: Value(archive.sortOrder),
              groupName: archive.groupName,
              isOriginal: archive.isOriginal,
              insertTime: archive.insertTime,
              tags: Value(archive.tags),
              tagRefreshTime: Value(archive.tagRefreshTime),
              parseSource: Value(archive.parseSource),
              sanitizedTitle: Value(archive.sanitizedTitle),
            ),
          ) >
          0;
    });
  }

  Future<bool> _updateArchiveInDatabase(int gid) async {
    ArchiveDownloadInfo archiveDownloadInfo = archiveDownloadInfos[gid]!;

    return await ArchiveDao.updateArchive(
          ArchiveDownloadedCompanion(
            gid: Value(gid),
            archiveStatusCode: Value(archiveDownloadInfo.archiveStatus.code),
            downloadPageUrl: archiveDownloadInfo.downloadPageUrl == null
                ? const Value.absent()
                : Value(archiveDownloadInfo.downloadPageUrl),
            downloadUrl: archiveDownloadInfo.downloadUrl == null
                ? const Value.absent()
                : Value(archiveDownloadInfo.downloadUrl),
            size: Value(archiveDownloadInfo.size),
            sortOrder: Value(archiveDownloadInfo.sortOrder),
            groupName: Value(archiveDownloadInfo.group),
          ),
        ) >
        0;
  }

  Future<bool> _deleteArchiveInfoInDatabase(int gid) async {
    return await ArchiveDao.deleteArchive(gid) > 0;
  }

  // MEMORY

  void _initArchiveInMemory(ArchiveDownloadedData archive, {bool sort = true}) {
    if (!allGroups.contains(archive.groupName)) {
      allGroups.add(archive.groupName);
    }
    archives.add(archive);

    archiveDownloadInfos[archive.gid] = ArchiveDownloadInfo(
      size: archive.size,
      parseSource: archive.parseSource,
      downloadPageUrl: archive.downloadPageUrl,
      downloadUrl: archive.downloadUrl,
      archiveStatus: ArchiveStatus.fromCode(archive.archiveStatusCode),
      cancelToken: CancelToken(),
      speedComputer: SpeedComputer(
        updateCallback: () => update(
            ['$archiveSpeedComputerId::${archive.gid}::${archive.isOriginal}']),
      ),
      sortOrder: archive.sortOrder,
      group: archive.groupName,
    );

    if (archive.downloadUrl != null) {
      archiveDownloadInfos[archive.gid]!.downloadTask =
          _generateDownloadTask(archive.downloadUrl!, archive);
    }

    if (sort) {
      _sortArchives();
    }
    update([galleryCountChangedId, '$archiveStatusId::${archive.gid}']);
  }

  Future<void> _deleteArchiveInMemory(int gid) async {
    archives.removeWhere((a) => a.gid == gid);
    ArchiveDownloadInfo? archiveDownloadInfo = archiveDownloadInfos.remove(gid);

    archiveDownloadInfo?.cancelToken.cancel();
    archiveDownloadInfo?.speedComputer.dispose();
    await archiveDownloadInfo?.downloadTask?.pause();

    update([galleryCountChangedId]);
  }

  // DISK

  Future<void> _saveArchiveInfoInDisk(ArchiveDownloadedData archive) async {
    File file =
        File(join(computeArchiveUnpackingPath(archive), metadataFileName));
    if (!await file.exists()) {
      await file.create(recursive: true);
    }

    await file.writeAsString(jsonEncode(archive.toJson()));
  }

  Future<void> _updateArchiveInfoInDisk(int gid) async {
    ArchiveDownloadedData? archive =
        archives.firstWhereOrNull((a) => a.gid == gid);
    ArchiveDownloadInfo? archiveDownloadInfo = archiveDownloadInfos[gid];
    if (archive == null || archiveDownloadInfo == null) {
      return;
    }

    ArchiveDownloadedData archiveWithUpdatedInfo = archive.copyWith(
      sortOrder: archiveDownloadInfo.sortOrder,
      groupName: archiveDownloadInfo.group,
    );

    return _saveArchiveInfoInDisk(archiveWithUpdatedInfo);
  }

  Future<void> _deletePackingFileInDisk(ArchiveDownloadedData archive) async {
    File file = File(computePackingFileDownloadPath(archive));
    if (await file.exists()) {
      await file.delete();
    }
    return;
  }

  Future<void> _deleteArchiveInDisk(ArchiveDownloadedData archive) async {
    await _deletePackingFileInDisk(archive);
    final parseSource = archiveDownloadInfos[archive.gid]?.parseSource ?? archive.parseSource;
    try {
      await ArchiveTransfer.discardSequentialCheckpoint(
        computePackingFileDownloadPath(archive),
        '${archive.gid}:${archive.isOriginal}:$parseSource',
      );
    } on FileSystemException catch (error) {
      log.warning('Archive checkpoint cleanup failed: ${error.runtimeType}');
    }

    Directory directory = Directory(computeArchiveUnpackingPath(archive));
    if (directory.existsSync()) {
      directory.deleteSync(recursive: true);
    }
  }

  Future<void> _ensureDownloadDirExists() async {
    try {
      await Directory(downloadSetting.downloadPath.value)
          .create(recursive: true);
    } on Exception catch (e) {
      log.error('Create download directory failed', e);
    }
  }
}

class ArchiveDownloadInfo {
  bool restartTransfer = false;
  /// Archive true size is different from which displayed in detail page
  int size;

  double? get transferProgress {
    if (size <= 0) {
      return archiveStatus == ArchiveStatus.downloading ? null : 0;
    }
    return (speedComputer.downloadedBytes / size).clamp(0.0, 1.0);
  }

  int parseSource;

  String? downloadPageUrl;

  String? downloadUrl;

  ArchiveStatus archiveStatus;

  CancelToken cancelToken;

  ArchiveTransfer? downloadTask;

  SpeedComputer speedComputer;

  int sortOrder;

  String group;

  ArchiveDownloadInfo({
    required this.size,
    required this.parseSource,
    this.downloadPageUrl,
    this.downloadUrl,
    required this.archiveStatus,
    required this.cancelToken,
    this.downloadTask,
    required this.speedComputer,
    required this.sortOrder,
    required this.group,
  });

  @override
  String toString() {
    return 'ArchiveDownloadInfo{size: $size, parseSource: $parseSource, archiveStatus: $archiveStatus, speedComputer: $speedComputer, sortOrder: $sortOrder, group: $group}';
  }
}

enum ArchiveStatus {
  needReUnlock(10),
  paused(20),
  unlocking(30),
  unlocked(35),
  parsingDownloadPageUrl(40),
  parsedDownloadPageUrl(45),
  parsingDownloadUrl(50),
  parsedDownloadUrl(55),
  waitingIsolate(58),
  downloading(60),
  downloaded(70),
  unpacking(80),
  completed(90),
  ;

  final int code;

  const ArchiveStatus(this.code);

  factory ArchiveStatus.fromCode(int code) {
    return ArchiveStatus.values.firstWhere((s) => s.code == code);
  }
}

enum OldArchiveStatus {
  none,
  needReUnlock,
  paused,
  unlocking,
  parsingDownloadPageUrl,
  parsingDownloadUrl,
  downloading,
  downloaded,
  unpacking,
  completed,
}

enum ArchiveParseSource {
  official(0),
  bot(1),
  ;

  final int code;

  const ArchiveParseSource(this.code);

  factory ArchiveParseSource.fromCode(int code) {
    return ArchiveParseSource.values.firstWhere((s) => s.code == code);
  }
}
