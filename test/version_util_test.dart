import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/utils/version_util.dart';

void main() {
  test('compares core version before BUILD', () {
    expect(compareVersion('v8.1.0+342e', '8.0.18+341'), greaterThan(0));
    expect(compareVersion('v9.0.0+401e', '10.0.0+402e'), lessThan(0));
  });

  test('compares builds numerically and accepts a tag without a build', () {
    expect(compareVersion('v8.1.0+342e', 'v8.1.0+343e'), lessThan(0));
    expect(compareVersion('8.1.0+342', 'v8.1.0+342e'), 0);
    expect(compareVersion('v8.1.0', 'v8.1.0+342e'), lessThan(0));
  });

  test('rejects a malformed release tag', () {
    expect(() => compareVersion('v8.1.0+342e', 'draft'), throwsFormatException);
  });
}
