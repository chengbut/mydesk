import 'dart:async' show unawaited;
import 'dart:convert';
import 'dart:io' show File, Platform;
import 'dart:ui' as ui
    show Codec, Image, ImageByteFormat, ImageFilter, instantiateImageCodec;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
// material.dart 在新版 Flutter 标为 deprecated，material_ui 迁移单独评估，暂保留。
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'services/app_settings.dart';
import 'services/auto_update.dart';
import 'services/connection_history.dart';
import 'services/device_identity.dart';
import 'services/diary_log.dart';
import 'services/peer_session.dart';
import 'services/quality_settings.dart';
import 'services/signaling.dart';
import 'services/trusted_devices.dart';
import 'services/update_check.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await DiaryLog.instance.init(kAppVersion);
  FlutterError.onError = (d) {
    DiaryLog.instance.add('Flutter错误 ${d.exception}');
    DiaryLog.instance.autoUpload('Flutter错误');
  };
  runApp(const MyDeskApp());
}

/// TV 版构建标记：CI android-tv job 以 --dart-define=TV=true 构建。
const kIsTvBuild = bool.fromEnvironment('TV');

/// 与 pubspec.yaml version 同步，每版递增；五端统一版本号，TV 版不加后缀。
const kAppVersion = '0.2.18';

/// 宽屏（TV/大屏）判定：>900dp 或 TV 版构建时放大字号与间距，
/// 遥控焦点在大屏上更易看清。
bool _isWide(BuildContext context) =>
    kIsTvBuild || MediaQuery.sizeOf(context).width > 900;

/// iOS 规范最小触控目标 44pt：所有可点控件高度/宽度不低于此值。
const double _kMinTouch = 44;

/// 对话框按钮统一 ≥44pt 高、字号 16，避免点不准。
final ButtonStyle _dialogButtonStyle = TextButton.styleFrom(
  minimumSize: const Size(72, _kMinTouch),
  padding: const EdgeInsets.symmetric(horizontal: 16),
  textStyle: const TextStyle(fontSize: 16),
);
final ButtonStyle _dialogFilledStyle = FilledButton.styleFrom(
  minimumSize: const Size(72, _kMinTouch),
  padding: const EdgeInsets.symmetric(horizontal: 16),
  textStyle: const TextStyle(fontSize: 16),
);

/// 真实反馈：短提示（复制成功/发送失败/模式说明等），不静默。
void _toast(BuildContext context, String message) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 3)),
    );
}

const _teal = Color(0xFF2DD4BF);
const _blue = Color(0xFF2563EB);
const _deep = Color(0xFF06121F);

class MyDeskApp extends StatelessWidget {
  const MyDeskApp({super.key});


  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'mydesk',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: _teal,
          brightness: Brightness.dark,
        ),
        scaffoldBackgroundColor: _deep,
        focusColor: _teal.withValues(alpha: 0.35),
        useMaterial3: true,
      ),
      // 遥控方向键/键盘按阅读顺序在可聚焦控件间移动。
      builder: (context, child) => FocusTraversalGroup(
        policy: ReadingOrderTraversalPolicy(),
        child: child ?? const SizedBox.shrink(),
      ),
      home: const HomePage(),
    );
  }
}

/// 深蓝青渐变 + 光晕，液态玻璃的底。
class _GlassBackground extends StatelessWidget {
  const _GlassBackground({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        const Positioned.fill(
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  Color(0xFF0A1E3C),
                  Color(0xFF06283D),
                  Color(0xFF04332F),
                  _deep,
                ],
                stops: [0, 0.38, 0.72, 1],
              ),
            ),
          ),
        ),
        const _Orb(
          top: -120,
          left: -80,
          size: 320,
          color: Color(0x552563EB),
        ),
        const _Orb(
          top: 180,
          right: -140,
          size: 360,
          color: Color(0x442DD4BF),
        ),
        const _Orb(
          bottom: -160,
          left: 40,
          size: 300,
          color: Color(0x3314B8A6),
        ),
        child,
      ],
    );
  }
}

class _Orb extends StatelessWidget {
  const _Orb({
    this.top,
    this.left,
    this.right,
    this.bottom,
    required this.size,
    required this.color,
  });

  final double? top;
  final double? left;
  final double? right;
  final double? bottom;
  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Positioned(
      top: top,
      left: left,
      right: right,
      bottom: bottom,
      child: IgnorePointer(
        child: Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: RadialGradient(
              colors: [color, color.withValues(alpha: 0)],
            ),
          ),
        ),
      ),
    );
  }
}

/// 半透明毛玻璃卡片：模糊 + 高光描边 + 柔和阴影。
class _GlassCard extends StatelessWidget {
  const _GlassCard({
    required this.child,
    this.padding = const EdgeInsets.all(24),
    this.radius = 28,
  });

  final Widget child;
  final EdgeInsets padding;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final borderRadius = BorderRadius.circular(radius);
    return Container(
      decoration: BoxDecoration(
        borderRadius: borderRadius,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.35),
            blurRadius: 32,
            offset: const Offset(0, 16),
          ),
          BoxShadow(
            color: _teal.withValues(alpha: 0.10),
            blurRadius: 48,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: borderRadius,
        child: BackdropFilter(
          filter: ui.ImageFilter.blur(sigmaX: 22, sigmaY: 22),
          child: Container(
            padding: padding,
            decoration: BoxDecoration(
              borderRadius: borderRadius,
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  Colors.white.withValues(alpha: 0.16),
                  Colors.white.withValues(alpha: 0.06),
                  _teal.withValues(alpha: 0.05),
                ],
              ),
              border: Border.all(
                color: Colors.white.withValues(alpha: 0.28),
                width: 1.2,
              ),
            ),
            child: child,
          ),
        ),
      ),
    );
  }
}

/// 玻璃按钮：遥控/键盘焦点时描边加粗变青、阴影加强，TV 大屏上一眼可见。
class _GlassButton extends StatefulWidget {
  const _GlassButton({
    required this.label,
    required this.icon,
    required this.onPressed,
    this.primary = false,
    this.autofocus = false,
  });

  final String label;
  final IconData icon;
  final VoidCallback? onPressed;
  final bool primary;
  final bool autofocus;

  @override
  State<_GlassButton> createState() => _GlassButtonState();
}

class _GlassButtonState extends State<_GlassButton> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final wide = _isWide(context);
    final radius = BorderRadius.circular(18);
    return Container(
      decoration: BoxDecoration(
        borderRadius: radius,
        gradient: widget.primary
            ? const LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [Color(0xFF2DD4BF), Color(0xFF0EA5E9), _blue],
              )
            : LinearGradient(
                colors: [
                  Colors.white.withValues(alpha: 0.14),
                  Colors.white.withValues(alpha: 0.05),
                ],
              ),
        border: Border.all(
          color: _focused
              ? _teal
              : Colors.white.withValues(alpha: widget.primary ? 0.45 : 0.25),
          width: _focused ? 2.4 : 1,
        ),
        boxShadow: _focused || widget.primary
            ? [
                BoxShadow(
                  color: _teal.withValues(alpha: _focused ? 0.55 : 0.35),
                  blurRadius: _focused ? 32 : 24,
                  offset: const Offset(0, 10),
                ),
              ]
            : null,
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: widget.onPressed,
          autofocus: widget.autofocus,
          canRequestFocus: widget.onPressed != null,
          focusColor: _teal.withValues(alpha: 0.30),
          hoverColor: _teal.withValues(alpha: 0.18),
          onFocusChange: (focused) => setState(() => _focused = focused),
          borderRadius: radius,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: _kMinTouch),
            child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: wide ? 24 : 16,
              vertical: wide ? 16 : 11,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(widget.icon, size: wide ? 24 : 20, color: Colors.white),
                SizedBox(width: wide ? 10 : 8),
                Text(
                  widget.label,
                  maxLines: 1,
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: wide ? 19 : 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
            ),
          ),
        ),
      ),
    );
  }
}

class _GlassField extends StatelessWidget {
  const _GlassField({
    required this.controller,
    required this.label,
    required this.icon,
    this.hint,
    this.helper,
    this.obscure = false,
    this.keyboardType,
    this.onSubmitted,
  });

  final TextEditingController controller;
  final String label;
  final IconData icon;
  final String? hint;
  final String? helper;
  final bool obscure;
  final TextInputType? keyboardType;
  final ValueChanged<String>? onSubmitted;

  @override
  Widget build(BuildContext context) {
    final wide = _isWide(context);
    final radius = BorderRadius.circular(18);
    OutlineInputBorder border(Color color, [double width = 1]) {
      return OutlineInputBorder(
        borderRadius: radius,
        borderSide: BorderSide(color: color, width: width),
      );
    }

    return TextField(
      controller: controller,
      obscureText: obscure,
      keyboardType: keyboardType,
      onSubmitted: onSubmitted,
      style: TextStyle(color: Colors.white, fontSize: wide ? 19 : 16),
      cursorColor: _teal,
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        helperText: helper,
        helperStyle: TextStyle(color: Colors.white.withValues(alpha: 0.55)),
        labelStyle: TextStyle(color: Colors.white.withValues(alpha: 0.75)),
        hintStyle: TextStyle(color: Colors.white.withValues(alpha: 0.35)),
        prefixIcon: Icon(icon, color: _teal.withValues(alpha: 0.9)),
        filled: true,
        fillColor: Colors.white.withValues(alpha: 0.08),
        contentPadding: EdgeInsets.symmetric(
          horizontal: wide ? 22 : 18,
          vertical: wide ? 22 : 18,
        ),
        border: border(Colors.white.withValues(alpha: 0.18)),
        enabledBorder: border(Colors.white.withValues(alpha: 0.18)),
        focusedBorder: border(_teal.withValues(alpha: 0.85), 1.6),
      ),
    );
  }
}

class _StatusPill extends StatelessWidget {
  const _StatusPill({required this.text, this.dotColor = _teal});

