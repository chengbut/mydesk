# mydesk v0.2.1

修复注册死循环：0.2.0 信令服务器注册成功后又下发新的 auth_nonce，客户端收到就重复注册，短时间内刷满服务器限速（rate_limited）被踢掉、重连再循环，表现为“信令连接中/重连中”、在线状态跳动，手机与台式机均受影响。

- 客户端：已注册/注册进行中忽略多余 auth_nonce，register 幂等；被限速后长退避重连且不误报对方离线。
- 信令服务器（server.py / server.js）：注册成功后不再下发新 nonce，仅连接时与注册失败重试时下发；旧客户端连新服务器也能稳定在线。
- 版本 0.2.1（+7）。

各平台包：Windows zip、Android apk、iOS unsigned ipa、macOS dmg。iOS 仍不能被控（系统限制），广播实时帧待 Mac 联调；Windows 锁屏/UAC 不可控。画面连通需真机验证。
