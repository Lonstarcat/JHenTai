import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:html/parser.dart';
import 'package:jhentai/src/model/download_batch_update.dart';
import 'package:jhentai/src/service/download_batch_update_service.dart';
import 'package:jhentai/src/service/download_gallery_versions.dart';
import 'package:jhentai/src/utils/eh_spider_parser.dart';

import 'batch_update_fakes.dart';

void main() {
  test('restored links and saved observations merge, even during startup',
      () async {
    final loading = Completer<String?>();
    String? written;
    final versions = DownloadGalleryVersions(
      read: () => loading.future,
      write: (value) async => written = value,
    );
    addTearDown(versions.dispose);
    final init = versions.doInitBean();
    await versions.record([(1, 2), (3, 3), (-1, 5), (9, 0)]);
    loading.complete('[4,"5",0]');
    await init;
    expect(written, '[1,4]');
    expect(versions.hasNewerVersion(1), isTrue);
    expect(versions.hasNewerVersion(2), isFalse);
    expect(versions.hasNewerVersion(3), isFalse);
    expect(versions.hasNewerVersion(4), isTrue);

    final restored = DownloadGalleryVersions(read: () async => written);
    addTearDown(restored.dispose);
    await restored.doInitBean();
    expect(restored.hasNewerVersion(1), isTrue);
    expect(restored.hasNewerVersion(4), isTrue);
    expect(restored.hasNewerVersion(5), isFalse);
  });

  test('parent is identified by label, not the Posted row position', () async {
    final parent = EHSpiderParser.detailPageDocument2ParentGalleryUrl(parse('''
      <div id="gdd"><table>
        <tr><td class="gdt1">Posted:</td><td class="gdt2">2026-11-08</td></tr>
        <tr><td class="gdt1">Parent:</td><td class="gdt2">
          <a href="https://e-hentai.org/g/10/0123456789/">Older</a>
        </td></tr>
      </table></div>
    '''));
    expect(parent?.gid, 10);
    final versions = DownloadGalleryVersions();
    addTearDown(versions.dispose);
    await versions.observeDetail(testDetail(11)..parentGalleryUrl = parent);
    expect(versions.hasNewerVersion(10), isTrue);
    expect(versions.hasNewerVersion(11), isFalse);
    await versions.observeDetail(testDetail(11, next: 12));
    expect(versions.hasNewerVersion(11), isTrue);
    expect(versions.hasNewerVersion(12), isFalse);
  });

  test('discovery marks old items even when duplicates or quotes block update',
      () async {
    final backend = FakeBatchBackend()
      ..details.addAll({
        1: testDetail(1, next: 11),
        11: testDetail(11),
        2: testDetail(2, next: 12),
        12: testDetail(12),
        3: testDetail(3),
        4: testDetail(4, next: 4),
      })
      ..existing.add(11)
      ..quoteFailures.add(2);
    final versions = DownloadGalleryVersions();
    final service = DownloadBatchUpdateService(
      backend,
      onNewerVersion: (old, next) => unawaited(versions.record([(old, next)])),
    );
    addTearDown(versions.dispose);
    addTearDown(service.dispose);
    await service.check([
      testSource(1),
      testSource(2, archive: true),
      testSource(3),
      testSource(4),
    ]);
    expect(service.items.map((item) => item.status), [
      BatchUpdateItemStatus.existing,
      BatchUpdateItemStatus.failed,
      BatchUpdateItemStatus.latest,
      BatchUpdateItemStatus.failed,
    ]);
    expect(versions.hasNewerVersion(1), isTrue);
    expect(versions.hasNewerVersion(2), isTrue);
    for (final gid in [3, 4, 11, 12]) {
      expect(versions.hasNewerVersion(gid), isFalse);
    }
    expect(backend.submissions, isEmpty);
  });
}