  final String text;
  final Color dotColor;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: _GlassCard(
        radius: 999,
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 9,
              height: 9,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: dotColor,
                boxShadow: [
                  BoxShadow(color: dotColor, blurRadius: 10, spreadRadius: 1),
                ],
              ),
            ),
            const SizedBox(width: 10),
            Flexible(
              child: Text(
                text,
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.88),
                  fontSize: _isWide(context) ? 17 : 14,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 已保存设备（UU 远程式设备列表）：一键连接用，密码只存本机。
class _SavedDevice {
  const _SavedDevice(
      {required this.id, required this.password, this.name = ''});

  final String id;
  final String password;
  final String name;

  String get displayName => name.isNotEmpty ? name : '设备 $formattedId';
  String get formattedId => id.length == 9
      ? '${id.substring(0, 3)} ${id.substring(3, 6)} ${id.substring(6)}'
      : id;

  String encode() => jsonEncode({'id': id, 'password': password, 'name': name});

  static _SavedDevice? decode(String raw) {
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final id = '${map['id'] ?? ''}';
      if (id.isEmpty) return null;
      return _SavedDevice(
        id: id,
        password: '${map['password'] ?? ''}',
        name: '${map['name'] ?? ''}',
      );
    } catch (_) {
      return null;
    }
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  DeviceIdentity? _identity;
  PeerSession? _session;
  AppSettings? _settings;
  final _remoteIdController = TextEditingController();
  final _remotePasswordController = TextEditingController();
  final _signalingController =
      TextEditingController(text: AppSettings.defaultSignalingUrls);
  final _turnUrlController = TextEditingController();
  final _turnUserController = TextEditingController();
  final _turnCredController = TextEditingController();
  final _deviceSearchController = TextEditingController();
  List<ConnectionHistoryEntry> _history = const [];
  final Map<String, bool> _presence = {};
  UpdateInfo? _updateInfo;
  String? _updateStatus;
  String? _onlineError;
  bool _diaryEnabled = false;
  String _diaryStatus = '';
  final _diaryRepoController =
      TextEditingController(text: DiaryLog.defaultRepo);
  final _diaryTokenController = TextEditingController();
  QualityPreset _qualityPreset = QualitySettings.defaultPreset;
  List<_SavedDevice> _savedDevices = const [];

  /// 首页分栏：0 设备 / 1 连接 / 2 设置，不再一页长列表全堆。
  int _homeTab = 0;

  bool get _isIOS => !kIsWeb && Platform.isIOS;

  @override
  void initState() {
    super.initState();
    _deviceSearchController.addListener(() {
      if (mounted) setState(() {});
    });
    _bootstrap();
  }

  Future<void> _bootstrap() async {
    final identity = await DeviceIdentity.load();
    final qualityPreset = await QualitySettings.load();
    final settings = await AppSettings.load();
    final diary = await DiaryLog.instance.settings();
    _diaryEnabled = diary.enabled;
    final prefs = await SharedPreferences.getInstance();
    _savedDevices = (prefs.getStringList('saved_devices') ?? const [])
        .map(_SavedDevice.decode)
        .whereType<_SavedDevice>()
        .toList();
    _diaryRepoController.text = diary.repo;
    _diaryTokenController.text = diary.token;
    _signalingController.text = settings.signalingUrls;
    _turnUrlController.text = settings.turnUrl;
    _turnUserController.text = settings.turnUsername;
    _turnCredController.text = settings.turnCredential;
    _history = await ConnectionHistory.load();
    if (!mounted) return;
    setState(() {
      _identity = identity;
      _qualityPreset = qualityPreset;
      _settings = settings;
    });
    // 更新检查：Windows 真自动更新（自动下载+替换+重启），
    // 其他平台只提示（iOS 引导 SideStore 源更新），失败静默。
    WindowsAutoUpdater.start(kAppVersion, onStatus: (status) {
      if (mounted) setState(() => _updateStatus = status);
    });
    unawaited(UpdateChecker.check(kAppVersion).then((info) {
      if (mounted && info != null) setState(() => _updateInfo = info);
    }));
    // 启动即注册上线等待被连，不用先手动点连接。
    // 信令 connect 失败不抛错、后台自动重连，真实状态看状态 pill，
    // 这里的 catch 只兜初始化本身的异常。
    try {
      await _ensureSession();
    } catch (e) {
      if (!mounted) return;
      setState(() => _onlineError = '初始化失败：$e');
    }
  }

  Future<void> _selectQuality(QualityPreset preset) async {
    setState(() => _qualityPreset = preset);
    final session = _session;
    if (session != null) {
      await session.setQualityPreset(preset);
    } else {
      await QualitySettings.save(preset);
    }
  }

  /// 被控端连接确认弹窗（非无人值守时每次问）。
  Future<bool> _askConsent(String remoteId) async {
    if (!mounted) return false;
    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: const Text('有人请求控制本机'),
        content: Text('设备 $remoteId 请求连接并控制本机。\n只接受你认识的人。'),
        actions: [
          TextButton(
            style: _dialogButtonStyle,
            onPressed: () => Navigator.pop(context, false),
            child: const Text('拒绝'),
          ),
          FilledButton(
            style: _dialogFilledStyle,
            onPressed: () => Navigator.pop(context, true),
            child: const Text('接受'),
          ),
        ],
      ),
    );
    return ok ?? false;
  }

  /// 收到文件前的确认弹窗。
  Future<bool> _askFileAccept(String name, int size) async {
    if (!mounted) return false;
    final mb = (size / 1024 / 1024).toStringAsFixed(1);
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('对方要发送文件'),
        content: Text('$name（$mb MB）\n接收后保存到下载/文档目录的 mydesk 文件夹。'),
        actions: [
          TextButton(
            style: _dialogButtonStyle,
            onPressed: () => Navigator.pop(context, false),
            child: const Text('拒绝'),
          ),
          FilledButton(
            style: _dialogFilledStyle,
            onPressed: () => Navigator.pop(context, true),
            child: const Text('接收'),
          ),
        ],
      ),
    );
    return ok ?? false;
  }

  Future<void> _saveSettings() async {
    final settings = _settings;
    if (settings == null) return;
    settings.signalingUrls = _signalingController.text.trim();
    settings.turnUrl = _turnUrlController.text.trim();
    settings.turnUsername = _turnUserController.text.trim();
    settings.turnCredential = _turnCredController.text;
    await settings.save();
    if (mounted) setState(() {});
  }

  Future<PeerSession> _ensureSession() async {
    if (_session != null) return _session!;
    final settings = _settings ?? await AppSettings.load();
    _settings = settings;
    final identity = _identity!;
    final session = PeerSession(
      identity: identity,
      signaling: WebSocketSignaling(
        _signalingController.text.trim(),
        authClaim: () => identity.signalingClaim,
        authProof: identity.signalingProof,
      ),
      turnUrl: settings.turnUrl,
      turnUsername: settings.turnUsername,
      turnCredential: settings.turnCredential,
      unattendedAccess: settings.unattended,
      allowControl: settings.allowControl,
      allowFiles: settings.allowFiles,
      audioEnabled: settings.audioEnabled,
      adaptiveBitrate: settings.adaptiveBitrate,
      onConsentRequest: _askConsent,
      onFileAcceptRequest: _askFileAccept,
    );
    session.clipboardEnabled = settings.allowClipboard;
    session.onPresenceChanged = (deviceId, online) {
      if (mounted) setState(() => _presence[deviceId] = online);
    };
    await session.init();
    if (mounted) {
      setState(() {
        _session = session;
        _onlineError = null;
      });
    } else {
      _session = session;
    }
    return session;
  }

  Future<void> _setPassword() async {
    final controller = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.45),
      builder: (context) => Dialog(
        backgroundColor: Colors.transparent,
        elevation: 0,
        child: _GlassCard(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                '设置连接密码',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 20,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 18),
              _GlassField(
                controller: controller,
                label: '连接密码',
                hint: '别人连接本机时要输入的密码',
                icon: Icons.lock_outline,
                obscure: true,
              ),
              const SizedBox(height: 20),
              Row(
                children: [
                  Expanded(
                    child: _GlassButton(
                      label: '取消',
                      icon: Icons.close,
                      onPressed: () => Navigator.pop(context, false),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: _GlassButton(
                      label: '保存',
                      icon: Icons.check,
                      primary: true,
                      onPressed: () => Navigator.pop(context, true),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
    if (ok == true && controller.text.isNotEmpty) {
      if (controller.text.length < 6) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('密码至少 6 位，太短容易被猜中')),
          );
        }
        return;
      }
      await _identity!.setPassword(controller.text);
      setState(() {});
    }
  }

  Future<void> _persistSavedDevices() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
      'saved_devices',
      _savedDevices.map((d) => d.encode()).toList(),
    );
  }

  Future<void> _saveDevice(String id, String password) async {
    if (id.isEmpty) return;
    final next = [
      _SavedDevice(id: id, password: password),
      ..._savedDevices.where((d) => d.id != id),
    ];
    if (mounted) setState(() => _savedDevices = next);
    await _persistSavedDevices();
  }

  Future<void> _renameDevice(_SavedDevice device) async {
    final controller = TextEditingController(text: device.name);
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('给设备改名'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(hintText: '比如：家里台式机'),
        ),
        actions: [
          TextButton(
            style: _dialogButtonStyle,
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: _dialogFilledStyle,
            onPressed: () => Navigator.pop(context, true),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    setState(() {
      _savedDevices = _savedDevices
          .map(
            (d) => d.id == device.id
                ? _SavedDevice(
                    id: d.id,
                    password: d.password,
                    name: controller.text.trim(),
                  )
                : d,
          )
          .toList();
    });
    await _persistSavedDevices();
  }

  Future<void> _removeDevice(_SavedDevice device) async {
    setState(
      () => _savedDevices =
          _savedDevices.where((d) => d.id != device.id).toList(),
    );
    await _persistSavedDevices();
  }

  Future<void> _connectSaved(_SavedDevice device, {String? openPanel}) async {
    _remoteIdController.text = device.id;
    _remotePasswordController.text = device.password;
    await _connect(openPanel: openPanel);
  }

  Future<void> _connect({bool viewOnly = false, String? openPanel}) async {
    final session = await _ensureSession();
    session.viewOnly = viewOnly;
    await session.connectTo(
      _remoteIdController.text.trim(),
      _remotePasswordController.text,
    );
    if (!mounted) return;
    // 信令未连时 connectTo 不发起连接并说明原因，留在首页看状态，
    // 不进远程页对着黑屏等。
    if (session.signalingState != SignalingConnectionState.connected) {
      setState(() {});
      return;
    }
    await _saveDevice(
      _remoteIdController.text.trim(),
      _remotePasswordController.text,
    );
    if (!mounted) return;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => RemotePage(session: session, initialPanel: openPanel),
      ),
    );
  }


  /// 参考 App 设备页：返回圆钮+在线徽标+设备名，桌面预览大卡片，
  /// 卡片下四宫格（文件传输/观看模式/聊天/更多，均真接通）。
  Widget _buildDevicePreviewCard(_SavedDevice device) {
    final online = _presence[device.id] == true;
    Widget gridItem(IconData icon, String label, VoidCallback onTap) {
      return Expanded(
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, color: Colors.white, size: 26),
                const SizedBox(height: 6),
                Text(
                  label,
                  style: const TextStyle(color: Colors.white, fontSize: 13),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return _GlassCard(
      radius: 24,
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              // 原「返回」钮实际不返回（只查在线）——改名为刷新在线状态，名实相符。
              Container(
                width: _kMinTouch,
                height: _kMinTouch,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: Colors.white.withValues(alpha: 0.14),
                ),
                child: IconButton(
                  tooltip: '刷新在线状态',
                  constraints: const BoxConstraints(
                    minWidth: _kMinTouch,
                    minHeight: _kMinTouch,
                  ),
                  padding: EdgeInsets.zero,
                  icon: const Icon(
                    Icons.refresh_rounded,
                    color: Colors.white,
                    size: 20,
                  ),
                  onPressed: () async {
                    final s = await _ensureSession();
                    s.queryPresence(device.id);
                    if (mounted) _toast(context, '已查询在线状态，稍等片刻看徽标');
                  },
                ),
              ),
              const SizedBox(width: 12),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                decoration: BoxDecoration(
                  color: Colors.black54,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: online ? Colors.greenAccent : Colors.grey,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      online ? '在线' : '状态未知',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
              const Spacer(),
              IconButton(
                tooltip: '改名',
                constraints: const BoxConstraints(
                  minWidth: _kMinTouch,
                  minHeight: _kMinTouch,
                ),
                icon: const Icon(Icons.more_vert_rounded, color: Colors.white),
                onPressed: () => _renameDevice(device),
              ),
            ],
          ),
          const SizedBox(height: 10),
          // 设备名独占整行完整显示，不再被徽标/按钮挤成省略号。
          Text(
            device.displayName,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 22,
              fontWeight: FontWeight.bold,
            ),
          ),
          Text(
            device.formattedId,
            style: TextStyle(
              color: Colors.white.withValues(alpha: 0.6),
              fontSize: 14,
            ),
          ),
          const SizedBox(height: 14),
          InkWell(
            onTap: () => _connectSaved(device),
            borderRadius: BorderRadius.circular(20),
            child: Container(
              height: 190,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(20),
                gradient: const LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Color(0xFF1B6FA8), Color(0xFF0B3D5C)],
                ),
              ),
              child: const Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.desktop_windows_rounded,
                      color: Colors.white70,
                      size: 44,
                    ),
                    SizedBox(height: 10),
                    Text(
                      '进入桌面 >',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 18,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          Row(
            children: [
              gridItem(
                Icons.folder_copy_rounded,
                '文件传输',
                () => _connectSaved(device, openPanel: 'file'),
              ),
              gridItem(
                Icons.play_circle_outline_rounded,
                '观看模式',
                () async {
                  _remoteIdController.text = device.id;
                  _remotePasswordController.text = device.password;
                  await _connect(viewOnly: true);
                },
              ),
              gridItem(
                Icons.chat_bubble_outline_rounded,
                '聊天',
                () => _connectSaved(device, openPanel: 'chat'),
              ),
              gridItem(
                Icons.apps_rounded,
                '更多',
                () => _showHomeMoreTools(device),
              ),
            ],
          ),
        ],
      ),
    );
  }

  void _showHomeMoreTools(_SavedDevice device) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF1C2422),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (sheetContext) {
        Widget row(IconData icon, String label, VoidCallback onTap) {
          return InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
              child: Row(
                children: [
                  Icon(icon, color: Colors.white70, size: 24),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Text(
                      label,
                      style: const TextStyle(color: Colors.white, fontSize: 16),
                    ),
                  ),
                  const Icon(
                    Icons.chevron_right_rounded,
                    color: Colors.white38,
                  ),
                ],
              ),
            ),
          );
        }

        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text(
                  '更多工具',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 12),
                Container(
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Column(
                    children: [
                      row(Icons.folder_copy_rounded, '文件传输', () {
                        Navigator.pop(sheetContext);
                        _connectSaved(device, openPanel: 'file');
                      }),
                      const Divider(color: Colors.white12, height: 1),
                      row(Icons.chat_bubble_outline_rounded, '聊天', () {
                        Navigator.pop(sheetContext);
                        _connectSaved(device, openPanel: 'chat');
                      }),
                      const Divider(color: Colors.white12, height: 1),
                      row(Icons.play_circle_outline_rounded, '观看模式', () {
                        Navigator.pop(sheetContext);
                        _remoteIdController.text = device.id;
                        _remotePasswordController.text = device.password;
                        _connect(viewOnly: true);
                      }),
                      const Divider(color: Colors.white12, height: 1),
                      row(Icons.keyboard_rounded, '键盘', () {
                        Navigator.pop(sheetContext);
                        _connectSaved(device, openPanel: 'keyboard');
                      }),
                      const Divider(color: Colors.white12, height: 1),
                      row(Icons.edit_outlined, '改名', () {
                        Navigator.pop(sheetContext);
                        _renameDevice(device);
                      }),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }


  @override
  Widget build(BuildContext context) {
    final identity = _identity;
    final wide = _isWide(context);
    final cardGap = wide ? 28.0 : 20.0;
    return Scaffold(
      body: _GlassBackground(
        child: SafeArea(
          child: identity == null
              ? const Center(
                  child: CircularProgressIndicator(color: _teal),
                )
              : Center(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: wide ? 860 : 580),
                    child: ListView(
                      padding: EdgeInsets.fromLTRB(
                        wide ? 40 : 20,
                        wide ? 36 : 24,
                        wide ? 40 : 20,
                        wide ? 44 : 32,
                      ),
                      children: [
                        Row(
                          children: [
                            Container(
                              width: 54,
                              height: 54,
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(18),
                                gradient: const LinearGradient(
                                  begin: Alignment.topLeft,
                                  end: Alignment.bottomRight,
                                  colors: [_teal, _blue],
                                ),
                                border: Border.all(
                                  color: Colors.white.withValues(alpha: 0.45),
                                ),
                                boxShadow: [
                                  BoxShadow(
                                    color: _teal.withValues(alpha: 0.35),
                                    blurRadius: 24,
                                    offset: const Offset(0, 10),
                                  ),
                                ],
                              ),
                              child: const Icon(
                                Icons.monitor_rounded,
                                color: Colors.white,
                                size: 30,
                              ),
                            ),
                            const SizedBox(width: 16),
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'mydesk',
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontSize: wide ? 38 : 30,
                                    fontWeight: FontWeight.bold,
                                    letterSpacing: 0.5,
                                  ),
                                ),
                                Text(
                                  'P2P 远程观看与操作 · v$kAppVersion',
                                  style: TextStyle(
                                    color: Colors.white.withValues(alpha: 0.65),
                                    fontSize: wide ? 17 : 14,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                        const SizedBox(height: 20),
                        // 分栏：设备 / 连接 / 设置，各看各的，不再一页长列表。
                        Container(
                          padding: const EdgeInsets.all(4),
                          decoration: BoxDecoration(
                            color: Colors.white.withValues(alpha: 0.10),
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(
                              color: Colors.white.withValues(alpha: 0.22),
                            ),
                          ),
                          child: Row(
                            children: [
                              for (final (index, label, icon) in const [
                                (0, '设备', Icons.devices_rounded),
                                (1, '连接', Icons.link_rounded),
                                (2, '设置', Icons.tune_rounded),
                              ])
                                Expanded(
                                  child: InkWell(
                                    onTap: () =>
                                        setState(() => _homeTab = index),
                                    borderRadius: BorderRadius.circular(12),
                                    child: Container(
                                      height: _kMinTouch,
                                      alignment: Alignment.center,
                                      decoration: BoxDecoration(
                                        color: _homeTab == index
                                            ? _teal.withValues(alpha: 0.35)
                                            : Colors.transparent,
                                        borderRadius:
                                            BorderRadius.circular(12),
                                      ),
                                      child: Row(
                                        mainAxisAlignment:
                                            MainAxisAlignment.center,
                                        children: [
                                          Icon(icon,
                                              size: 20, color: Colors.white),
                                          const SizedBox(width: 6),
                                          Text(
                                            label,
                                            style: TextStyle(
                                              color: Colors.white,
                                              fontSize: 16,
                                              fontWeight: _homeTab == index
                                                  ? FontWeight.bold
                                                  : FontWeight.w500,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 20),
                        if (_homeTab == 0)
                        _GlassCard(
                          child: Column(
                            children: [
                              Text(
                                '本机设备号',
                                style: TextStyle(
                                  color: Colors.white.withValues(alpha: 0.70),
                                  letterSpacing: 2,
                                ),
                              ),
                              const SizedBox(height: 10),
                              SelectableText(
                                identity.formattedId,
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: wide ? 58 : 46,
                                  fontWeight: FontWeight.bold,
                                  letterSpacing: 2,
                                  shadows: const [
                                    Shadow(
                                      color: Color(0x662DD4BF),
                                      blurRadius: 24,
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(height: 18),
                              Wrap(
                                alignment: WrapAlignment.center,
                                spacing: 12,
                                runSpacing: 12,
                                children: [
                                  _GlassButton(
                                    label: '复制设备号',
                                    autofocus: wide,
                                    icon: Icons.copy_rounded,
                                    onPressed: () async {
                                      await Clipboard.setData(
                                        ClipboardData(text: identity.deviceId),
                                      );
                                      if (context.mounted) {
                                        _toast(context, '设备号已复制');
                                      }
                                    },
                                  ),
                                  _GlassButton(
                                    label:
                                        identity.hasPassword ? '修改密码' : '设置密码',
                                    icon: Icons.lock_outline,
                                    onPressed: _setPassword,
                                  ),
                                ],
                              ),
                              const SizedBox(height: 14),
                              Text(
                                identity.hasPassword
                                    ? '已设置连接密码'
                                    : '未设置密码，别人暂时连不进来',
                                style: TextStyle(
                                  color: identity.hasPassword
                                      ? _teal.withValues(alpha: 0.95)
                                      : Colors.white.withValues(alpha: 0.60),
                                ),
                              ),
                            ],
                          ),
                        ),
                        SizedBox(height: cardGap),
                        if (_homeTab == 0)
                        _GlassCard(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              const Row(
                                children: [
                                  Icon(Icons.devices_rounded, color: _teal),
                                  SizedBox(width: 10),
                                  Text(
                                    '我的设备',
                                    style: TextStyle(
                                      color: Colors.white,
                                      fontSize: 19,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 14),
                              _GlassField(
                                controller: _deviceSearchController,
                                label: '搜索设备',
                                icon: Icons.search_rounded,
                                onSubmitted: (_) => setState(() {}),
                              ),
                              const SizedBox(height: 8),
                              Align(
                                alignment: Alignment.centerRight,
                                child: _GlassButton(
                                  label: '刷新在线状态',
                                  icon: Icons.refresh_rounded,
                                  onPressed: () async {
                                    final s = await _ensureSession();
                                    for (final d in _savedDevices) {
                                      s.queryPresence(d.id);
                                    }
                                    if (context.mounted) {
                                      _toast(
                                        context,
                                        _savedDevices.isEmpty
                                            ? '暂无已保存设备'
                                            : '已查询在线状态，稍等片刻看状态点',
                                      );
                                    }
                                  },
                                ),
                              ),
                              const SizedBox(height: 6),
                              _DeviceRow(
                                name: '本机',
                                subtitle: identity.formattedId,
                                dotColor: _session == null
                                    ? Colors.grey
                                    : switch (_session!.signalingState) {
                                        SignalingConnectionState.connected =>
                                          _teal,
                                        SignalingConnectionState.reconnecting =>
                                          Colors.amber,
                                        SignalingConnectionState.disconnected =>
                                          Colors.redAccent,
                                      },
                                statusText: _session == null
                                    ? '启动中'
                                    : _session!.signalingStatusText,
                              ),
                              if (_savedDevices.isEmpty)
                                Padding(
                                  padding: const EdgeInsets.only(top: 12),
                                  child: Text(
                                    '连接过的设备会出现在这里，下次一键连接。',
                                    style: TextStyle(
                                      color:
                                          Colors.white.withValues(alpha: 0.6),
                                    ),
                                  ),
                                )
                              else
                                for (final device in _savedDevices.where(
                                  (d) =>
                                      _deviceSearchController.text.isEmpty ||
                                      d.displayName.contains(
                                        _deviceSearchController.text,
                                      ) ||
                                      d.id.contains(
                                        _deviceSearchController.text
                                            .replaceAll(' ', ''),
                                      ),
                                )) ...[
                                  const Divider(color: Colors.white24),
                                  _DeviceRow(
                                    name: device.displayName,
                                    subtitle: device.formattedId,
                                    dotColor: _presence[device.id] == true
                                        ? _teal
                                        : Colors.grey,
                                    statusText: _presence[device.id] == true
                                        ? '在线'
                                        : '状态未知，点刷新检测',
                                    onConnect: () => _connectSaved(device),
                                    onRemove: () => _removeDevice(device),
                                    onRename: () => _renameDevice(device),
                                  ),
                                ],
                            ],
                          ),
                        ),
                        if (_homeTab == 0 && _savedDevices.isNotEmpty) ...[
                          SizedBox(height: cardGap),
                          _buildDevicePreviewCard(_savedDevices.first),
                        ],
                        SizedBox(height: cardGap),
                        if (_homeTab == 1)
                        _GlassCard(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              const Row(
                                children: [
                                  Icon(Icons.link_rounded, color: _teal),
                                  SizedBox(width: 10),
                                  Text(
                                    '连接其他设备',
                                    style: TextStyle(
                                      color: Colors.white,
                                      fontSize: 19,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ],
                              ),
                              SizedBox(height: cardGap),
                              _GlassField(
                                controller: _remoteIdController,
                                label: '对方设备号',
                                hint: '9 位数字',
                                icon: Icons.numbers_rounded,
                                keyboardType: TextInputType.number,
                              ),
                              const SizedBox(height: 14),
                              _GlassField(
                                controller: _remotePasswordController,
                                label: '连接密码',
                                icon: Icons.lock_outline,
                                obscure: true,
                              ),
                              const SizedBox(height: 14),
                              _GlassField(
                                controller: _signalingController,
                                label: '信令服务器（高级）',
                                helper: '默认先走 Tailscale（换网络不影响），再回退局域网',
                                icon: Icons.hub_outlined,
                              ),
                              SizedBox(height: cardGap),
                              SizedBox(
                                height: 56,
                                child: _GlassButton(
                                  label: '连接',
                                  icon: Icons.link_rounded,
                                  primary: true,
                                  onPressed: _connect,
                                ),
                              ),
                            ],
                          ),
                        ),
                        SizedBox(height: cardGap),
                        if (_homeTab == 2)
                        _GlassCard(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              const Row(
                                children: [
                                  Icon(Icons.tune_rounded, color: _teal),
                                  SizedBox(width: 10),
                                  Text(
                                    '设置',
                                    style: TextStyle(
                                      color: Colors.white,
                                      fontSize: 19,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 16),
                              Text(
                                '画质（本机被连接共享时生效，切换即时保存）',
                                style: TextStyle(
                                  color: Colors.white.withValues(alpha: 0.75),
                                ),
                              ),
                              const SizedBox(height: 10),
                              Wrap(
                                spacing: 10,
                                runSpacing: 10,
                                children: [
                                  for (final preset in QualityPreset.values)
                                    ChoiceChip(
                                      // 触控高度 ≥44：加大内边距，不再点不准。
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                        vertical: 12,
                                      ),
                                      labelPadding:
                                          const EdgeInsets.symmetric(
                                        horizontal: 4,
                                      ),
                                      label: Text(
                                        '${preset.label} '
                                        '${preset.width}×${preset.height}',
                                      ),
                                      selected: _qualityPreset == preset,
                                      onSelected: (_) => _selectQuality(preset),
                                      selectedColor:
                                          _teal.withValues(alpha: 0.35),
                                      backgroundColor:
                                          Colors.white.withValues(alpha: 0.08),
                                      labelStyle: const TextStyle(
                                        color: Colors.white,
                                      ),
                                      side: BorderSide(
                                        color: Colors.white
                                            .withValues(alpha: 0.25),
                                      ),
                                      showCheckmark: false,
                                    ),
                                ],
                              ),
                              const SizedBox(height: 8),
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      '同步剪贴板（即时生效，连接校验通过后同步）',
                                      style: TextStyle(
                                        color: Colors.white
                                            .withValues(alpha: 0.85),
                                      ),
                                    ),
                                  ),
                                  if (_session != null)
                                    AnimatedBuilder(
                                      animation: _session!,
                                      builder: (_, __) => Switch(
                                        value: _session!.clipboardEnabled,
                                        activeThumbColor: _teal,
                                        onChanged: (value) => _session!
                                            .setClipboardEnabled(value),
                                      ),
                                    )
                                  else
                                    const Switch(
                                      value: true,
                                      onChanged: null,
                                    ),
                                ],
                              ),
                              if (_settings != null) ...[
                                const Divider(color: Colors.white24),
                                _SettingSwitch(
                                  label: '无人值守（下次连入生效：密码对了直接连入，不再弹窗）',
                                  value: _settings!.unattended,
                                  onChanged: (v) async {
                                    _settings!.unattended = v;
                                    await _saveSettings();
                                  },
                                ),
                                FutureBuilder<List<String>>(
                                  future: TrustedDevices.load(),
                                  builder: (context, snapshot) {
                                    final trusted = snapshot.data ?? const <String>[];
                                    if (trusted.isEmpty) {
                                      return const Padding(
                                        padding: EdgeInsets.symmetric(vertical: 8),
                                        child: Text(
                                          '信任设备：暂无（连上一次后自动记住，以后免同意）',
                                          style: TextStyle(color: Colors.white60),
                                        ),
                                      );
                                    }
                                    return Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.stretch,
                                      children: [
                                        const Padding(
                                          padding:
                                              EdgeInsets.symmetric(vertical: 8),
                                          child: Text(
                                            '信任设备（免同意，仍校验密码）',
                                            style:
                                                TextStyle(color: Colors.white),
                                          ),
                                        ),
                                        for (final id in trusted)
                                          Row(
                                            children: [
                                              Expanded(
                                                child: Text(
                                                  id,
                                                  style: const TextStyle(
                                                    color: Colors.white70,
                                                  ),
                                                ),
                                              ),
                                              TextButton(
                                                style: _dialogButtonStyle,
                                                onPressed: () async {
                                                  await TrustedDevices.remove(
                                                      id);
                                                  if (mounted) setState(() {});
                                                },
                                                child: const Text('移除'),
                                              ),
                                            ],
                                          ),
                                      ],
                                    );
                                  },
                                ),
                                _SettingSwitch(
                                  label: '允许被远程控制（即时生效；关 = 对方只能看）',
                                  value: _settings!.allowControl,
                                  onChanged: (v) async {
                                    _settings!.allowControl = v;
                                    final s = _session;
                                    if (s != null) s.sessionAllowControl = v;
                                    await _saveSettings();
                                  },
                                ),
                                _SettingSwitch(
                                  label: '允许接收文件（即时生效）',
                                  value: _settings!.allowFiles,
                                  onChanged: (v) async {
                                    _settings!.allowFiles = v;
                                    final s = _session;
                                    if (s != null) s.sessionAllowFiles = v;
                                    await _saveSettings();
                                  },
                                ),
                                _SettingSwitch(
                                  label: '共享时带系统声音（下次共享生效，平台支持时）',
                                  value: _settings!.audioEnabled,
                                  onChanged: (v) async {
                                    _settings!.audioEnabled = v;
                                    await _saveSettings();
                                  },
                                ),
                                _SettingSwitch(
                                  label: '自适应码率（下次连接生效，网络差自动降档）',
                                  value: _settings!.adaptiveBitrate,
                                  onChanged: (v) async {
                                    _settings!.adaptiveBitrate = v;
                                    await _saveSettings();
                                  },
                                ),
                                const SizedBox(height: 10),
                                _GlassField(
                                  controller: _turnUrlController,
                                  label: 'TURN 中继（可选，逗号分隔多个）',
                                  hint: 'turn:你的服务器:3478',
                                  icon: Icons.swap_horiz_rounded,
                                ),
                                const SizedBox(height: 10),
                                Row(
                                  children: [
                                    Expanded(
                                      child: _GlassField(
                                        controller: _turnUserController,
                                        label: 'TURN 用户名',
                                        icon: Icons.person_outline,
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: _GlassField(
                                        controller: _turnCredController,
                                        label: 'TURN 凭据',
                                        icon: Icons.key_outlined,
                                        obscure: true,
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 10),
                                _GlassButton(
                                  label: '保存服务器设置（下次启动生效）',
                                  icon: Icons.save_outlined,
                                  onPressed: () async {
                                    await _saveSettings();
                                    if (context.mounted) {
                                      _toast(context,
                                          '已保存，重启 App 后按新服务器连接');
                                    }
                                  },
                                ),
                                if (!kIsWeb && Platform.isAndroid) ...[
                                  const SizedBox(height: 10),
                                  _GlassButton(
                                    label: '安卓被控：打开无障碍设置',
                                    icon: Icons.accessibility_new_rounded,
                                    onPressed: () async {
                                      final s = await _ensureSession();
                                      await s.openAccessibilitySettings();
                                    },
                                  ),
                                ],
                                if (!kIsWeb && Platform.isWindows) ...[
                                  const SizedBox(height: 8),
                                  Text(
                                    '提示：Windows 锁屏/UAC 界面下普通注入会被系统拦截，锁屏后暂时不可控。',
                                    style: TextStyle(
                                      color:
                                          Colors.white.withValues(alpha: 0.6),
                                      fontSize: 13,
                                    ),
                                  ),
                                ],
                              ],
                            ],
                          ),
                        ),
                        if (_homeTab == 2) const SizedBox(height: 14),
                        if (_homeTab == 2)
                        _GlassCard(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              const Text('日志自动上报',
                                  style: TextStyle(
                                      color: Colors.white,
                                      fontSize: 19,
                                      fontWeight: FontWeight.bold)),
                              SwitchListTile(
                                contentPadding: EdgeInsets.zero,
                                title: const Text('失败自动上报到私有仓 issue',
                                    style: TextStyle(color: Colors.white)),
                                value: _diaryEnabled,
                                activeThumbColor: _teal,
                                onChanged: (v) async {
                                  setState(() => _diaryEnabled = v);
                                  await DiaryLog.instance.saveSettings(
                                      enabled: v,
                                      repo: _diaryRepoController.text,
                                      token: _diaryTokenController.text);
                                },
                              ),
                              _GlassField(
                                  controller: _diaryRepoController,
                                  label: '上报仓库',
                                  hint: 'owner/repo',
                                  icon: Icons.folder_outlined),
                              const SizedBox(height: 12),
                              _GlassField(
                                  controller: _diaryTokenController,
                                  label: '上报令牌（只存本机，不内置）',
                                  icon: Icons.key_outlined,
                                  obscure: true),
                              const SizedBox(height: 12),
                              _GlassButton(
                                  label: '保存并立即上报日志',
                                  icon: Icons.upload_rounded,
                                  onPressed: () async {
                                    await DiaryLog.instance.saveSettings(
                                        enabled: _diaryEnabled,
                                        repo: _diaryRepoController.text,
                                        token: _diaryTokenController.text);
                                    final r =
                                        await DiaryLog.instance.upload('手动上报');
                                    if (mounted) {
                                      setState(() => _diaryStatus = r);
                                    }
                                  }),
                              if (_diaryStatus.isNotEmpty)
                                Padding(
                                    padding: const EdgeInsets.only(top: 10),
                                    child: Text(_diaryStatus,
                                        style: const TextStyle(
                                            color: Colors.white70))),
                            ],
                          ),
                        ),
                        SizedBox(height: cardGap),
                        if (_session != null)
                          AnimatedBuilder(
                            animation: _session!,
                            builder: (_, __) {
                              final session = _session!;
                              final dotColor = switch (session.signalingState) {
                                SignalingConnectionState.connected => _teal,
                                SignalingConnectionState.reconnecting =>
                                  Colors.amber,
                                SignalingConnectionState.disconnected =>
                                  Colors.redAccent,
                              };
                              return Column(
                                children: [
                                  _StatusPill(
                                    text: '${session.signalingStatusText}'
                                        ' · 状态：${session.statusText}',
                                    dotColor: dotColor,
                                  ),
                                  if (session.noticeText.isNotEmpty) ...[
                                    const SizedBox(height: 12),
                                    _StatusPill(text: session.noticeText),
                                  ],
                                  if (session.state == SessionState.connected &&
                                      session.isHostRole) ...[
                                    const SizedBox(height: 12),
                                    _GlassButton(
                                      label: '结束对方对本机的连接',
                                      icon: Icons.call_end_rounded,
                                      onPressed: () => session.hangUp(
                                        endText: '已结束对方的连接，在线等待',
                                      ),
                                    ),
                                  ],
                                ],
                              );
                            },
                          )
                        else if (_onlineError != null)
                          _StatusPill(
                            text: _onlineError!,
                            dotColor: Colors.redAccent,
                          ),
                        if (_updateInfo != null) ...[
                          const SizedBox(height: 18),
                          _GlassCard(
                            radius: 22,
                            padding: const EdgeInsets.all(18),
                            child: Text(
                              _updateStatus ??
                                  (_isIOS
                                      ? '有新版本 v${_updateInfo!.latestVersion}，'
                                          '请打开 SideStore 刷新 mydesk 源后更新'
                                      : '有新版本 v${_updateInfo!.latestVersion}，'
                                          '请到 GitHub 发布页下载：${_updateInfo!.releaseUrl}'),
                              style: const TextStyle(color: Colors.white),
                            ),
                          ),
                        ],
                        if (_homeTab == 0 && _history.isNotEmpty) ...[
                          SizedBox(height: cardGap),
                          _GlassCard(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Row(
                                  children: [
                                    const Icon(
                                      Icons.history_rounded,
                                      color: _teal,
                                    ),
                                    const SizedBox(width: 10),
                                    const Expanded(
                                      child: Text(
                                        '连接历史',
                                        style: TextStyle(
                                          color: Colors.white,
                                          fontSize: 19,
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                    ),
                                    _GlassButton(
                                      label: '清空',
                                      icon: Icons.clear_all_rounded,
                                      onPressed: () async {
                                        await ConnectionHistory.clear();
                                        if (mounted) {
                                          setState(() => _history = const []);
                                        }
                                      },
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 10),
                                for (final entry in _history.take(10))
                                  Padding(
                                    padding:
                                        const EdgeInsets.symmetric(vertical: 3),
                                    child: Text(
                                      '${entry.at.month}/${entry.at.day} '
                                      '${entry.at.hour.toString().padLeft(2, '0')}:'
                                      '${entry.at.minute.toString().padLeft(2, '0')} · '
                                      '${entry.role == 'host' ? '对方连入' : '本机连出'} '
                                      '${entry.remoteId} · ${entry.result}',
                                      style: TextStyle(
                                        color: Colors.white
                                            .withValues(alpha: 0.75),
                                        fontSize: 13,
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ],
                        if (_homeTab == 2) const SizedBox(height: 18),
                        if (_homeTab == 2)
                        _GlassCard(
                          radius: 22,
                          padding: const EdgeInsets.all(18),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(
                                Icons.info_outline_rounded,
                                color: _teal.withValues(alpha: 0.9),
                                size: 20,
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Text(
                                  _isIOS
                                      ? 'iOS 说明：可以观看和控制其他设备；受系统限制，iOS 不能被远程控制。本机屏幕广播的画面转发还在联调中，暂不可用。'
                                      : '说明：P2P 直连优先，画面不经服务器。信令默认走 Tailscale 地址，换 WiFi、换地方、局域网 IP 变化都不受影响（Tailscale 虚拟地址不变）；打洞失败时可在设置里填 TURN 中继。',
                                  style: TextStyle(
                                    color: Colors.white.withValues(alpha: 0.68),
                                    height: 1.45,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
        ),
      ),
    );
  }
}

/// 设置区一行开关：标签 + Switch。
class _SettingSwitch extends StatelessWidget {
  const _SettingSwitch({
    required this.label,
    required this.value,
    required this.onChanged,
  });

  final String label;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: _kMinTouch),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                color: Colors.white.withValues(alpha: 0.85),
                fontSize: 16,
                height: 1.3,
              ),
            ),
          ),
          const SizedBox(width: 12),
          Switch(
            value: value,
            activeThumbColor: _teal,
            onChanged: onChanged,
          ),
        ],
      ),
    );
  }
}

/// 设备列表一行：名字独占整行完整显示（不再被连接/改名/删除挤爆），
/// 第二行状态，第三行操作按钮（均 ≥44pt）。
class _DeviceRow extends StatelessWidget {
  const _DeviceRow({
    required this.name,
    required this.subtitle,
    required this.dotColor,
    required this.statusText,
    this.onConnect,
    this.onRemove,
    this.onRename,
  });

  final String name;
  final String subtitle;
  final Color dotColor;
  final String statusText;
  final VoidCallback? onConnect;
  final VoidCallback? onRemove;
  final VoidCallback? onRename;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 46,
                height: 46,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(14),
                  color: Colors.white.withValues(alpha: 0.10),
                  border:
                      Border.all(color: Colors.white.withValues(alpha: 0.22)),
                ),
                child: const Icon(Icons.monitor_rounded, color: Colors.white),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      name,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 17,
                        fontWeight: FontWeight.w600,
                        height: 1.25,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        Container(
                          width: 8,
                          height: 8,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: dotColor,
                          ),
                        ),
                        const SizedBox(width: 7),
                        Expanded(
                          child: Text(
                            '$subtitle · $statusText',
                            style: TextStyle(
                              color: Colors.white.withValues(alpha: 0.62),
                              fontSize: 14,
                              height: 1.3,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (onConnect != null || onRename != null || onRemove != null) ...[
            const SizedBox(height: 10),
            Row(
              children: [
                if (onConnect != null)
                  Expanded(
                    child: _GlassButton(
                      label: '连接',
                      icon: Icons.link_rounded,
                      primary: true,
                      onPressed: onConnect,
                    ),
                  ),
                if (onRename != null) ...[
                  const SizedBox(width: 10),
                  IconButton(
                    tooltip: '改名',
                    constraints: const BoxConstraints(
                      minWidth: _kMinTouch,
                      minHeight: _kMinTouch,
                    ),
                    icon: const Icon(Icons.edit_outlined),
                    color: Colors.white70,
                    onPressed: onRename,
                  ),
                ],
                if (onRemove != null)
                  IconButton(
                    tooltip: '删除设备',
                    constraints: const BoxConstraints(
                      minWidth: _kMinTouch,
                      minHeight: _kMinTouch,
                    ),
                    icon: const Icon(Icons.delete_outline_rounded),
                    color: Colors.white70,
                    onPressed: onRemove,
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// 中继帧显示：字节直接解码成 ui.Image 用 RawImage 上屏。
/// 不走 Image.memory（图片缓存+cacheWidth 缩放解码在真机上
/// 帧到却全黑），解码失败把错误摆到画面上，不静默黑屏。
class _RelayFrameView extends StatefulWidget {
  const _RelayFrameView(this.bytes,
      {required this.width, required this.height});

  final Uint8List bytes;
  final double width;
  final double height;

  @override
  State<_RelayFrameView> createState() => _RelayFrameViewState();
}

class _RelayFrameViewState extends State<_RelayFrameView> {
  ui.Image? _image;
  ui.Codec? _codec;
  Object? _error;
  bool _decoding = false;
  Uint8List? _pending;
  bool _loggedFirst = false;
  int _decodedCount = 0;
  int? _firstMeanRgb;

  @override
  void initState() {
    super.initState();
    _requestDecode(widget.bytes);
  }

  @override
  void didUpdateWidget(_RelayFrameView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.bytes, widget.bytes)) {
      _requestDecode(widget.bytes);
    }
  }

  // 2026-12-12 真机：帧约3fps到达，旧逻辑每帧 ++seq 作废上一帧
  // 解码；解码只要慢于帧间隔，首帧永远被作废、_image 恒空全黑。
  // 改为单飞解码：忙时只保留最新一帧，当前帧解完必上屏再解最新。
  void _requestDecode(Uint8List bytes) {
    if (_decoding) {
      _pending = bytes;
      return;
    }
    unawaited(_decode(bytes));
  }

  Future<void> _decode(Uint8List bytes) async {
    _decoding = true;
    try {
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      if (!mounted) {
        frame.image.dispose();
        codec.dispose();
        return;
      }
      // codec 不立即 dispose：部分平台上 dispose 后已取出的
      // image 可能失效变黑，保留到下一帧解码成功再释放旧的。
      final old = _image;
      final oldCodec = _codec;
      _codec = codec;
      setState(() {
        _image = frame.image;
        _error = null;
        _decodedCount++;
      });
      old?.dispose();
      oldCodec?.dispose();
      if (!_loggedFirst) {
        _loggedFirst = true;
        DiaryLog.instance.add('中继帧首帧解码上屏 '
            '${frame.image.width}x${frame.image.height} ${bytes.length}字节');
        unawaited(_sampleMeanRgb(frame.image));
      }
    } catch (e) {
      if (mounted) setState(() => _error = e);
      DiaryLog.instance.add('中继帧解码失败 $e ${bytes.length}字节');
    } finally {
      _decoding = false;
      final pending = _pending;
      _pending = null;
      if (mounted && pending != null && !identical(pending, bytes)) {
        unawaited(_decode(pending));
      }
    }
  }

  // 首帧抽样平均亮度摆到画面角落：黑屏时一眼分清是帧内容黑、
  // 解码黑还是没上屏，不再靠猜。
  Future<void> _sampleMeanRgb(ui.Image image) async {
    try {
      final data =
          await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (data == null) return;
      final px = data.buffer.asUint8List();
      var sum = 0;
      var count = 0;
      for (var i = 0; i + 2 < px.length; i += 4 * 64) {
        sum += px[i] + px[i + 1] + px[i + 2];
        count++;
      }
      if (count == 0) return;
      final mean = sum ~/ count;
      DiaryLog.instance.add('中继首帧解码后平均RGB=$mean');
      if (mounted) setState(() => _firstMeanRgb = mean);
    } catch (e) {
      DiaryLog.instance.add('中继首帧亮度抽样失败 $e');
    }
  }

  @override
  void dispose() {
    _pending = null;
    _image?.dispose();
    _codec?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final error = _error;
    if (error != null) {
      return Center(
        child: Text(
          '中继帧解码失败：$error\n${widget.bytes.length}字节',
          textAlign: TextAlign.center,
          style: const TextStyle(color: Colors.white),
        ),
      );
    }
    final image = _image;
    if (image == null) {
      return Center(
        child: Text(
          '帧已到达，解码中… ${widget.bytes.length}字节',
          style: const TextStyle(color: Colors.white),
        ),
      );
    }
    // CustomPaint 直绘，不走 RawImage 的尺寸/fit 协商。
    return Stack(
      children: [
        Positioned.fill(
          child: CustomPaint(painter: _RelayFramePainter(image)),
        ),
        Positioned(
          left: 8,
          bottom: 8,
          child: IgnorePointer(
            child: Text(
              '帧诊断 解码成功=$_decodedCount '
              '${image.width}x${image.height} '
              '首帧RGB=${_firstMeanRgb ?? '…'}',
              style: const TextStyle(
                color: Colors.white70,
                fontSize: 11,
                shadows: [Shadow(color: Colors.black, blurRadius: 4)],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _RelayFramePainter extends CustomPainter {
  const _RelayFramePainter(this.image);

  final ui.Image image;

  @override
  void paint(Canvas canvas, Size size) {
    final src = Rect.fromLTWH(
        0, 0, image.width.toDouble(), image.height.toDouble());
    final scale = [
      size.width / image.width,
      size.height / image.height,
    ].reduce((a, b) => a < b ? a : b);
    final w = image.width * scale;
    final h = image.height * scale;
    final dst = Rect.fromLTWH(
        (size.width - w) / 2, (size.height - h) / 2, w, h);
    canvas.drawImageRect(
        image, src, dst, Paint()..filterQuality = FilterQuality.medium);
  }

  @override
  bool shouldRepaint(_RelayFramePainter oldDelegate) =>
      !identical(oldDelegate.image, image);
}

class RemotePage extends StatefulWidget {
  const RemotePage({super.key, required this.session, this.initialPanel});

  final PeerSession session;

  /// 从首页文件/聊天/键盘入口进来时直接打开对应面板（'file'/'chat'/'keyboard'）。
  final String? initialPanel;

  @override
  State<RemotePage> createState() => _RemotePageState();
}

class _RemotePageState extends State<RemotePage> {
  final _textController = TextEditingController();
  final _chatController = TextEditingController();
  final _videoFocus = FocusNode();
  bool _showKeyboard = false;
  bool _showChat = false;
  bool _showFile = false;

  /// 缩放模式：画面可双指/滚轮缩放平移，不发远端指针。
  bool _zoomMode = false;

  /// 触控板模式：手指滑动是相对移动虚拟光标，而不是点哪按哪。
  bool _touchpadMode = false;
  Offset _virtualCursor = const Offset(0.5, 0.5);

  /// 物理键盘透传开关（桌面主控端）：开时本页按键直达远端。
  bool _keyboardCapture = false;

  /// 伪全屏：隐藏顶/底工具栏只剩画面。
  bool _barsHidden = false;
  bool _showMouseButtons = true;
  bool _landscape = false;
  bool _audioOn = true;

  int _activePointers = 0;
  double _twoFingerAccum = 0;

  /// 最近一次指针位置：pan 结束/手势取消时没有位置参数，
  /// 靠它补发 up，避免远端左键按下后不释放。
  Offset _lastPointerPos = Offset.zero;

  PeerSession get session => widget.session;

  @override
  void initState() {
    super.initState();
    switch (widget.initialPanel) {
      case 'file':
        _showFile = true;
      case 'chat':
        _showChat = true;
      case 'keyboard':
        _showKeyboard = true;
    }
  }

  @override
  void dispose() {
    // 退出远程页恢复竖屏与系统栏，不把横屏/全屏状态带回首页。
    SystemChrome.setPreferredOrientations(const [
      DeviceOrientation.portraitUp,
    ]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    _textController.dispose();
    _chatController.dispose();
    _videoFocus.dispose();
    super.dispose();
  }

  /// 真全屏：藏系统栏 + 藏顶/底栏；退出恢复。不是只藏底栏。
  void _setFullscreen(bool on) {
    setState(() => _barsHidden = on);
    SystemChrome.setEnabledSystemUIMode(
      on ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
    );
  }

  void _toastRemote(String message) => _toast(context, message);

  Future<void> _sendFile() async {
    if (!session.isAuthenticated) {
      _toastRemote('还没连上对方（未完成校验），连上后再发文件');
      return;
    }
    try {
      final picked = await FilePicker.pickFiles();
      final file = picked.isEmpty ? null : picked.first;
      if (file == null || file.path == null) return;
      final bytes = await File(file.path!).readAsBytes();
      await session.sendFile(file.name, bytes);
      if (mounted) _toastRemote('已开始发送 ${file.name}，进度看顶部状态');
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('发送文件失败：$e')),
        );
      }
    }
  }

  void _sendChat() {
    final text = _chatController.text;
    if (text.trim().isEmpty) return;
    // sendChat 未鉴权/通道未开时静默丢弃——先在 UI 层判明，
    // 失败保留文本并提示，绝不假装发出去后清空。
    if (!session.isAuthenticated) {
      _toastRemote('还没连上对方，消息未发送（文本已保留）');
      return;
    }
    final before = session.chatLog.length;
    session.sendChat(text);
    if (session.chatLog.length == before) {
      _toastRemote('发送失败，通道未就绪（文本已保留，稍后重试）');
      return;
    }
    _chatController.clear();
    setState(() {});
  }

  void _sendCombo(String key, List<String> modifiers) {
    if (session.viewOnly) {
      _toastRemote('当前是仅观看模式，快捷键未发送');
      return;
    }
    session.sendInput({
      'kind': 'key',
      'type': 'press',
      'key': key,
      'modifiers': modifiers,
    });
  }

  /// 物理键盘事件 -> 输入协议。普通字符走 text（不受远端布局影响），
  /// 带 Ctrl/Alt/Meta 的走 key+modifiers 组合键，特殊键按名发送。
  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    if (!_keyboardCapture) return KeyEventResult.ignored;
    if (event is KeyUpEvent) {
      // press 语义已在 down 时一次发完，up 不重复发。
      return KeyEventResult.handled;
    }
    final key = event.logicalKey;
    final special = <LogicalKeyboardKey, String>{
      LogicalKeyboardKey.enter: 'Enter',
      LogicalKeyboardKey.numpadEnter: 'Enter',
      LogicalKeyboardKey.escape: 'Escape',
      LogicalKeyboardKey.tab: 'Tab',
      LogicalKeyboardKey.backspace: 'Backspace',
      LogicalKeyboardKey.delete: 'Delete',
      LogicalKeyboardKey.arrowLeft: 'ArrowLeft',
      LogicalKeyboardKey.arrowRight: 'ArrowRight',
      LogicalKeyboardKey.arrowUp: 'ArrowUp',
      LogicalKeyboardKey.arrowDown: 'ArrowDown',
      LogicalKeyboardKey.home: 'Home',
      LogicalKeyboardKey.end: 'End',
      LogicalKeyboardKey.pageUp: 'PageUp',
      LogicalKeyboardKey.pageDown: 'PageDown',
      LogicalKeyboardKey.f1: 'F1',
      LogicalKeyboardKey.f2: 'F2',
      LogicalKeyboardKey.f3: 'F3',
      LogicalKeyboardKey.f4: 'F4',
      LogicalKeyboardKey.f5: 'F5',
      LogicalKeyboardKey.f6: 'F6',
      LogicalKeyboardKey.f7: 'F7',
      LogicalKeyboardKey.f8: 'F8',
      LogicalKeyboardKey.f9: 'F9',
      LogicalKeyboardKey.f10: 'F10',
      LogicalKeyboardKey.f11: 'F11',
      LogicalKeyboardKey.f12: 'F12',
      LogicalKeyboardKey.insert: 'Insert',
      LogicalKeyboardKey.capsLock: 'CapsLock',
    };
    if (key == LogicalKeyboardKey.controlLeft ||
        key == LogicalKeyboardKey.controlRight ||
        key == LogicalKeyboardKey.altLeft ||
        key == LogicalKeyboardKey.altRight ||
        key == LogicalKeyboardKey.shiftLeft ||
        key == LogicalKeyboardKey.shiftRight ||
        key == LogicalKeyboardKey.metaLeft ||
        key == LogicalKeyboardKey.metaRight) {
      return KeyEventResult.handled; // 修饰键本身不单独发，等组合。
    }
    final hardware = HardwareKeyboard.instance;
    final modifiers = <String>[
      if (hardware.isControlPressed) 'ctrl',
      if (hardware.isAltPressed) 'alt',
      if (hardware.isShiftPressed) 'shift',
      if (hardware.isMetaPressed) 'meta',
    ];
    final name = special[key];
    if (name != null) {
      session.sendInput({
        'kind': 'key',
        'type': 'press',
        'key': name,
        if (modifiers.isNotEmpty) 'modifiers': modifiers,
      });
      return KeyEventResult.handled;
    }
    final character = event.character;
    if (character != null && character.isNotEmpty) {
      if (modifiers.contains('ctrl') ||
          modifiers.contains('alt') ||
          modifiers.contains('meta')) {
        session.sendInput({
          'kind': 'key',
          'type': 'press',
          'key': character.toLowerCase(),
          'modifiers': modifiers,
        });
      } else {
        session.sendInput({'kind': 'text', 'text': character});
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _sendText() {
    final text = _textController.text;
    if (text.isEmpty) return;
    if (session.viewOnly) {
      _toastRemote('当前是仅观看模式，文本未发送（已保留）');
      return;
    }
    if (!session.isAuthenticated && !session.relayMode) {
      _toastRemote('还没连上对方，文本未发送（已保留）');
      return;
    }
    // 软键盘文本按 Unicode 直接输入（协议 kind: 'text'）。
    session.sendInput({'kind': 'text', 'text': text});
    _textController.clear();
  }

  void _sendKey(String key) {
    if (session.viewOnly) {
      _toastRemote('当前是仅观看模式，按键未发送');
      return;
    }
    session.sendInput({'kind': 'key', 'type': 'press', 'key': key});
  }

  void _sendMouseButton(String button) {
    if (session.viewOnly) {
      _toastRemote('当前是仅观看模式，鼠标键未发送');
      return;
    }
    // 触控板模式点在虚拟光标处；否则在最近一次指针位置单击。
    final size = MediaQuery.sizeOf(context);
    session.sendInput({
      'kind': 'mouse',
      'type': 'click',
      'x': _touchpadMode
          ? _virtualCursor.dx
          : (size.width == 0 ? 0.5 : _lastPointerPos.dx / size.width),
      'y': _touchpadMode
          ? _virtualCursor.dy
          : (size.height == 0 ? 0.5 : _lastPointerPos.dy / size.height),
      'button': button,
    });
  }

  void _sendWheel(double deltaY) {
    session.sendInput({
      'kind': 'mouse',
      'type': 'wheel',
      'x': 0.5,
      'y': 0.5,
      'deltaY': deltaY,
      'deltaX': 0,
    });
  }

  @override
  Widget build(BuildContext context) {
    // 流式布局（0.2.4）：顶栏/画面/底栏各占其位，不再 Stack 全屏叠加，
    // 控件不会顶到状态栏/灵动岛、不会被截断，横竖屏都完整可触。
    final size = MediaQuery.sizeOf(context);
    final landscape = size.width > size.height;
    final showBar = _keyboardPanelOrBar(context);
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Column(
          children: [
            if (!_barsHidden) _buildTopBar(context),
            Expanded(
              child: landscape && !_showKeyboard && !_barsHidden
                  ? Row(
                      children: [
                        Expanded(child: _buildVideoArea(context)),
                        _buildSideBar(context),
                      ],
                    )
                  : Column(
                      children: [
                        Expanded(child: _buildVideoArea(context)),
                        if (showBar != null) showBar,
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }


  // ---- 参考 App 布局：底部四项工具栏 / 操作面板 / 更多菜单 ----

  Widget _mouseCircleButton(String button) {
    final isLeft = button == 'left';
    return Semantics(
      button: true,
      label: isLeft ? '鼠标左键' : '鼠标右键',
      child: InkWell(
        onTap: () => _sendMouseButton(button),
        customBorder: const CircleBorder(),
        child: Container(
          width: 72,
          height: 72,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: Colors.white.withValues(alpha: 0.16),
            border: Border.all(color: Colors.white24),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              // 左右键图标区分：左键实心左半、右键菜单图标，不再长一样。
              Icon(
                isLeft
                    ? Icons.touch_app_rounded
                    : Icons.menu_open_rounded,
                color: Colors.white,
                size: 28,
              ),
              const SizedBox(height: 2),
              Text(
                isLeft ? '左键' : '右键',
                style: const TextStyle(color: Colors.white, fontSize: 13),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _toolbarItem(IconData icon, String label, VoidCallback onTap) {
    return Expanded(
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 56),
          child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, color: Colors.white70, size: 24),
              const SizedBox(height: 4),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white70, fontSize: 13),
              ),
            ],
          ),
          ),
        ),
      ),
    );
  }

  Widget _bigActionButton(
    IconData icon,
    String label,
    VoidCallback onTap, {
    bool active = false,
  }) {
    return Padding(
      padding: const EdgeInsets.only(right: 12),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(20),
        child: Container(
          width: 92,
          height: 92,
          decoration: BoxDecoration(
            color: active
                ? const Color(0xFF2F7BFF)
                : Colors.white.withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(20),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, color: Colors.white, size: 28),
              const SizedBox(height: 8),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    label,
                    maxLines: 1,
                    style: const TextStyle(color: Colors.white, fontSize: 14),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _sheetSwitchRow(
    String label,
    bool value,
    ValueChanged<bool> onChanged,
  ) {
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: const TextStyle(color: Colors.white, fontSize: 16),
            ),
          ),
          Switch(
            value: value,
            activeThumbColor: const Color(0xFF2F7BFF),
            onChanged: onChanged,
          ),
        ],
      ),
    );
  }

  Future<void> _confirmPower(String action, String label) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('确认$label对方电脑？'),
        content: const Text('操作将在对方电脑上真实执行，连接会断开。'),
        actions: [
          TextButton(
            style: _dialogButtonStyle,
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          TextButton(
            style: _dialogButtonStyle,
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(label),
          ),
        ],
      ),
    );
    if (ok == true) {
      if (!session.isAuthenticated) {
        if (mounted) _toastRemote('还没连上对方，$label指令未发送');
        return;
      }
      session.sendPowerAction(action);
      if (mounted) _toastRemote('已发送$label指令');
    }
  }

  void _showOperationSheet() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF1C2422),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (sheetContext) {
        return StatefulBuilder(
          builder: (sheetContext, setSheetState) {
            void refresh(VoidCallback fn) {
              setState(fn);
              setSheetState(() {});
            }

            return SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            _bigActionButton(
                              Icons.logout_rounded,
                              '退出远控',
                              () async {
                                final navigator = Navigator.of(context);
                                Navigator.pop(sheetContext);
                                await session.hangUp();
                                navigator.pop();
                              },
                            ),
                            _bigActionButton(
                              Icons.screen_rotation_rounded,
                              '旋转屏幕',
                              () {
                                refresh(() => _landscape = !_landscape);
                                SystemChrome.setPreferredOrientations(
                                  _landscape
                                      ? [
                                          DeviceOrientation.landscapeLeft,
                                          DeviceOrientation.landscapeRight,
                                        ]
                                      : [DeviceOrientation.portraitUp],
                                );
                              },
                              active: _landscape,
                            ),
                            _bigActionButton(
                              _audioOn
                                  ? Icons.volume_up_rounded
                                  : Icons.volume_off_rounded,
                              session.relayMode ? '声音(中继无)' : '声音',
                              () {
                                if (session.relayMode) {
                                  // 中继是截图帧、无音频轨，开关无效——明说，不假装。
                                  _toastRemote(
                                      '当前是中继模式，没有声音轨，声音开关无效；直连后才有声音');
                                  return;
                                }
                                refresh(() => _audioOn = !_audioOn);
                                session.setRemoteAudioEnabled(_audioOn);
                                _toastRemote(_audioOn ? '声音已开' : '声音已关');
                              },
                              active: _audioOn && !session.relayMode,
                            ),
                            _bigActionButton(
                              Icons.visibility_rounded,
                              '仅观看',
                              () => refresh(
                                () => session.viewOnly = !session.viewOnly,
                              ),
                              active: session.viewOnly,
                            ),
                            _bigActionButton(
                              Icons.zoom_in_rounded,
                              '缩放',
                              () => refresh(() => _zoomMode = !_zoomMode),
                              active: _zoomMode,
                            ),
                            _bigActionButton(
                              Icons.fullscreen_rounded,
                              '全屏',
                              () {
                                Navigator.pop(sheetContext);
                                _setFullscreen(true);
                              },
                            ),
                            _bigActionButton(
                              Icons.attach_file_rounded,
                              '文件传输',
                              () {
                                Navigator.pop(sheetContext);
                                setState(() {
                                  _showFile = true;
                                  _showChat = false;
                                });
                              },
                            ),
                            _bigActionButton(
                              Icons.chat_bubble_outline_rounded,
                              '聊天',
                              () {
                                Navigator.pop(sheetContext);
                                setState(() {
                                  _showChat = true;
                                  _showFile = false;
                                });
                              },
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 16),
                      const Text(
                        '操作',
                        style: TextStyle(color: Colors.white54, fontSize: 14),
                      ),
                      const SizedBox(height: 8),
                      _sheetSwitchRow(
                        '启用按键映射（物理键盘透传）',
                        _keyboardCapture,
                        (v) {
                          refresh(() => _keyboardCapture = v);
                          if (v) _videoFocus.requestFocus();
                        },
                      ),
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(16),
                        ),
                        child: Column(
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: _segmentButton(
                                    '屏幕触控',
                                    !_touchpadMode,
                                    () => refresh(
                                      () => _touchpadMode = false,
                                    ),
                                  ),
                                ),
                                Expanded(
                                  child: _segmentButton(
                                    '鼠标指针',
                                    _touchpadMode,
                                    () => refresh(
                                      () => _touchpadMode = true,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            Row(
                              children: [
                                const Expanded(
                                  child: Text(
                                    '显示鼠标按键',
                                    style: TextStyle(
                                      color: Colors.white,
                                      fontSize: 16,
                                    ),
                                  ),
                                ),
                                Switch(
                                  value: _showMouseButtons,
                                  activeThumbColor: const Color(0xFF2F7BFF),
                                  onChanged: (v) => refresh(
                                    () => _showMouseButtons = v,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 12),
                      _moreMenuCard(sheetContext),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _segmentButton(String label, bool selected, VoidCallback onTap) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        constraints: const BoxConstraints(minHeight: _kMinTouch),
        alignment: Alignment.center,
        padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 8),
        decoration: BoxDecoration(
          color: selected
              ? const Color(0xFF2F7BFF)
              : Colors.white.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Text(
          label,
          textAlign: TextAlign.center,
          style: const TextStyle(color: Colors.white, fontSize: 16),
        ),
      ),
    );
  }

  Widget _menuRow(
    IconData icon,
    String label,
    VoidCallback onTap, {
    Color? color,
  }) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
        child: Row(
          children: [
            Icon(icon, color: color ?? Colors.white70, size: 24),
            const SizedBox(width: 14),
            Expanded(
              child: Text(
                label,
                style: TextStyle(color: color ?? Colors.white, fontSize: 16),
              ),
            ),
            const Icon(Icons.chevron_right_rounded, color: Colors.white38),
          ],
        ),
      ),
    );
  }

  Widget _moreMenuCard(BuildContext sheetContext) {
    void close() => Navigator.pop(sheetContext);
    return Container(
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Column(
        children: [
          _menuRow(
              Icons.zoom_in_rounded, _zoomMode ? '退出缩放模式' : '缩放模式（双指缩放画面）',
              () {
            close();
            setState(() => _zoomMode = !_zoomMode);
            _toastRemote(_zoomMode ? '缩放模式：双指缩放/平移画面' : '已退出缩放模式');
          }),
          const Divider(color: Colors.white12, height: 1),
          _menuRow(Icons.fullscreen_rounded, '全屏（藏系统栏与工具栏）', () {
            close();
            _setFullscreen(true);
          }),
          const Divider(color: Colors.white12, height: 1),
          _menuRow(Icons.folder_copy_rounded, '文件传输', () {
            close();
            setState(() {
              _showFile = true;
              _showChat = false;
            });
          }),
          const Divider(color: Colors.white12, height: 1),
          _menuRow(Icons.chat_bubble_outline_rounded, '聊天', () {
            close();
            setState(() {
              _showChat = true;
              _showFile = false;
            });
          }),
          const Divider(color: Colors.white12, height: 1),
          _menuRow(
            Icons.shield_rounded,
            session.viewOnly ? '仅观看：开（点此恢复控制）' : '仅观看：关（点此只看不控）',
            () {
              close();
              setState(() => session.viewOnly = !session.viewOnly);
              _toastRemote(session.viewOnly ? '已切到仅观看' : '已恢复可控制');
            },
            color: Colors.orangeAccent,
          ),
          const Divider(color: Colors.white12, height: 1),
          _menuRow(Icons.keyboard_rounded, '键盘', () {
            close();
            setState(() => _showKeyboard = true);
          }),
          const Divider(color: Colors.white12, height: 1),
          _menuRow(Icons.apps_rounded, '更多工具', () {
            close();
            _showMoreTools();
          }),
          const Divider(color: Colors.white12, height: 1),
          _menuRow(Icons.bolt_rounded, '系统快捷操作', () {
            close();
            _showShortcutSheet();
          }),
        ],
      ),
    );
  }

  void _showMoreTools() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF1C2422),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (sheetContext) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text(
                  '更多工具',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 12),
                Container(
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Column(
                    children: [
                      _menuRow(Icons.folder_copy_rounded, '文件传输', () {
                        Navigator.pop(sheetContext);
                        setState(() {
                          _showFile = true;
                          _showChat = false;
                        });
                      }),
                      const Divider(color: Colors.white12, height: 1),
                      _menuRow(Icons.chat_bubble_outline_rounded, '聊天', () {
                        Navigator.pop(sheetContext);
                        setState(() {
                          _showChat = true;
                          _showFile = false;
                        });
                      }),
                      const Divider(color: Colors.white12, height: 1),
                      _menuRow(
                          Icons.play_circle_outline_rounded,
                          session.viewOnly ? '观看模式（已开，点此恢复控制）' : '观看模式',
                          () {
                        Navigator.pop(sheetContext);
                        setState(() => session.viewOnly = !session.viewOnly);
                        _toastRemote(
                            session.viewOnly ? '已切到仅观看' : '已恢复可控制');
                      }),
                      const Divider(color: Colors.white12, height: 1),
                      _menuRow(Icons.keyboard_rounded, '键盘', () {
                        Navigator.pop(sheetContext);
                        setState(() => _showKeyboard = true);
                      }),
                      const Divider(color: Colors.white12, height: 1),
                      _menuRow(Icons.restart_alt_rounded, '重启', () {
                        Navigator.pop(sheetContext);
                        _confirmPower('restart', '重启');
                      }),
                      const Divider(color: Colors.white12, height: 1),
                      _menuRow(Icons.power_settings_new_rounded, '关机', () {
                        Navigator.pop(sheetContext);
                        _confirmPower('shutdown', '关机');
                      }),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  void _showShortcutSheet() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF1C2422),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (sheetContext) {
        Widget item(String label, VoidCallback fn) {
          return _menuRow(Icons.bolt_rounded, label, () {
            Navigator.pop(sheetContext);
            fn();
          });
        }

        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
            child: Container(
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(20),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  item('显示桌面 Win+D', () => _sendCombo('d', ['meta'])),
                  const Divider(color: Colors.white12, height: 1),
                  item('展开所有窗口 Win+Tab', () => _sendCombo('Tab', ['meta'])),
                  const Divider(color: Colors.white12, height: 1),
                  item('切换窗口 Alt+Tab', () => _sendCombo('Tab', ['alt'])),
                  const Divider(color: Colors.white12, height: 1),
                  item(
                    'Ctrl+Alt+Del',
                    () => _sendCombo('Delete', ['ctrl', 'alt']),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget? _keyboardPanelOrBar(BuildContext context) {
    if (_showKeyboard) return _buildKeyboardPanel(context);
    if (!_barsHidden) return _buildBottomBar(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Opacity(
        opacity: 0.7,
        child: _GlassButton(
          label: '退出全屏',
          icon: Icons.fullscreen_exit_rounded,
          onPressed: () => _setFullscreen(false),
        ),
      ),
    );
  }

  /// 横屏右侧竖排工具栏（操作/键盘/显示桌面/展开所有窗口）。
  Widget _buildSideBar(BuildContext context) {
    return Container(
      width: 76,
      color: Colors.black,
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: SingleChildScrollView(
        child: Column(
        children: [
          _toolbarItem(Icons.tune_rounded, '操作', _showOperationSheet),
          _toolbarItem(
            Icons.keyboard_rounded,
            '键盘',
            () => setState(() => _showKeyboard = true),
          ),
          _toolbarItem(
            Icons.desktop_windows_rounded,
            '显示桌面',
            () => _sendCombo('d', ['meta']),
          ),
          _toolbarItem(
            Icons.grid_view_rounded,
            '展开所有窗口',
            () => _sendCombo('Tab', ['meta']),
          ),
        ],
        ),
      ),
    );
  }

  /// 远程顶栏压缩为单行约 56pt：断开 + 状态（可两行省略）+ 文件/聊天/键盘
  /// 图标钮（各 44pt），不再两行卡片挤占画面约 140pt。
  Widget _buildTopBar(BuildContext context) {
    Widget iconBtn(IconData icon, String tip, bool active, VoidCallback fn) {
      return IconButton(
        tooltip: tip,
        constraints: const BoxConstraints(
          minWidth: _kMinTouch,
          minHeight: _kMinTouch,
        ),
        padding: EdgeInsets.zero,
        icon: Icon(icon, size: 24, color: active ? _teal : Colors.white),
        onPressed: fn,
      );
    }

    return Container(
      color: Colors.black,
      padding: const EdgeInsets.fromLTRB(4, 4, 4, 4),
      child: Row(
        children: [
          iconBtn(Icons.call_end_rounded, '断开返回', false, () async {
            await session.hangUp();
            if (context.mounted) Navigator.pop(context);
          }),
          AnimatedBuilder(
            animation: session,
            builder: (_, __) {
              final dotColor = switch (session.signalingState) {
                SignalingConnectionState.connected => _teal,
                SignalingConnectionState.reconnecting => Colors.amber,
                SignalingConnectionState.disconnected => Colors.redAccent,
              };
              return Container(
                width: 9,
                height: 9,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: dotColor,
                ),
              );
            },
          ),
          const SizedBox(width: 8),
          Expanded(
            child: AnimatedBuilder(
              animation: session,
              builder: (_, __) => Text(
                '${session.statusText} · ${session.transportModeText}'
                '${session.statsText.isEmpty ? '' : ' · ${session.statsText}'}'
                '${session.noticeText.isEmpty ? '' : ' · ${session.noticeText}'}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  height: 1.25,
                ),
              ),
            ),
          ),
          iconBtn(Icons.attach_file_rounded, '文件传输', _showFile, () {
            setState(() {
              _showFile = !_showFile;
              if (_showFile) _showChat = false;
            });
          }),
          iconBtn(Icons.chat_bubble_outline_rounded, '聊天', _showChat, () {
            setState(() {
              _showChat = !_showChat;
              if (_showChat) _showFile = false;
            });
          }),
          iconBtn(Icons.keyboard_rounded, '键盘', _showKeyboard, () {
            setState(() => _showKeyboard = !_showKeyboard);
          }),
        ],
      ),
    );
  }

  Widget _buildVideoArea(BuildContext context) {
    return Stack(
      children: [
        Positioned.fill(
          child: LayoutBuilder(
            builder: (context, constraints) {
              // Contain 黑边修正：画面只占中央一块矩形，坐标按这块
              // 矩形归一化；中继帧用帧尺寸，直连用视频尺寸。
              Offset normalize(Offset pos) {
                var vw = session.remoteRenderer.videoWidth.toDouble();
                var vh = session.remoteRenderer.videoHeight.toDouble();
                if (session.relayMode && session.relayFrameWidth > 0) {
                  vw = session.relayFrameWidth.toDouble();
                  vh = session.relayFrameHeight.toDouble();
                }
                if (vw <= 0 || vh <= 0) {
                  return Offset(
                    pos.dx / constraints.maxWidth,
                    pos.dy / constraints.maxHeight,
                  );
                }
                final scale = [
                  constraints.maxWidth / vw,
                  constraints.maxHeight / vh,
                ].reduce((a, b) => a < b ? a : b);
                final w = vw * scale;
                final h = vh * scale;
                final ox = (constraints.maxWidth - w) / 2;
                final oy = (constraints.maxHeight - h) / 2;
                return Offset(
                  ((pos.dx - ox) / w).clamp(0, 1),
                  ((pos.dy - oy) / h).clamp(0, 1),
                );
              }

              void sendPointer(
                String type,
                Offset pos, {
                String button = 'left',
              }) {
                _lastPointerPos = pos;
                final n = normalize(pos);
                session.sendInput({
                  'kind': 'mouse',
                  'type': type,
                  'x': n.dx,
                  'y': n.dy,
                  'button': button,
                });
              }

              void sendTouchpad(String type, DragUpdateDetails? update) {
                if (update != null) {
                  _virtualCursor = Offset(
                    (_virtualCursor.dx +
                            update.delta.dx / constraints.maxWidth)
                        .clamp(0, 1),
                    (_virtualCursor.dy +
                            update.delta.dy / constraints.maxHeight)
                        .clamp(0, 1),
                  );
                }
                if (mounted) setState(() {});
                session.sendInput({
                  'kind': 'mouse',
                  'type': type,
                  'x': _virtualCursor.dx,
                  'y': _virtualCursor.dy,
                  'button': 'left',
                });
              }

              final videoView = AnimatedBuilder(
                animation: session,
                builder: (_, __) {
                  final frame = session.relayFrame;
                  // 2026-12-12 真机实锤：中继帧已到手机（2.1fps、
                  // 台式机出站 66-95KB/帧、编码管线本地复刻解码
                  // 非黑），画面仍全黑且无解码错误。旧显示路径把
                  // Image.memory 叠在常驻 RTCVideoView 平台视图上，
                  // 平台视图合成/图片缓存任一环都能把帧盖成黑。
                  // 中继显示时只画帧本身：不叠 RTCVideoView，帧字节
                  // 直接 instantiateImageCodec 解码 RawImage 上屏，
                  // 不走 Image.memory 缓存。
                  if (session.showRelayFrame && frame != null) {
                    return _RelayFrameView(
                      frame,
                      width: constraints.maxWidth,
                      height: constraints.maxHeight,
                    );
                  }
                  return RTCVideoView(
                    session.remoteRenderer,
                    objectFit:
                        RTCVideoViewObjectFit.RTCVideoViewObjectFitContain,
                  );
                },
              );
              if (_zoomMode) {
                return InteractiveViewer(
                  minScale: 1,
                  maxScale: 4,
                  child: SizedBox(
                    width: constraints.maxWidth,
                    height: constraints.maxHeight,
                    child: videoView,
                  ),
                );
              }
              return Focus(
                focusNode: _videoFocus,
                autofocus: _keyboardCapture,
                onKeyEvent: _onKeyEvent,
                child: Listener(
                  onPointerDown: (_) => _activePointers++,
                  onPointerUp: (_) => _activePointers--,
                  onPointerCancel: (_) => _activePointers--,
                  onPointerMove: (event) {
                    if (_activePointers < 2) return;
                    _twoFingerAccum += event.delta.dy;
                    if (_twoFingerAccum.abs() > 48) {
                      session.sendInput({
                        'kind': 'mouse',
                        'type': 'wheel',
                        'x': 0.5,
                        'y': 0.5,
                        'deltaY': -_twoFingerAccum / 48,
                        'deltaX': 0,
                      });
                      _twoFingerAccum = 0;
                    }
                  },
                  child: Listener(
                    onPointerSignal: (event) {
                      if (event is! PointerScrollEvent) return;
                      session.sendInput({
                        'kind': 'mouse',
                        'type': 'wheel',
                        'x': event.localPosition.dx / constraints.maxWidth,
                        'y': event.localPosition.dy / constraints.maxHeight,
                        'deltaY': -event.scrollDelta.dy / 100,
                        'deltaX': event.scrollDelta.dx / 100,
                      });
                    },
                    child: GestureDetector(
                      onTapUp: (d) => _touchpadMode
                          ? sendTouchpad('click', null)
                          : sendPointer('click', d.localPosition),
                      onPanStart: (d) => _touchpadMode
                          ? sendTouchpad('down', null)
                          : sendPointer('down', d.localPosition),
                      onPanUpdate: (d) => _touchpadMode
                          ? sendTouchpad('move', d)
                          : sendPointer('move', d.localPosition),
                      onPanEnd: (_) => _touchpadMode
                          ? sendTouchpad('up', null)
                          : sendPointer('up', _lastPointerPos),
                      onPanCancel: () => _touchpadMode
                          ? sendTouchpad('up', null)
                          : sendPointer('up', _lastPointerPos),
                      onSecondaryTapDown: (d) => sendPointer(
                        'down',
                        d.localPosition,
                        button: 'right',
                      ),
                      onSecondaryTapUp: (d) => sendPointer(
                        'up',
                        d.localPosition,
                        button: 'right',
                      ),
                      onTertiaryTapDown: (d) => sendPointer(
                        'down',
                        d.localPosition,
                        button: 'middle',
                      ),
                      onTertiaryTapUp: (d) => sendPointer(
                        'up',
                        d.localPosition,
                        button: 'middle',
                      ),
                      onLongPressStart: (d) => sendPointer(
                        'click',
                        d.localPosition,
                        button: 'right',
                      ),
                      child: SizedBox(
                        width: constraints.maxWidth,
                        height: constraints.maxHeight,
                        child: videoView,
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
        AnimatedBuilder(
          animation: session,
          builder: (_, __) {
            // 直连解码在涨≠上屏：须 renderer 有尺寸才算有画面，
            // 否则黑罩+中继帧显示逻辑互相打架，用户只见黑屏。
            final hasPicture = session.directProvenOnScreen ||
                (session.relayFrame != null && session.relayPictureLive);
            if (session.state == SessionState.connected && hasPicture) {
              return const SizedBox.shrink();
            }
            return Positioned.fill(
              child: ColoredBox(
                color: Colors.black54,
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (session.state != SessionState.failed)
                          const CircularProgressIndicator(),
                        const SizedBox(height: 16),
                        Text(
                          session.state == SessionState.failed
                              ? session.statusText
                              : '正在连接… ${session.statusText}',
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 16,
                          ),
                        ),
                        const SizedBox(height: 16),
                        _GlassButton(
                          label: '断开返回',
                          icon: Icons.call_end_rounded,
                          onPressed: () async {
                            await session.hangUp();
                            if (context.mounted) Navigator.pop(context);
                          },
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        ),
        // 触控板可见光标：虚拟光标位置画箭头+圆环，滑动时跟随。
        if (_touchpadMode && !session.viewOnly)
          Positioned.fill(
            child: IgnorePointer(
              child: Align(
                alignment: Alignment(
                  _virtualCursor.dx * 2 - 1,
                  _virtualCursor.dy * 2 - 1,
                ),
                child: Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: _teal.withValues(alpha: 0.25),
                    border: Border.all(color: _teal, width: 2),
                  ),
                  child: const Icon(
                    Icons.navigation_rounded,
                    color: Colors.white,
                    size: 20,
                  ),
                ),
              ),
            ),
          ),
        if (_touchpadMode && _showMouseButtons && !session.viewOnly) ...[
          Positioned(
            left: 0,
            right: 0,
            bottom: 18,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                _mouseCircleButton('left'),
                const SizedBox(width: 48),
                _mouseCircleButton('right'),
              ],
            ),
          ),
          Positioned(
            right: 10,
            bottom: 90,
            child: Container(
              width: 52,
              padding: const EdgeInsets.symmetric(vertical: 4),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(22),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    tooltip: '向上滚动',
                    constraints: const BoxConstraints(
                      minWidth: _kMinTouch,
                      minHeight: _kMinTouch,
                    ),
                    padding: EdgeInsets.zero,
                    icon: const Icon(
                      Icons.keyboard_arrow_up_rounded,
                      color: Color(0xFF2F7BFF),
                    ),
                    onPressed: () => _sendWheel(3),
                  ),
                  const Icon(Icons.circle, color: Color(0xFF2F7BFF), size: 10),
                  IconButton(
                    tooltip: '向下滚动',
                    constraints: const BoxConstraints(
                      minWidth: _kMinTouch,
                      minHeight: _kMinTouch,
                    ),
                    padding: EdgeInsets.zero,
                    icon: const Icon(
                      Icons.keyboard_arrow_down_rounded,
                      color: Color(0xFF2F7BFF),
                    ),
                    onPressed: () => _sendWheel(-3),
                  ),
                ],
              ),
            ),
          ),
        ],
        if (_showFile)
          Positioned(
            left: 12,
            top: 12,
            width: (MediaQuery.sizeOf(context).width * 0.82).clamp(240, 340),
            child: _GlassCard(
              radius: 20,
              padding: const EdgeInsets.all(16),
              child: AnimatedBuilder(
                animation: session,
                builder: (_, __) => Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        const Expanded(
                          child: Text(
                            '文件传输',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 17,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: '关闭文件面板',
                          constraints: const BoxConstraints(
                            minWidth: _kMinTouch,
                            minHeight: _kMinTouch,
                          ),
                          icon: const Icon(Icons.close_rounded,
                              color: Colors.white),
                          onPressed: () => setState(() => _showFile = false),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Text(
                      !session.isAuthenticated
                          ? '还没连上对方（未完成校验），连上后这里就能发文件。'
                          : session.relayMode
                              ? '当前中继模式：文件走直连通道，可能发不通；失败会在这里/顶部提示，不会假装成功。'
                              : '已连接，可以发送文件；对方确认后接收。',
                      style: TextStyle(
                        color: Colors.white.withValues(alpha: 0.75),
                        fontSize: 14,
                        height: 1.35,
                      ),
                    ),
                    if (session.noticeText.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(
                        session.noticeText,
                        style: const TextStyle(color: _teal, fontSize: 14),
                      ),
                    ],
                    if (session.lastReceivedFilePath.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      SelectableText(
                        '最近收到：${session.lastReceivedFilePath}',
                        style: TextStyle(
                          color: Colors.white.withValues(alpha: 0.65),
                          fontSize: 13,
                        ),
                      ),
                    ],
                    const SizedBox(height: 14),
                    SizedBox(
                      height: 52,
                      child: _GlassButton(
                        label: '选择文件发送',
                        icon: Icons.upload_file_rounded,
                        primary: true,
                        onPressed: session.isAuthenticated ? _sendFile : null,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        if (_showChat)
          Positioned(
            right: 12,
            top: 12,
            bottom: 12,
            width: (MediaQuery.sizeOf(context).width * 0.82).clamp(240, 340),
            child: _GlassCard(
              radius: 20,
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      const Expanded(
                        child: Text(
                          '会话聊天',
                          style: TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                      _GlassButton(
                        label: '关闭',
                        icon: Icons.close_rounded,
                        onPressed: () => setState(() => _showChat = false),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Expanded(
                    child: AnimatedBuilder(
                      animation: session,
                      builder: (_, __) => ListView(
                        children: [
                          for (final entry in session.chatLog)
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 3),
                              child: Text(
                                '${entry.fromRemote ? '对方' : '我'}：${entry.text}',
                                style: TextStyle(
                                  color:
                                      entry.fromRemote ? Colors.white : _teal,
                                ),
                              ),
                            ),
                          if (session.chatLog.isEmpty)
                            Text(
                              '暂无消息',
                              style: TextStyle(
                                color: Colors.white.withValues(alpha: 0.5),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  AnimatedBuilder(
                    animation: session,
                    builder: (_, __) => session.isAuthenticated
                        ? const SizedBox(height: 10)
                        : Padding(
                            padding: const EdgeInsets.only(top: 10),
                            child: Text(
                              '还没连上对方，现在发送会保留文本并提示，不会假装发出。',
                              style: TextStyle(
                                color: Colors.amber.withValues(alpha: 0.9),
                                fontSize: 13,
                              ),
                            ),
                          ),
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: _GlassField(
                          controller: _chatController,
                          label: '消息',
                          icon: Icons.chat_bubble_outline_rounded,
                          onSubmitted: (_) => _sendChat(),
                        ),
                      ),
                      const SizedBox(width: 8),
                      _GlassButton(
                        label: '发送',
                        icon: Icons.send_rounded,
                        primary: true,
                        onPressed: _sendChat,
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildBottomBar(BuildContext context) {
    // 参考 App 底部固定四项工具栏：图标+文字，等宽分布。
    return Container(
      color: Colors.black,
      padding: const EdgeInsets.fromLTRB(8, 2, 8, 6),
      child: Row(
        children: [
          _toolbarItem(
            Icons.grid_view_rounded,
            '展开所有窗口',
            () => _sendCombo('Tab', ['meta']),
          ),
          _toolbarItem(
            Icons.desktop_windows_rounded,
            '显示桌面',
            () => _sendCombo('d', ['meta']),
          ),
          _toolbarItem(
            Icons.keyboard_rounded,
            '键盘',
            () => setState(() => _showKeyboard = true),
          ),
          _toolbarItem(
            Icons.tune_rounded,
            '操作',
            _showOperationSheet,
          ),
        ],
      ),
    );
  }

  Widget _buildKeyboardPanel(BuildContext context) {
    final maxPanelHeight = MediaQuery.sizeOf(context).height * 0.42;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxPanelHeight),
        child: _GlassCard(
          radius: 20,
          padding: const EdgeInsets.all(14),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  const Expanded(
                    child: Text(
                      '键盘',
                      style: TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  _GlassButton(
                    label: '关闭',
                    icon: Icons.close_rounded,
                    onPressed: () => setState(() => _showKeyboard = false),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: _GlassField(
                              controller: _textController,
                              label: '发送文本到对方',
                              icon: Icons.keyboard_rounded,
                              onSubmitted: (_) => _sendText(),
                            ),
                          ),
                          const SizedBox(width: 12),
                          _GlassButton(
                            label: '发送',
                            icon: Icons.send_rounded,
                            primary: true,
                            onPressed: _sendText,
                          ),
                        ],
                      ),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              '物理键盘透传（桌面端：点开后直接敲键盘）',
                              style: TextStyle(
                                color: Colors.white.withValues(alpha: 0.85),
                              ),
                            ),
                          ),
                          Switch(
                            value: _keyboardCapture,
                            activeThumbColor: _teal,
                            onChanged: (v) {
                              setState(() => _keyboardCapture = v);
                              if (v) _videoFocus.requestFocus();
                            },
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (final key in const [
                            'Escape',
                            'Tab',
                            'Enter',
                            'Backspace',
                            'ArrowLeft',
                            'ArrowUp',
                            'ArrowDown',
                            'ArrowRight',
                            'Delete',
                            'Home',
                            'End',
                            'PageUp',
                            'PageDown',
                            'F1',
                            'F2',
                            'F3',
                            'F4',
                            'F5',
                            'F6',
                            'F7',
                            'F8',
                            'F9',
                            'F10',
                            'F11',
                            'F12',
                          ])
                            _GlassButton(
                              label: key,
                              icon: Icons.keyboard_return_rounded,
                              onPressed: () => _sendKey(key),
                            ),
                          _GlassButton(
                            label: 'Ctrl+C',
                            icon: Icons.copy_rounded,
                            onPressed: () => _sendCombo('c', ['ctrl']),
                          ),
                          _GlassButton(
                            label: 'Ctrl+V',
                            icon: Icons.paste_rounded,
                            onPressed: () => _sendCombo('v', ['ctrl']),
                          ),
                          _GlassButton(
                            label: 'Ctrl+Z',
                            icon: Icons.undo_rounded,
                            onPressed: () => _sendCombo('z', ['ctrl']),
                          ),
                          _GlassButton(
                            label: 'Alt+Tab',
                            icon: Icons.tab_rounded,
                            onPressed: () => _sendCombo('Tab', ['alt']),
                          ),
                          _GlassButton(
                            label: 'Win+D',
                            icon: Icons.desktop_windows_rounded,
                            onPressed: () => _sendCombo('d', ['meta']),
                          ),
                          _GlassButton(
                            label: 'Ctrl+Alt+Del',
                            icon: Icons.lock_outline,
                            onPressed: () =>
                                _sendCombo('Delete', ['ctrl', 'alt']),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(
                        '注：Ctrl+Alt+Del 是系统安全组合，锁屏/安全桌面下普通注入无法送达（系统限制）。',
                        style: TextStyle(
                          color: Colors.white.withValues(alpha: 0.55),
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
