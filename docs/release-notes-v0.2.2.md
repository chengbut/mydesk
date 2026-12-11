# mydesk v0.2.2

## 免开 Tailscale（信令）
- 默认信令地址改为 Tailscale Funnel 公网 wss 优先，Tailscale/LAN 地址回退；旧默认设置自动迁移。Funnel 在台式机 tailnet 启用后，手机不开 Tailscale 也能连信令。
- 信令地址每轮从第一个开始依次尝试，不再轮转到旧局域网地址白等。
- iOS 加入 ATS 例外与本地网络说明，明文 ws 信令不再被系统拦截。

## 自动更新
- Windows 真自动更新：启动/每 6 小时查 GitHub 最新版，自动下载 windows zip（直连不通走镜像）、校验、备份后替换程序文件、失败回滚、自动重启；配置保留。
- iOS 自动更新走 SideStore 源（altstore-source-cn.json 国内镜像源），App 内提示改为引导 SideStore 刷新更新。

## iOS 屏幕广播
- CI 构建自动创建 Broadcast Upload Extension target，IPA 内含 .appex，系统屏幕共享列表出现 mydesk（侧载签名/App Group 以 SideStore 实际签名为准）。

## 信令服务器
- 连接超时清理半开僵尸连接，health 增加 stats/bannedIps，日志落 signaling.log。

## 已知限制
- Funnel 只解决信令可达；WebRTC 媒体仍靠 STUN 直连，跨 NAT 失败需在设置里填自己的 TURN。
- iOS 不能被控（系统限制），广播帧转发仍待真机验证；Windows 锁屏/UAC 不可控。
