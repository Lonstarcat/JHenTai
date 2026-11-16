import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../enum/config_enum.dart';
import '../model/gallery_detail.dart';
import '../utils/serial_config_writer.dart';
import 'jh_service.dart';
import 'local_config_service.dart';
import 'log.dart';

final downloadGalleryVersions = DownloadGalleryVersions();

/// Remembers verified relationships, not title matches or inferred GID order.
/// Only the older GID is needed for the badge; no URLs or credentials are saved.
class DownloadGalleryVersions extends ChangeNotifier
    with JHLifeCircleBeanErrorCatch
    implements JHLifeCircleBean {
  DownloadGalleryVersions({
    Future<String?> Function()? read,
    Future<void> Function(String)? write,
  })  : _read = read ??
            (() => localConfigService.read(
                configKey: ConfigEnum.downloadGalleryVersions)),
        _write = write ??
            ((value) async {
              await localConfigService.write(
                  configKey: ConfigEnum.downloadGalleryVersions, value: value);
            });

  final Future<String?> Function() _read;
  final Future<void> Function(String) _write;
  final _writer = SerialConfigWriter();
  final Set<int> _olderGids = {};
  bool _loaded = false;

  bool hasNewerVersion(int? gid) => _olderGids.contains(gid);

  @override
  List<JHLifeCircleBean> get initDependencies =>
      [...super.initDependencies, localConfigService];

  @override
  Future<void> doInitBean() async {
    final stored = <int>{};
    try {
      final raw = await _read();
      final decoded = raw == null ? null : jsonDecode(raw);
      if (decoded is List) {
        stored.addAll(decoded.whereType<int>().where((gid) => gid > 0));
      }
    } catch (error, stack) {
      log.error('Read download version badges failed', error, stack);
    }
    // Download records can be restored before the config finishes loading.
    final hasNewRecords = !stored.containsAll(_olderGids);
    final previousCount = _olderGids.length;
    _olderGids.addAll(stored);
    _loaded = true;
    if (_olderGids.length != previousCount) {
      notifyListeners();
    }
    if (hasNewRecords) {
      await _save();
    }
  }

  @override
  Future<void> doAfterBeanReady() async {}

  Future<void> observeDetail(GalleryDetail detail) => record([
        if (detail.parentGalleryUrl case final parent?)
          (parent.gid, detail.galleryUrl.gid),
        for (final child in detail.childrenGalleries ?? [])
          (detail.galleryUrl.gid, child.galleryUrl.gid),
      ]);

  Future<void> record(Iterable<(int, int)> relations) async {
    var changed = false;
    for (final (older, newer) in relations) {
      if (older > 0 && newer > 0 && older != newer && _olderGids.add(older)) {
        changed = true;
      }
    }
    if (!changed) {
      return;
    }
    notifyListeners();
    if (_loaded) {
      await _save();
    }
  }

  Future<void> _save() async {
    try {
      await _writer.run(() => _write(jsonEncode(_olderGids.toList())));
    } catch (error, stack) {
      log.error('Save download version badges failed', error, stack);
    }
  }
}
