# mydesk v0.2.12

- 修复中继黑帧：Windows GDI 抓帧 alpha 恒为 0，JPEG 编码被乘黑，手机收到 8fps 纯黑帧。原生层与 Dart 编码层双重置 alpha=255。
- 中继首帧日志带平均 RGB，黑帧可一眼定性。
