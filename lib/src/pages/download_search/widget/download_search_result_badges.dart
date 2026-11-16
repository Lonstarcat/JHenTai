import 'package:flutter/material.dart';

import '../../../widget/eh_gallery_ads_badge.dart';

/// Keep the version/Ads/AI cluster beside the category. Date and uploader
/// belong on a separate line so they cannot squeeze out the badges.
class DownloadSearchResultBadges extends StatelessWidget {
  const DownloadSearchResultBadges({
    super.key,
    required this.gid,
    required this.category,
    required this.hasAds,
    required this.hasAi,
    required this.original,
    required this.superResolution,
  });

  final int gid;
  final String category;
  final bool hasAds;
  final bool hasAi;
  final Widget original;
  final Widget superResolution;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (_, constraints) => Row(children: [
          Expanded(
            child: EHDownloadCategoryWithBadges(
              galleryId: gid,
              category: category,
              hasAds: hasAds,
              hasAi: hasAi,
              trailingInset: 4,
            ),
          ),
          ConstrainedBox(
            constraints: BoxConstraints(maxWidth: constraints.maxWidth / 3),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 6,
                children: [original, superResolution],
              ),
            ),
          ),
        ]),
      );
}
