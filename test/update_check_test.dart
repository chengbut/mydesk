import 'package:flutter_test/flutter_test.dart';
import 'package:mydesk/services/update_check.dart';

void main() {
  test('windowsAsset picks the windows zip asset', () {
    const info = UpdateInfo(
      latestVersion: '0.2.2',
      releaseUrl: 'https://example.invalid',
      notes: '',
      assets: [
        UpdateAsset(
            name: 'mydesk-0.2.2-android.apk', downloadUrl: 'a', size: 1),
        UpdateAsset(
            name: 'mydesk-0.2.2-windows.zip', downloadUrl: 'w', size: 2),
        UpdateAsset(
            name: 'mydesk-0.2.2-ios-unsigned.ipa',
            downloadUrl: 'i',
            size: 3),
      ],
    );
    expect(info.windowsAsset?.name, 'mydesk-0.2.2-windows.zip');
    expect(info.windowsAsset?.size, 2);
  });

  test('windowsAsset is null without a windows zip', () {
    const info = UpdateInfo(
      latestVersion: '0.2.2',
      releaseUrl: '',
      notes: '',
    );
    expect(info.windowsAsset, isNull);
  });
}
