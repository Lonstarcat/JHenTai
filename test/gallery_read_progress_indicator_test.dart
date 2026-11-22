import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/enum/config_enum.dart';
import 'package:jhentai/src/extension/string_extension.dart';
import 'package:jhentai/src/pages/download/grid/mixin/grid_download_page_mixin.dart';
import 'package:jhentai/src/service/local_config_service.dart';
import 'package:jhentai/src/service/read_progress_service.dart';
import 'package:jhentai/src/widget/gallery_read_progress_indicator.dart';

class _Config extends LocalConfigService {
  final Map<String, String> values = {};
  int reads = 0;

  @override
  Future<String?> read(
      {required ConfigEnum configKey, String subConfigKey = ''}) async {
    reads++;
    return values[subConfigKey];
  }

  @override
  Future<int> write({
    required ConfigEnum configKey,
    String subConfigKey = '',
    required String value,
  }) async {
    values[subConfigKey] = value;
    return 1;
  }

  @override
  Future<bool> delete(
          {required ConfigEnum configKey, String subConfigKey = ''}) async =>
      values.remove(subConfigKey) != null;
}

void main() {
  late _Config config;
  setUp(() {
    final oldConfig = localConfigService;
    final oldProgress = readProgressService;
    config = _Config();
    localConfigService = config;
    readProgressService = ReadProgressService();
    addTearDown(() {
      localConfigService = oldConfig;
      readProgressService = oldProgress;
    });
  });

  Widget host(
          {int gid = 1,
          int pages = 10,
          Brightness brightness = Brightness.light}) =>
      MaterialApp(
        theme: ThemeData(brightness: brightness),
        home: GalleryReadProgressIndicator(gid: gid, pageCount: pages),
      );

  testWidgets(
      'same persistent GID record updates, resets, and survives remount',
      (tester) async {
    config.values['1'] = '4';
    await tester.pumpWidget(host());
    await tester.pump();
    expect(
        tester
            .widget<CircularProgressIndicator>(
                find.byType(CircularProgressIndicator))
            .value,
        0.5);
    await readProgressService.updateReadProgress('1', 8);
    await tester.pump();
    await tester.pump();
    expect(
        tester
            .widget<CircularProgressIndicator>(
                find.byType(CircularProgressIndicator))
            .value,
        0.9);
    expect(config.values['1'], '8');
    await tester.pumpWidget(const SizedBox());
    // A fresh service reloads the same storage after an app restart.
    readProgressService = ReadProgressService();
    await tester.pumpWidget(host());
    await tester.pump();
    expect(
        tester
            .widget<CircularProgressIndicator>(
                find.byType(CircularProgressIndicator))
            .value,
        0.9);
    await readProgressService.deleteReadProgress('1');
    await tester.pump();
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  testWidgets('unknown totals and unread records never spin', (tester) async {
    await tester.pumpWidget(host());
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await readProgressService.updateReadProgress('1', 5);
    await tester.pumpWidget(host(pages: 0));
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.pumpWidget(host(pages: -1));
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  testWidgets('clamps completion and does not reuse another gallery record',
      (tester) async {
    config.values.addAll({'1': '99', '2': '1'});
    await tester.pumpWidget(host());
    await tester.pump();
    expect(
        tester
            .widget<CircularProgressIndicator>(
                find.byType(CircularProgressIndicator))
            .value,
        1);
    await tester.pumpWidget(host(gid: 2));
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.pump();
    expect(
        tester
            .widget<CircularProgressIndicator>(
                find.byType(CircularProgressIndicator))
            .value,
        0.2);
  });

  testWidgets('parent rebuilds and dispose do not reload or retain listeners',
      (tester) async {
    config.values['1'] = '4';
    await tester.pumpWidget(host());
    await tester.pump();
    await tester.pumpWidget(host());
    await tester.pump();
    expect(config.reads, 1);
    await tester.pumpWidget(const SizedBox());
    await readProgressService.updateReadProgress('1', 8);
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  for (final brightness in Brightness.values) {
    testWidgets(
        'narrow grid reading ring follows $brightness theme and keeps tap',
        (tester) async {
      config.values['1'] = '4';
      var taps = 0;
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(brightness: brightness),
        home: Scaffold(
            body: Center(
                child: SizedBox(
          width: 130,
          height: 190,
          child: GridGallery(
            title: 'A long gallery title',
            widget: const SizedBox.expand(),
            gid: 1,
            pageCount: 10,
            parseFromBot: false,
            isOriginal: false,
            onTapTitle: () => taps++,
          ),
        ))),
      ));
      await tester.pump();
      final ring = find.byType(CircularProgressIndicator);
      final color = Theme.of(tester.element(ring)).colorScheme.outline;
      expect(tester.widget<CircularProgressIndicator>(ring).value, 0.5);
      expect(tester.widget<CircularProgressIndicator>(ring).valueColor!.value,
          color);
      await tester.tap(find.text('A long gallery title'.breakWord));
      expect(taps, 1);
      expect(tester.takeException(), isNull);
    });
  }
}
