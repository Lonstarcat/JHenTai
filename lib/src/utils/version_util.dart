final _releaseVersion = RegExp(r'^v?(\d+)\.(\d+)\.(\d+)(?:\+(\d+)e?)?$');

/// Compares the numeric APP version, then BUILD, ignoring the fork suffix.
int compareVersion(String a, String b) {
  final left = _releaseVersion.firstMatch(a);
  final right = _releaseVersion.firstMatch(b);

  if (left == null || right == null) {
    throw const FormatException('Invalid release version');
  }

  for (var i = 1; i <= 4; i++) {
    final order = int.parse(left[i] ?? '0').compareTo(int.parse(right[i] ?? '0'));
    if (order != 0) {
      return order;
    }
  }

  return 0;
}
