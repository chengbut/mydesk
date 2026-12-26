# mydesk 界面平台规范（2026-12-26 老板定）

功能与布局参照 UU远程：设备卡列表、本机设备码+验证码、导航（设备/协助/文件/我的）、
设备详情五入口（远程控制/观看/文件/终端/端口映射）、远控全屏+悬浮工具栏；
三层混合连接状态如实显示（局域网/Tailscale直连、公网打洞、中继兜底+延迟/帧率）；
覆盖安装包名 `com.mydesk.mydesk` 不变。外观各端严格按官方规范，不做一套皮肤走天下：

| 端 | 规范 | 导航形态 |
|---|---|---|
| iOS | Apple HIG | 底部 Tab Bar 四项（SF Symbols 图标+文字） |
| Android | Material 3 | 底部 NavigationBar 四项（Material Symbols，选中药丸指示器） |
| Windows | Fluent / 微软商店规范 | 左侧 NavigationView（可折叠）+ 顶栏标题/搜索 |
| macOS | Apple HIG（macOS） | 左侧 Sidebar + Toolbar，窗口红绿灯不遮挡 |
| TV | Android TV Leanback | 左侧纵向导航+大卡片网格，遥控焦点白框+放大 |

## 共通令牌（各端取值不同，语义一致）
- 语义色只用系统色：主色（iOS/macOS 系统蓝、安卓动态取色种子蓝、Windows 系统强调色）、
  背景/次级背景/分组背景、标签/次级标签、分隔线、成功（在线绿）、警告、危险（断开红）。
  禁止自创渐变底、光晕、半透明玻璃卡冒充系统材质；材质只用系统提供的
  （iOS 毛玻璃 Tab Bar/导航栏、macOS Sidebar vibrancy、Windows Mica/Acrylic、安卓 tonal surface）。
- 深浅色跟随系统，禁止写死深色；两套都要验对比度（正文 ≥4.5:1，大字 ≥3:1）。
- 间距 4 的倍数：页边距 iOS 16/20、安卓 16、桌面 24、TV 48（过扫描安全区）；
  卡片内距 16，列表行高 iOS ≥44、安卓 ≥56（双行 72）、桌面 40–48、TV ≥72。
- 圆角：iOS 卡片 10–12（continuous）、安卓 M3 卡片 12/大卡 16–28、Windows 4–8、macOS 10、TV 12。
- 图标：iOS/macOS SF Symbols、安卓/TV Material Symbols、Windows Fluent Icons（Segoe Fluent）；
  同一功能各端用各端同义图标，禁止混用、禁止 emoji 当图标、禁止自绘异形图标。
- 动效：页面转场用系统默认（iOS 右滑推入、安卓 M3 共享轴/淡入、桌面淡入上浮）；
  时长 200–350ms，尊重「减弱动态效果」；悬浮工具栏显隐 200ms 淡入淡出。
- 无障碍：触控目标 iOS ≥44pt、安卓 ≥48dp、桌面点击 ≥32px 且行高足够、TV 焦点必达；
  支持系统字号缩放（Dynamic Type/字体缩放）不截断、VoiceOver/TalkBack 标签齐全、
  状态不只靠颜色（在线=绿点+文字）、焦点顺序与阅读顺序一致。

## 各端细则

### iOS（Apple HIG）
- 字体 SF Pro，字阶：大标题 34 Bold、标题 28/22、headline 17 Semibold、正文 17、次级 15、脚注 13、说明 12；
  导航栏大标题滚动收起，Tab Bar 毛玻璃+顶部分隔线。
- 列表用 inset grouped（圆角分组卡+组头组脚），行内 chevron 表示可进详情，开关 CupertinoSwitch，
  搜索 CupertinoSearchTextField 挂导航栏，弹窗 CupertinoAlertDialog / ActionSheet，
  按钮 filled/tinted/plain 三级，主按钮全宽圆角 12 高 50。
- 设备码用等宽数字（tabular figures）大字，验证码同理；复制反馈用系统触感+轻提示，不用 SnackBar。
- Flutter：`CupertinoApp` 或 MaterialApp 内按平台切 Cupertino 组件（CupertinoTabScaffold、
  CupertinoNavigationBar、CupertinoListSection、CupertinoButton、CupertinoSwitch、
  showCupertinoDialog/ModalPopup）；颜色用 CupertinoColors.system* 语义色与
  `CupertinoTheme`，深浅色自动。禁止 Material 的 FAB、抽屉、SnackBar 出现在 iOS。

### Android（Material 3）
- 字体 Roboto/系统默认，M3 字阶：headline 28/24、title 22/16/14、body 16/14、label 14/12/11；
  动态取色（Material You）优先，无则种子蓝生成色板，tonal elevation 分层不用重阴影。
