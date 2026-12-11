# mydesk v0.2.8

修「双端 0.2.7 画面仍不显示」：

- 信令串行处理：offer 与 relay_hello 并发时，被控端 offer 的 teardown/reset 会杀掉刚鉴权好的中继帧流，现逐条排队处理（中继帧不排队）。
- 永不 relay_stop：videoWidth>0 只是轨道元数据证明不了上屏，停中继后回不来正是闪一下黑；中继常开保底，直连证明后 UI 优先直连。
- 看门狗盲区补齐：直连解码在涨但中继零帧时周期重发 relay_hello，不再直接 return。
- 已鉴权同对端重发 hello 不换挑战（迟到应答曾被误判密码错误闩锁），直接回 ok 重启帧流。
- 屏幕采集单飞：中继抓帧与直连共享共用同一路采集流，不再并发 getDisplayMedia 互相覆盖。
