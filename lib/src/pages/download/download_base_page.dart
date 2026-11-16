import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/enum/config_enum.dart';
import 'package:jhentai/src/extension/widget_extension.dart';
import 'package:jhentai/src/pages/download/grid/local/local_gallery_grid_page.dart';
import 'package:jhentai/src/service/local_config_service.dart';
import 'package:jhentai/src/setting/preference_setting.dart';
import 'package:jhentai/src/service/download_task_navigation_service.dart';
import 'package:simple_animations/animation_controller_extension/animation_controller_extension.dart';
import 'package:simple_animations/animation_mixin/animation_mixin.dart';
import '../../config/ui_config.dart';
import '../../model/download_multi_select_toolbar.dart';
import '../../utils/batch_update_util.dart';
import '../../routes/routes.dart';
import 'grid/archive/archive_grid_download_page.dart';
import 'grid/archive/archive_grid_download_page_logic.dart';
import 'grid/gallery/gallery_grid_download_page.dart';
import 'grid/gallery/gallery_grid_download_page_logic.dart';
import 'download_page_controller_scope.dart';
import 'download_reorder_mode.dart';
import 'list/archive/archive_list_download_page.dart';
import 'list/archive/archive_list_download_page_logic.dart';
import 'list/gallery/gallery_list_download_page.dart';
import 'list/gallery/gallery_list_download_page_logic.dart';
import 'mixin/archive/archive_download_page_logic_mixin.dart';
import 'mixin/gallery/gallery_download_page_logic_mixin.dart';
import 'list/local/local_gallery_list_page.dart';

class DownloadPage extends StatefulWidget {
  const DownloadPage({Key? key}) : super(key: key);

  /// Locate only in the page that opened the dialog, not an offstage instance.
  static Future<bool> locateFrom(BuildContext context, DownloadToolbarKind kind, int gid) async {
    if (!context.mounted) {
      return false;
    }
    return await context.findAncestorStateOfType<_DownloadPageState>()?._locate(kind, gid) ?? false;
  }

  @override
  State<DownloadPage> createState() => _DownloadPageState();
}

class _DownloadPageState extends State<DownloadPage> {
  final DownloadPageControllerScope _controllers =
      DownloadPageControllerScope();
  late DownloadPageGalleryType galleryType =
      _galleryTypeForNavigation(downloadTaskNavigationTarget.value) ??
          preferenceSetting.defaultDownloadTab.value;
  DownloadPageBodyType bodyType = GetPlatform.isMobile
      ? DownloadPageBodyType.list
      : DownloadPageBodyType.grid;
  Completer<void> bodyTypeCompleter = Completer<void>();
  DownloadToolbarKind? _pendingBatchUpdate;

  @override
  void initState() {
    super.initState();

    downloadTaskNavigationTarget.addListener(_handleTaskNavigation);
    downloadPageNavigationPending.addListener(_openPendingBatchUpdate);
    _handleTaskNavigation();

    localConfigService
        .read(configKey: ConfigEnum.downloadPageBodyType)
        .then((bodyTypeString) {
      if (bodyTypeString != null) {
        bodyType =
            DownloadPageBodyType.values[int.tryParse(bodyTypeString) ?? 0];
      }
    }).whenComplete(() {
      bodyTypeCompleter.complete();
      _handleTaskNavigation();
      _openPendingBatchUpdate();
    });
  }

  @override
  void dispose() {
    downloadTaskNavigationTarget.removeListener(_handleTaskNavigation);
    downloadPageNavigationPending.removeListener(_openPendingBatchUpdate);
    exitAllDownloadReorderModes();
    _controllers.dispose();
    super.dispose();
  }

  DownloadPageGalleryType? _galleryTypeForNavigation(
      DownloadTaskNavigationTarget? target) {
    return switch (target?.taskType) {
      'archive' || 'batchArchiveUpdate' => DownloadPageGalleryType.archive,
      'download' ||
      'favorite' ||
      'batchGalleryUpdate' =>
        DownloadPageGalleryType.download,
      _ => null,
    };
  }

