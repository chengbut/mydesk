// mydesk 的界面依赖平台通道（WebRTC/无障碍等），这里只做占位冒烟测试，
// 避免 flutter create 生成的默认计数器测试引用不存在的 MyApp。
// 真正的逻辑测试在同目录其他 *_test.dart 中。
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('placeholder smoke test', () {
    expect(1 + 1, 2);
  });
}