- NavigationBar 四项+选中指示器，顶栏 TopAppBar（滚动变色），搜索 M3 SearchBar，
  卡片 Card（filled/elevated 二选一全 app 统一），按钮 Filled/Tonal/Outlined/Text 分级，
  开关 Switch，弹窗 AlertDialog，轻提示 Snackbar，FAB 只在确有主操作时用（协助页发起连接可用）。
- Flutter：MaterialApp + `useMaterial3: true` + ColorScheme.fromSeed/动态取色，
  NavigationBar、SearchBar、Card、Switch、AlertDialog 均为现成 M3 组件。

### Windows（Fluent / 商店规范）
- 字体 Segoe UI Variable，字阶：标题 28/20、正文 14、次级 12；窗口 Mica 背景，
  内容区卡片 8 圆角+1px 描边，强调色跟随系统，控件高 32、按钮圆角 4。
- 左 NavigationView（设备/协助/文件/我的+底部设置），顶栏放标题与搜索框，
  列表行悬停/选中高亮，右键菜单、键盘快捷键（Ctrl+F 搜索、Esc 返回）、
  弹窗 ContentDialog 居中、开关 ToggleSwitch、信息条 InfoBar 显示连接层状态。
- 商店上架要求：高 DPI 不糊、多窗口尺寸自适应（最小 500px 宽不断版）、
  深浅色与高对比度主题可用、无障碍 Narrator 标签齐全。
- Flutter：无官方 Fluent 组件库，二选一并全 app 统一——引入 fluent_ui 包（社区维护、
  需审版本）或用 Material 组件按上表令牌换肤（NavigationRail+自定义令牌）；
  决策前先审 fluent_ui 维护状态与包体积，不默认引入。

### macOS（Apple HIG macOS）
- 字体 SF Pro，字阶比 iOS 小一号：标题 22/17、正文 13、次级 12、说明 11；
  Sidebar 毛玻璃+选中圆角高亮，Toolbar 图标按钮+搜索框，列表行高 28–36。
- 弹窗 sheet 从窗口顶部滑下，开关小号，按钮 bordered/prominent 分级，
  菜单栏提供标准菜单（文件/编辑/显示/窗口/帮助）与快捷键，支持全屏与分屏。
- Flutter：与 iOS 共用 Cupertino 组件集，按 `Platform.isMacOS` 切 Sidebar 布局与小字阶；
  macos_ui 包同 fluent_ui 一样先审再定，不默认引入。

### TV（Leanback）
- 10 英尺界面：正文字号 ≥20sp、标题 ≥28sp，安全边距 48dp，卡片网格横向滚动行，
  焦点态白框描边+放大 1.05–1.1+阴影，焦点移动平滑滚动跟随，禁止触摸式小按钮。
- 左侧导航纵向四项，遥控上下左右+确认+返回全通，返回键层级明确（远控中先收工具栏再退出确认）。
- Flutter：现有 FocusTraversalGroup+ReadingOrderTraversalPolicy 保留，
  焦点样式统一封装 FocusableCard，`kIsTvBuild` 切字阶/间距令牌。

## Flutter 实现映射
- 平台判断：`defaultTargetPlatform`/`Platform.isIOS|isAndroid|isWindows|isMacOS` + `kIsTvBuild`；
  令牌层抽 `lib/ui/tokens.dart`（颜色/字阶/间距/圆角按平台返回），组件层抽
  `lib/ui/adaptive.dart`（AdaptiveScaffold/AdaptiveSwitch/AdaptiveDialog/AdaptiveSearchField
  内部按平台选 Cupertino/Material/桌面换肤），页面只写一份逻辑。
- 现有 main.dart 替换清单：深色液态玻璃主题（`_GlassBackground` 深蓝青渐变+光晕、
  `_GlassCard/_GlassButton/_GlassField`、写死 `_deep/_teal`、强制深色 ColorScheme）
  全部退役，换成语义色令牌+系统材质+跟随深浅色；顶部胶囊分栏换各端导航形态；
  SnackBar 在 iOS/macOS 换轻提示、Windows 换 InfoBar；`_kMinTouch=44` 保留并按端取值
  （iOS 44/安卓 48/TV 焦点区更大）。
- 连接状态条：三层路径标签+延迟+帧率，各端用次级标签色小字+状态点，
  中继兜底时如实标「中继」并给警告色，不冒充直连。
- 未开通功能（终端/端口映射/隐私屏/账号同步）入口如实标「未开通」禁用态，不做假入口。
- 每段改造先出各端预览图给老板确认再推；真机/模拟器截图逐端验，深浅色各一张。
