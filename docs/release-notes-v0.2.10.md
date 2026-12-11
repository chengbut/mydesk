# mydesk 0.2.10

画面第一优先：Windows 被控改原生 GDI 抓屏。

- 真机证据：0.2.7/0.2.8 连接后 Windows 被控进程原生崩溃消失
  （事件日志 ucrtbase 0xc0000409，信令 peers 掉 0），WebRTC
  getDisplayMedia/captureFrame 采集把中继保底一起拖死，手机无画面。
- Windows 被控跳过 WebRTC 采集，改原生 GDI BitBlt 抓主屏，
  BGRA 经 isolate 编 JPEG 走中继帧流；输入/聊天/剪贴板走 relay 通道。
- 抓屏首错直接通知主控端；手机无帧 12 秒状态栏显示诊断
  （鉴权/入站帧/直连解码），不再黑屏猜。
- 中继常开、永不 relay_stop、看门狗重发 hello 全部保留。
