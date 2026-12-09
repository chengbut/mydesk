import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:ui' show ImageFilter;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'services/device_identity.dart';
import 'services/diary_log.dart';
import 'services/peer_session.dart';
import 'services/quality_settings.dart';
import 'services/signaling.dart';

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
const kAppVersion = '0.1.4';

/// 宽屏（TV/大屏）判定：>900dp 或 TV 版构建时放大字号与间距，
/// 遥控焦点在大屏上更易看清。
bool _isWide(BuildContext context) =>
    kIsTvBuild || MediaQuery.sizeOf(context).width > 900;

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
          filter: ImageFilter.blur(sigmaX: 22, sigmaY: 22),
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
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: wide ? 24 : 18,
              vertical: wide ? 18 : 14,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(widget.icon, size: wide ? 24 : 20, color: Colors.white),
                SizedBox(width: wide ? 10 : 8),
                Text(
                  widget.label,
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
  const _SavedDevice({required this.id, required this.password, this.name = ''});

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
  final _remoteIdController = TextEditingController();
  final _remotePasswordController = TextEditingController();
  final _signalingController =
      TextEditingController(text: 'ws://192.168.31.123:8080,ws://192.168.31.122:8080');
  String? _onlineError;
  bool _diaryEnabled = false;
  String _diaryStatus = '';
  final _diaryRepoController = TextEditingController(text: DiaryLog.defaultRepo);
  final _diaryTokenController = TextEditingController();
  QualityPreset _qualityPreset = QualitySettings.defaultPreset;
  List<_SavedDevice> _savedDevices = const [];

  bool get _isIOS => !kIsWeb && Platform.isIOS;

  @override
  void initState() {
    super.initState();
    _bootstrap();
  }

  Future<void> _bootstrap() async {
    final identity = await DeviceIdentity.load();
    final qualityPreset = await QualitySettings.load();
    final diary = await DiaryLog.instance.settings();
    _diaryEnabled = diary.enabled;
    final prefs = await SharedPreferences.getInstance();
    _savedDevices = (prefs.getStringList('saved_devices') ?? const [])
        .map(_SavedDevice.decode)
        .whereType<_SavedDevice>()
        .toList();
    _diaryRepoController.text = diary.repo;
    _diaryTokenController.text = diary.token;
    if (!mounted) return;
    setState(() {
      _identity = identity;
      _qualityPreset = qualityPreset;
    });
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

  Future<PeerSession> _ensureSession() async {
    if (_session != null) return _session!;
    final session = PeerSession(
      identity: _identity!,
      signaling: WebSocketSignaling(_signalingController.text.trim()),
    );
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

  Future<void> _removeDevice(_SavedDevice device) async {
    setState(
      () => _savedDevices =
          _savedDevices.where((d) => d.id != device.id).toList(),
    );
    await _persistSavedDevices();
  }

  Future<void> _connectSaved(_SavedDevice device) async {
    _remoteIdController.text = device.id;
    _remotePasswordController.text = device.password;
    await _connect();
  }

  Future<void> _connect() async {
    final session = await _ensureSession();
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
      MaterialPageRoute(builder: (_) => RemotePage(session: session)),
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
                                  color:
                                      Colors.white.withValues(alpha: 0.45),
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
                                    color:
                                        Colors.white.withValues(alpha: 0.65),
                                    fontSize: wide ? 17 : 14,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                        const SizedBox(height: 28),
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
                                    onPressed: () => Clipboard.setData(
                                      ClipboardData(text: identity.deviceId),
                                    ),
                                  ),
                                  _GlassButton(
                                    label: identity.hasPassword
                                        ? '修改密码'
                                        : '设置密码',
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
                                for (final device in _savedDevices) ...[
                                  const Divider(color: Colors.white24),
                                  _DeviceRow(
                                    name: device.displayName,
                                    subtitle: device.formattedId,
                                    dotColor: Colors.grey,
                                    statusText: '状态未知，连接时检测',
                                    onConnect: () => _connectSaved(device),
                                    onRemove: () => _removeDevice(device),
                                  ),
                                ],
                            ],
                          ),
                        ),
                        SizedBox(height: cardGap),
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
                                helper:
                                    '自动依次尝试台式机信令地址（.123/.122）',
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
                                '画质（本机被连接共享时生效）',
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
                                      label: Text(
                                        '${preset.label} '
                                        '${preset.width}×${preset.height}',
                                      ),
                                      selected: _qualityPreset == preset,
                                      onSelected: (_) =>
                                          _selectQuality(preset),
                                      selectedColor:
                                          _teal.withValues(alpha: 0.35),
                                      backgroundColor: Colors.white
                                          .withValues(alpha: 0.08),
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
                                      '同步剪贴板（连接校验通过后生效）',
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
                            ],
                          ),
                        ),
                        const SizedBox(height: 14),
                        _GlassCard(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              const Text('日志自动上报', style: TextStyle(color: Colors.white, fontSize: 19, fontWeight: FontWeight.bold)),
                              SwitchListTile(
                                contentPadding: EdgeInsets.zero,
                                title: const Text('失败自动上报到私有仓 issue', style: TextStyle(color: Colors.white)),
                                value: _diaryEnabled,
                                activeThumbColor: _teal,
                                onChanged: (v) async { setState(() => _diaryEnabled = v); await DiaryLog.instance.saveSettings(enabled: v, repo: _diaryRepoController.text, token: _diaryTokenController.text); },
                              ),
                              _GlassField(controller: _diaryRepoController, label: '上报仓库', hint: 'owner/repo', icon: Icons.folder_outlined),
                              const SizedBox(height: 12),
                              _GlassField(controller: _diaryTokenController, label: '上报令牌（只存本机，不内置）', icon: Icons.key_outlined, obscure: true),
                              const SizedBox(height: 12),
                              _GlassButton(label: '保存并立即上报日志', icon: Icons.upload_rounded, onPressed: () async {
                                await DiaryLog.instance.saveSettings(enabled: _diaryEnabled, repo: _diaryRepoController.text, token: _diaryTokenController.text);
                                final r = await DiaryLog.instance.upload('手动上报');
                                if (mounted) setState(() => _diaryStatus = r);
                              }),
                              if (_diaryStatus.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 10), child: Text(_diaryStatus, style: const TextStyle(color: Colors.white70))),
                            ],
                          ),
                        ),
                        SizedBox(height: cardGap),
                        if (_session != null)
                          AnimatedBuilder(
                            animation: _session!,
                            builder: (_, __) {
                              final session = _session!;
                              final dotColor = switch (
                                  session.signalingState) {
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
                                ],
                              );
                            },
                          )
                        else if (_onlineError != null)
                          _StatusPill(
                            text: _onlineError!,
                            dotColor: Colors.redAccent,
                          ),
                        const SizedBox(height: 18),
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
                                      ? 'iOS 说明：可以观看和控制其他设备，也可以广播共享本机屏幕；受系统限制，iOS 不能被远程控制。'
                                      : '说明：P2P 直连优先，画面不经服务器；打洞失败时可在代码中配置 TURN 中继。',
                                  style: TextStyle(
                                    color:
                                        Colors.white.withValues(alpha: 0.68),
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

/// 设备列表一行：图标 + 名称/设备号 + 在线状态点 + 一键连接。
class _DeviceRow extends StatelessWidget {
  const _DeviceRow({
    required this.name,
    required this.subtitle,
    required this.dotColor,
    required this.statusText,
    this.onConnect,
    this.onRemove,
  });

  final String name;
  final String subtitle;
  final Color dotColor;
  final String statusText;
  final VoidCallback? onConnect;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Container(
          width: 46,
          height: 46,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            color: Colors.white.withValues(alpha: 0.10),
            border: Border.all(color: Colors.white.withValues(alpha: 0.22)),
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
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 3),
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
                  Flexible(
                    child: Text(
                      '$subtitle · $statusText',
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: Colors.white.withValues(alpha: 0.62),
                        fontSize: 13,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        if (onConnect != null) ...[
          const SizedBox(width: 10),
          _GlassButton(
            label: '连接',
            icon: Icons.link_rounded,
            primary: true,
            onPressed: onConnect,
          ),
        ],
        if (onRemove != null)
          IconButton(
            tooltip: '删除设备',
            icon: const Icon(Icons.delete_outline_rounded),
            color: Colors.white70,
            onPressed: onRemove,
          ),
      ],
    );
  }
}