  void _handleTaskNavigation() {
    final DownloadTaskNavigationTarget? target =
        downloadTaskNavigationTarget.value;
    final DownloadPageGalleryType? targetType =
        _galleryTypeForNavigation(target);
    if (!mounted || targetType == null) {
      return;
    }
    if (targetType != galleryType) {
      exitAllDownloadReorderModes();
      setState(() => galleryType = targetType);
    }
    _pendingBatchUpdate = target?.batchUpdateKind;
    downloadTaskNavigationTarget.value = null;
    _openPendingBatchUpdate();
  }

  void _openPendingBatchUpdate() {
    final kind = _pendingBatchUpdate;
    if (!mounted ||
        kind == null ||
        !bodyTypeCompleter.isCompleted ||
        downloadPageNavigationPending.value ||
        Get.currentRoute == Routes.lock) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          _pendingBatchUpdate != kind ||
          downloadPageNavigationPending.value ||
          Get.currentRoute == Routes.lock) {
        return;
      }
      _pendingBatchUpdate = null;
      // Viewing a notification is never authority to check, submit or pay.
      unawaited(batchUpdateFlow.openExisting(kind, onLocate: (gid) => _locate(kind, gid)));
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<bool> _locate(DownloadToolbarKind kind, int gid) async {
    final type = kind == DownloadToolbarKind.archive ? DownloadPageGalleryType.archive : DownloadPageGalleryType.download;
    if (galleryType != type) {
      exitAllDownloadReorderModes();
      setState(() => galleryType = type);
    }
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted || galleryType != type) {
      return false;
    }
    final list = bodyType == DownloadPageBodyType.list;
    if (kind == DownloadToolbarKind.archive) {
      final ArchiveDownloadPageLogicMixin? logic = list
          ? _controllers.lookup<ArchiveListDownloadPageLogic>()
          : _controllers.lookup<ArchiveGridDownloadPageLogic>();
      logic?.exitSelectMode();
      return await logic?.locateDownloadTask(gid, context) ?? false;
    }
    final GalleryDownloadPageLogicMixin? logic = list
        ? _controllers.lookup<GalleryListDownloadPageLogic>()
        : _controllers.lookup<GalleryGridDownloadPageLogic>();
    logic?.exitSelectMode();
    return await logic?.locateDownloadTask(gid, context) ?? false;
  }

  @override
  Widget build(BuildContext context) {
    return Material(
      child: NotificationListener<DownloadPageBodyTypeChangeNotification>(
        onNotification: (DownloadPageBodyTypeChangeNotification notification) {
          exitAllDownloadReorderModes();
          setState(() {
            galleryType = notification.galleryType ?? galleryType;
            bodyType = notification.bodyType ?? bodyType;
          });
          localConfigService.write(
              configKey: ConfigEnum.downloadPageBodyType,
              value: (notification.bodyType ?? bodyType).index.toString());
          return true;
        },
        child: FutureBuilder(
          future: bodyTypeCompleter.future,
          builder: (_, __) => !bodyTypeCompleter.isCompleted
              ? const Center()
              : galleryType == DownloadPageGalleryType.download
                  ? bodyType == DownloadPageBodyType.list
                      ? GalleryListDownloadPage(
                          logic: _controllers
                              .obtain(GalleryListDownloadPageLogic.new),
                          key: const PageStorageKey('GalleryListDownloadBody'))
                      : GalleryGridDownloadPage(
                          logic: _controllers
                              .obtain(GalleryGridDownloadPageLogic.new,
                                  disposeResources: (logic) {
                            // Scroll2TopLogicMixin already disposes the active
                            // controller; release only the other grid level.
                            (logic.state.isAtRoot
                                    ? logic.state.galleryScrollController
                                    : logic.state.rootScrollController)
                                .dispose();
                          }),
                          key: const PageStorageKey('GalleryGridDownloadBody'))
                  : galleryType == DownloadPageGalleryType.archive
                      ? bodyType == DownloadPageBodyType.list
                          ? ArchiveListDownloadPage(
                              logic: _controllers
                                  .obtain(ArchiveListDownloadPageLogic.new),
                              key: const PageStorageKey(
                                  'ArchiveListDownloadBody'))
                          : ArchiveGridDownloadPage(
                              logic: _controllers
                                  .obtain(ArchiveGridDownloadPageLogic.new,
                                      disposeResources: (logic) {
                                (logic.state.isAtRoot
                                        ? logic.state.galleryScrollController
                                        : logic.state.rootScrollController)
                                    .dispose();
                              }),
                              key: const PageStorageKey(
                                  'ArchiveGridDownloadBody'))
                      : bodyType == DownloadPageBodyType.list
                          ? LocalGalleryListPage(
                              key: const PageStorageKey('LocalGalleryListBody'))
                          : LocalGalleryGridPage(
                              key:
                                  const PageStorageKey('LocalGalleryGridBody')),
        ),
      ),
    ).enableMouseDrag();
  }
}

