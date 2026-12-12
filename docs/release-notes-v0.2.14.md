# mydesk v0.2.14

- 修复中继无帧：Windows GDI 抓帧经 MethodChannel 返回 unmodifiable 字节，0.2.12 的 alpha 兜底原地修改每帧抛 Unsupported operation，鉴权通过但一帧都发不出。改为先拷贝可写像素再置 alpha=255。
- 含 0.2.13 的自动更新退出循环修复（kAppVersion 同步升至 0.2.14）。