class RemotePage extends StatefulWidget {
  const RemotePage({super.key, required this.session});

  final PeerSession session;

  @override
  State<RemotePage> createState() => _RemotePageState();
}

class _RemotePageState extends State<RemotePage> {
  final _textController = TextEditingController();
  bool _showKeyboard = false;

  /// 最近一次指针位置：pan 结束/手势取消时没有位置参数，
  /// 靠它补发 up，避免远端左键按下后不释放。
  Offset _lastPointerPos = Offset.zero;

  PeerSession get session => widget.session;

  @override
  void dispose() {
    _textController.dispose();
    super.dispose();
  }

  void _sendText() {
    final text = _textController.text;
    if (text.isEmpty) return;
    // 软键盘文本按 Unicode 直接输入（协议 kind: 'text'）。
    session.sendInput({'kind': 'text', 'text': text});
    _textController.clear();
  }

  void _sendKey(String key) {
    session.sendInput({'kind': 'key', 'type': 'press', 'key': key});
  }

  void _sendMouseButton(String button) {
    // 工具栏虚拟鼠标键：在最近一次指针位置单击。
    final size = MediaQuery.sizeOf(context);
    session.sendInput({
      'kind': 'mouse',
      'type': 'click',
      'x': size.width == 0 ? 0.5 : _lastPointerPos.dx / size.width,
      'y': size.height == 0 ? 0.5 : _lastPointerPos.dy / size.height,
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
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          Positioned.fill(
            child: LayoutBuilder(
              builder: (context, constraints) {
                void sendPointer(
                  String type,
                  Offset pos, {
                  String button = 'left',
                }) {
                  _lastPointerPos = pos;
                  session.sendInput({
                    'kind': 'mouse',
                    'type': type,
                    'x': pos.dx / constraints.maxWidth,
                    'y': pos.dy / constraints.maxHeight,
                    'button': button,
                  });
                }

                return Listener(
                  onPointerSignal: (event) {
                    if (event is! PointerScrollEvent) return;
                    // Flutter scrollDelta 正 dy 为向下滚；协议 deltaY
                    // 正为向上滚（格数），故取负并按约 100 逻辑像素一格换算。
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
                    // tap 用 click 一次发完；拖动才 down/move/up，
                    // 避免 tap 与 pan 抢手势时误发 up 或左键不释放。
                    onTapUp: (d) => sendPointer('click', d.localPosition),
                    onPanStart: (d) => sendPointer('down', d.localPosition),
                    onPanUpdate: (d) => sendPointer('move', d.localPosition),
                    onPanEnd: (_) => sendPointer('up', _lastPointerPos),
                    onPanCancel: () => sendPointer('up', _lastPointerPos),
                    // 桌面右键 / 中键。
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
                    // 触屏长按 = 右键单击（tap 此时未发出左键，无需释放）。
                    onLongPressStart: (d) => sendPointer(
                      'click',
                      d.localPosition,
                      button: 'right',
                    ),
                    child: RTCVideoView(
                      session.remoteRenderer,
                      objectFit:
                          RTCVideoViewObjectFit.RTCVideoViewObjectFitContain,
                    ),
                  ),
                );
              },
            ),
          ),
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: _GlassCard(
                radius: 24,
                padding:
                    const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
                child: Row(
                  children: [
                    AnimatedBuilder(
                      animation: session,
                      builder: (_, __) {
                        final dotColor = switch (session.signalingState) {
                          SignalingConnectionState.connected => _teal,
                          SignalingConnectionState.reconnecting => Colors.amber,
                          SignalingConnectionState.disconnected =>
                            Colors.redAccent,
                        };
                        return Container(
                          width: 9,
                          height: 9,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: dotColor,
                            boxShadow: [
                              BoxShadow(
                                color: dotColor,
                                blurRadius: 10,
                                spreadRadius: 1,
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: AnimatedBuilder(
                        animation: session,
                        builder: (_, __) => Text(
                          '${session.statusText} · '
                          '${session.signalingStatusText}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    _GlassButton(
                      label: '键盘',
                      icon: Icons.keyboard_rounded,
                      onPressed: () =>
                          setState(() => _showKeyboard = !_showKeyboard),
                    ),
                    const SizedBox(width: 12),
                    _GlassButton(
                      label: '断开',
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
          if (!_showKeyboard)
            Positioned(
              left: 16,
              right: 16,
              bottom: 16,
              child: SafeArea(
                child: Center(
                  child: _GlassCard(
                    radius: 999,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      alignment: WrapAlignment.center,
                      children: [
                        _GlassButton(
                          label: '左键',
                          icon: Icons.mouse_rounded,
                          onPressed: () => _sendMouseButton('left'),
                        ),
                        _GlassButton(
                          label: '右键',
                          icon: Icons.mouse_outlined,
                          onPressed: () => _sendMouseButton('right'),
                        ),
                        _GlassButton(
                          label: '滚轮上',
                          icon: Icons.keyboard_arrow_up_rounded,
                          onPressed: () => _sendWheel(3),
                        ),
                        _GlassButton(
                          label: '滚轮下',
                          icon: Icons.keyboard_arrow_down_rounded,
                          onPressed: () => _sendWheel(-3),
                        ),
                        _GlassButton(
                          label: '键盘',
                          icon: Icons.keyboard_rounded,
                          primary: true,
                          onPressed: () =>
                              setState(() => _showKeyboard = true),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          if (_showKeyboard)
            Positioned(
              left: 16,
              right: 16,
              bottom: 16,
              child: SafeArea(
                child: _GlassCard(
                  radius: 24,
                  padding: const EdgeInsets.all(14),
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
                          ])
                            _GlassButton(
                              label: key,
                              icon: Icons.keyboard_return_rounded,
                              onPressed: () => _sendKey(key),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
