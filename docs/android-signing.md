# 安卓固定签名与覆盖安装

## 为什么要做

安卓判断「能不能覆盖安装」看两件事：包名相同（`com.mydesk.mydesk`，不变），
且签名证书相同。此前 CI 用 `flutter create` 模板打包，release 构建签的是
每次在 CI 机器上现生成的 debug keystore，等于每一版 APK 的签名都不一样，
历版之间互相不能覆盖安装，只能卸载重装、丢数据。

改造后：所有安卓包（手机 + TV，同一包名）都用同一把固定的 release
keystore 签名，之后每版都能覆盖安装，设备码、设置、连接历史保留。

## 一次性准备（主账号/老板做，只做一次）

### 1. 生成 keystore

在自己电脑上执行（需要 JDK 的 `keytool`），密码自己定、记进密码管理器，
不要发聊天、不要进仓库：

```bash
keytool -genkeypair -v \
  -keystore mydesk-release.keystore \
  -alias mydesk \
  -keyalg RSA -keysize 2048 \
  -validity 10000
```

- `-alias mydesk`：密钥别名，后面 secret `ANDROID_KEY_ALIAS` 就填 `mydesk`
  （也可以自定，但三处必须一致：生成时、secret、备份记录）。
- 有效期 10000 天（约 27 年），避免证书过期导致不能覆盖。
- keytool 会问 keystore 密码和 key 密码，可以设成同一个，也可以分开；
  分开时两个密码都要记牢。

### 2. 备份保管（最重要）

- keystore 文件 + 两个密码 + alias，四样一起备份，至少两处：一处密码
  管理器、一处离线介质（U盘/移动硬盘），不要只放云盘、不要进 Git 仓库。
- **丢了 keystore 或密码 = 再也签不出同签名包**，之后所有更新都得让用户
  卸载重装，没有任何找回办法。
- **泄露 = 别人能冒充 mydesk 发包**，且换新钥匙同样要用户卸载重装一次；
  所以只进 GitHub secret 和自己的备份，不经聊天/邮件传递。

### 3. 配 GitHub Actions secrets

仓库 `chengbut/mydesk` → Settings → Secrets and variables → Actions →
New repository secret，建四个：

| Secret | 内容 |
| --- | --- |
| `ANDROID_KEYSTORE_BASE64` | keystore 文件的 base64（见下） |
| `ANDROID_KEYSTORE_PASSWORD` | keystore 密码 |
| `ANDROID_KEY_ALIAS` | 别名，如 `mydesk` |
| `ANDROID_KEY_PASSWORD` | key 密码 |

base64 编码（把文件转成一串文本才能存进 secret）：

```bash
# macOS / Linux
base64 -i mydesk-release.keystore | tr -d '\n' > keystore.b64.txt
# Windows PowerShell
[Convert]::ToBase64String([IO.File]::ReadAllBytes("mydesk-release.keystore")) | Set-Content keystore.b64.txt
```

把 `keystore.b64.txt` 的内容整段粘进 `ANDROID_KEYSTORE_BASE64`，粘完删掉
这个 txt 文件（它等同于 keystore 本身）。

## CI 怎么用（已改造）

- `build.yml` 的 android / android-tv job 开头先检查四个 secret，
  **缺任何一个直接失败并报缺哪项**，绝不悄悄回退 debug 签名冒充正式包。
  也就是说 secret 没配好之前，安卓 job 会红，这是故意的。
- `.github/workflows/inject_android_signing.py` 在 `flutter create` 生成
  `android/` 后运行：解码 keystore 到 runner 临时目录（chmod 600）、
  用 `keytool` 验证密码和 alias 对得上、写 `android/key.properties`、
  把模板的 debug 签名改成固定 release 签名。模板锚点对不上时大声失败。
- 打完包用 `apksigner verify --print-certs` 打印签名证书 SHA-256 指纹到
  CI 日志；每版指纹必须一致，这就是覆盖安装的身份凭证。
- `release.yml` 不打包、不需要 secret；它只校验要发布的安卓 APK 存在且
  签名可验证，并打印指纹，校验不过不发布。

## 换固定签名的第一版：需卸载重装一次

手机上现装的是旧 debug 签名版，和固定签名版签名不同，系统不允许覆盖。
所以**第一版固定签名包要先卸载旧版再装，App 数据（设备码、设置、历史）
会清掉，装好后重新配一次**。从这一版往后，每版同签名、版本号递增，
直接覆盖安装、数据保留。TV 同理。

## 版本号递增规则

- 包名永远 `com.mydesk.mydesk`（CI 里 `flutter create --org com.mydesk
  --project-name mydesk` 参数不许改）。
- `pubspec.yaml` 的 `version: x.y.z+build`：对外版本号 `x.y.z` 按发布
  递增，`+build` 是安卓 versionCode，**只升不降、每版至少 +1**
  （现 0.2.18+24，下一版至少 0.2.19+25）。versionCode 不升或倒退，
  系统会判降级拒绝覆盖。
- iOS 的 buildVersion 与安卓 build 号同步递增（AltStore 源一起更新）。

## 排障

- CI 报 `Missing required GitHub Actions secret(s): ...`：按上面第 3 步
  补齐报出的 secret，名字必须一字不差。
- CI 报 `keystore verification failed`：`ANDROID_KEYSTORE_PASSWORD` 或
  `ANDROID_KEY_ALIAS` 与生成时不一致，或 base64 粘贴时多了空格/换行截断；
  重新编码整段粘贴。注意密码不要带换行。
- CI 报 anchor not found：Flutter 模板改了签名写法，改
  `inject_android_signing.py` 的锚点，不要绕过检查改回 debug 签名。
- 装机报「签名不一致/与已安装应用签名不同」：装的还是旧 debug 签名版，
  按上面卸载重装一次；若已是固定签名版还报这个，查 CI 日志里两版的
  SHA-256 指纹是否一致，不一致说明 secret 里的 keystore 被换过。
