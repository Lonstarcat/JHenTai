import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/l18n/locale_text.dart';
import 'package:jhentai/src/pages/download/grid/mixin/grid_download_page_mixin.dart';
import 'package:jhentai/src/pages/download_search/widget/download_search_result_badges.dart';
import 'package:jhentai/src/service/download_gallery_versions.dart';
import 'package:jhentai/src/setting/style_setting.dart';
import 'package:jhentai/src/widget/eh_gallery_ads_badge.dart';
import 'package:jhentai/src/widget/eh_gallery_category_tag.dart';

void main() {
  setUp(() {
    final ads = styleSetting.showAdsBadge.value;
    final ai = styleSetting.showAiBadge.value;
    styleSetting.showAdsBadge.value = true;
    styleSetting.showAiBadge.value = true;
    addTearDown(() {
      styleSetting.showAdsBadge.value = ads;
      styleSetting.showAiBadge.value = ai;
    });
  });

  for (final (index, locale) in [
    const Locale('zh', 'CN'),
    const Locale('en', 'US'),
    const Locale('ru', 'RU'),
  ].indexed) {
    testWidgets('narrow search layout fits all badges in $locale',
        (tester) async {
      final gid = 301 + index;
      await tester.pumpWidget(GetMaterialApp(
        locale: locale,
        translations: LocaleText(),
        home: Scaffold(
          body: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(1.5)),
            child: Center(
              child: SizedBox(
                width: 174,
                child: DownloadSearchResultBadges(
                  gid: gid,
                  category: 'Doujinshi',
                  hasAds: true,
                  hasAi: true,
                  original: const Text('Original'),
                  superResolution: const Text('AI(123/456)'),
                ),
              ),
            ),
          ),
        ),
      ));
      expect(find.byType(EHGalleryNewVersionBadge), findsNothing);
      await downloadGalleryVersions.record([(gid, gid + 100)]);
      await tester.pump();
      final category = tester.getRect(find.byType(EHGalleryCategoryTag));
      final version = tester.getRect(find.byType(EHGalleryNewVersionBadge));
      final ads = tester.getRect(find.byType(EHGalleryAdsBadge));
      final ai = tester.getRect(find.byType(EHGalleryAiBadge));
      final original = tester.getRect(find.text('Original'));
      expect(version.width, greaterThan(0));
      expect(version.left - category.right, closeTo(4, 0.1));
      expect(ads.left, greaterThanOrEqualTo(version.right));
      expect(ai.left, greaterThanOrEqualTo(ads.right));
      expect(ai.right, lessThanOrEqualTo(original.left));
      expect(tester.takeException(), isNull);
      styleSetting.showAdsBadge.value = false;
      styleSetting.showAiBadge.value = false;
      await tester.pump();
      expect(find.byType(EHGalleryAdsBadge), findsNothing);
      expect(find.byType(EHGalleryAiBadge), findsNothing);
      expect(find.byType(EHGalleryNewVersionBadge), findsOneWidget);
    });
  }

  testWidgets('grid stacks cover badges on the older gallery only',
      (tester) async {
    await downloadGalleryVersions.record([(401, 402)]);
    await tester.pumpWidget(GetMaterialApp(
      locale: const Locale('zh', 'CN'),
      translations: LocaleText(),
      home: const Scaffold(
        body: Row(children: [
          EHGalleryCoverBadges(galleryId: 401, hasAds: true, hasAi: true),
          EHGalleryCoverBadges(galleryId: 402, hasAds: false, hasAi: false),
        ]),
      ),
    ));
    expect(find.text('有新版'), findsOneWidget);
    expect(tester.getBottomLeft(find.byType(EHGalleryNewVersionBadge)).dy,
        lessThan(tester.getTopLeft(find.byType(EHGalleryAdsBadge)).dy));
    expect(tester.takeException(), isNull);
  });

  testWidgets('narrow grid preserves room for the original-image badge',
      (tester) async {
    await downloadGalleryVersions.record([(501, 502)]);
    await tester.pumpWidget(GetMaterialApp(
      locale: const Locale('ru', 'RU'),
      translations: LocaleText(),
      home: const Scaffold(
        body: MediaQuery(
          data: MediaQueryData(textScaler: TextScaler.linear(2)),
          child: SizedBox(
            width: 120,
            height: 160,
            child: GridGallery(
              gid: 501,
              title: 'Gallery',
              widget: SizedBox.expand(child: ColoredBox(color: Colors.grey)),
              parseFromBot: false,
              isOriginal: true,
              hasAds: true,
              hasAi: true,
            ),
          ),
        ),
      ),
    ));
    final badges = tester.getRect(find.byType(EHGalleryCoverBadges));
    final original = tester.getRect(find.text('original'.tr));
    expect(badges.width, inExclusiveRange(0, 57));
    expect(badges.right, lessThanOrEqualTo(original.left));
    expect(find.byType(EHGalleryNewVersionBadge), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
