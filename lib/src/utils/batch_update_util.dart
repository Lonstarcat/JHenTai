import 'dart:async';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import '../model/download_batch_update.dart';
import '../model/download_multi_select_toolbar.dart';
import '../service/download_batch_update_backend.dart';
import '../service/download_batch_update_service.dart';
import '../service/archive_download_service.dart';
import '../service/gallery_download/gallery_download_service.dart';
import '../setting/user_setting.dart';
import '../widget/download_batch_update_dialog.dart';
import '../widget/eh_alert_dialog.dart';
import 'notifier_util.dart';

class BatchUpdateFlow {
  bool _dialogOpen = false;
  final DownloadBatchUpdateService service;

  BatchUpdateFlow({DownloadBatchUpdateService? service})
      : service = service ?? downloadBatchUpdateService;

  bool hasSessionFor(DownloadToolbarKind kind) => service.hasSessionFor(kind);

  /// Viewing a retained session never starts checks, purchases or new tasks.
  Future<void> openExisting(DownloadToolbarKind kind,
          {BatchUpdateLocator? onLocate}) =>
      _showCurrentSession(kind, onLocate);

  Future<void> open(List<BatchUpdateSource> sources, DownloadToolbarKind kind,
      {BatchUpdateLocator? onLocate}) async {
    if (_dialogOpen || service.deletingOld) {
      return;
    }
    if (sources.isEmpty) {
      return openExisting(kind, onLocate: onLocate);
    }
    if (!service.active) {
      if (!userSetting.hasLoggedIn()) {
        showNotifier('needLoginToOperate'.tr, NotificationLevel.warning);
        return;
      }
      _dialogOpen = true;
      try {
        final confirm = await Get.dialog<bool>(EHDialog(
            title: 'batchUpdate'.tr, content: 'batchUpdateConfirm'.tr));
        if (confirm != true) {
          return;
        }
        if (!service.active) {
          unawaited(service.check(sources).then((_) {
            if (!_dialogOpen && service.phase == BatchUpdatePhase.review) {
              showNotifier('batchUpdateReady'.tr, NotificationLevel.info);
            }
          }));
        }
      } finally {
        _dialogOpen = false;
      }
    }
    await _showCurrentSession(kind, onLocate);
  }

  Future<void> _showCurrentSession(
      DownloadToolbarKind kind, BatchUpdateLocator? onLocate) async {
    if (_dialogOpen) {
      return;
    }
    _dialogOpen = true;
    try {
      DownloadBatchUpdateDialog buildDialog() => DownloadBatchUpdateDialog(
          service: service,
          kind: kind,
          onLocate: onLocate,
          onSubmit: () {
            unawaited(service.submit().then((_) {
              showNotifier(
                  batchUpdateSummary(service),
                  service.count(BatchUpdateItemStatus.failed) > 0 ||
                          service.stoppedCount > 0
                      ? NotificationLevel.warning
                      : NotificationLevel.success);
            }, onError: (Object error, StackTrace stack) {
              showNotifier(
                  'batchUpdateSubmitFailed'.tr, NotificationLevel.error);
            }));
          });
      Widget presentation = buildDialog();
      // Download completion happens after registration, outside the batch
      // service. Observe the live queue so buttons become available in-place.
      if (service.backend is DownloadBatchUpdateBackend) {
        presentation = kind == DownloadToolbarKind.gallery
            ? GetBuilder<GalleryDownloadService>(
                id: galleryDownloadService.activeDownloadTaskChangedId,
                builder: (_) => buildDialog(),
              )
            : GetBuilder<ArchiveDownloadService>(
                id: ArchiveDownloadService.activeDownloadTaskChangedId,
                builder: (_) => buildDialog(),
              );
      }
      await Get.dialog<void>(presentation, barrierDismissible: false);
    } finally {
      _dialogOpen = false;
    }
  }
}

final batchUpdateFlow = BatchUpdateFlow();