enum DownloadPageGalleryType { download, archive, local }

enum DownloadPageBodyType { list, grid }

class DownloadPageBodyTypeChangeNotification extends Notification {
  DownloadPageGalleryType? galleryType;
  DownloadPageBodyType? bodyType;

  DownloadPageBodyTypeChangeNotification({this.galleryType, this.bodyType});
}

class DownloadPageSegmentControl extends StatelessWidget {
  final DownloadPageGalleryType galleryType;

  const DownloadPageSegmentControl({Key? key, required this.galleryType})
      : super(key: key);

  @override
  Widget build(BuildContext context) {
    return CupertinoSlidingSegmentedControl<DownloadPageGalleryType>(
      groupValue: galleryType,
      padding: const EdgeInsets.symmetric(vertical: 2, horizontal: 3),
      children: {
        DownloadPageGalleryType.download: SizedBox(
          width: UIConfig.downloadPageSegmentedControlWidth,
          child: Center(
            child: Text(
              'download'.tr,
              style: const TextStyle(
                  fontSize: UIConfig.downloadPageSegmentedTextSize,
                  fontWeight: FontWeight.bold),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ),
        DownloadPageGalleryType.archive: Text(
          'archive'.tr,
          style: const TextStyle(
              fontSize: UIConfig.downloadPageSegmentedTextSize,
              fontWeight: FontWeight.bold),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        DownloadPageGalleryType.local: Text(
          'local'.tr,
          style: const TextStyle(
              fontSize: UIConfig.downloadPageSegmentedTextSize,
              fontWeight: FontWeight.bold),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      },
      onValueChanged: (value) =>
          DownloadPageBodyTypeChangeNotification(galleryType: value!)
              .dispatch(context),
    );
  }
}

class GroupOpenIndicator extends StatefulWidget {
  final bool isOpen;

  const GroupOpenIndicator({Key? key, required this.isOpen}) : super(key: key);

  @override
  State<GroupOpenIndicator> createState() => _GroupOpenIndicatorState();
}

class _GroupOpenIndicatorState extends State<GroupOpenIndicator>
    with AnimationMixin {
  bool isOpen = false;
  late Animation<double> animation =
      Tween<double>(begin: 0.0, end: -0.25).animate(controller);

  @override
  void initState() {
    super.initState();

    isOpen = widget.isOpen;
    if (isOpen) {
      controller.forward(from: 1);
    }
  }

  @override
  void didUpdateWidget(covariant GroupOpenIndicator oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (oldWidget.isOpen == widget.isOpen) {
      return;
    }

    isOpen = widget.isOpen;
    if (isOpen) {
      controller.play(duration: const Duration(milliseconds: 150));
    } else {
      controller.playReverse(duration: const Duration(milliseconds: 150));
    }
  }

  @override
  Widget build(BuildContext context) {
    return RotationTransition(
      turns: animation,
      child: const Icon(Icons.keyboard_arrow_left),
    );
  }
}
