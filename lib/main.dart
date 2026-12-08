import 'dart:io' show Platform;
import 'dart:ui' show ImageFilter;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'services/device_identity.dart';
import 'services/peer_session.dart';
import 'services/signaling.dart';

void main() => runApp(const MyDeskApp());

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
        useMaterial3: true,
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

class _GlassButton extends StatelessWidget {
  const _GlassButton({
    required this.label,
    required this.icon,
    required this.onPressed,
    this.primary = false,
  });

  final String label;
  final IconData icon;
  final VoidCallback? onPressed;
  final bool primary;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(18);
    return Container(
      decoration: BoxDecoration(
        borderRadius: radius,
        gradient: primary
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
          color: Colors.white.withValues(alpha: primary ? 0.45 : 0.25),
        ),
        boxShadow: primary
            ? [
                BoxShadow(
                  color: _teal.withValues(alpha: 0.35),
                  blurRadius: 24,
                  offset: const Offset(0, 10),
                ),
              ]
            : null,
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onPressed,
          borderRadius: radius,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 20, color: Colors.white),
                const SizedBox(width: 8),
                Text(
                  label,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 16,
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
  });

  final TextEditingController controller;
  final String label;
  final IconData icon;
  final String? hint;
  final String? helper;
  final bool obscure;
  final TextInputType? keyboardType;

  @override
  Widget build(BuildContext context) {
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
      style: const TextStyle(color: Colors.white, fontSize: 16),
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
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 18, vertical: 18),
        border: border(Colors.white.withValues(alpha: 0.18)),
        enabledBorder: border(Colors.white.withValues(alpha: 0.18)),
        focusedBorder: border(_teal.withValues(alpha: 0.85), 1.6),
      ),
    );
  }
}

class _StatusPill extends StatelessWidget {
  const _StatusPill({required this.text});

  final String text;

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
              decoration: const BoxDecoration(
                shape: BoxShape.circle,
                color: _teal,
                boxShadow: [
                  BoxShadow(color: _teal, blurRadius: 10, spreadRadius: 1),
                ],
              ),
            ),
            const SizedBox(width: 10),
            Flexible(
              child: Text(
                text,
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.88),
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
      TextEditingController(text: 'ws://192.168.31.122:8080');
  String? _onlineError;

  bool get _isIOS => !kIsWeb && Platform.isIOS;

  @override
  void initState() {
    super.initState();
    _bootstrap();
  }

  Future<void> _bootstrap() async {
    final identity = await DeviceIdentity.load();
    if (!mounted) return;
    setState(() => _identity = identity);
    // 启动即注册上线等待被连，不用先手动点连接。
    try {
      await _ensureSession();
    } catch (e) {
      if (!mounted) return;
      setState(() => _onlineError = '信令连接失败：$e');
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

  Future<void> _connect() async {
    final session = await _ensureSession();
    await session.connectTo(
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
    return Scaffold(
      body: _GlassBackground(
        child: SafeArea(
          child: identity == null
              ? const Center(
                  child: CircularProgressIndicator(color: _teal),
                )
              : Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 580),
                    child: ListView(
                      padding: const EdgeInsets.fromLTRB(20, 24, 20, 32),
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
                                const Text(
                                  'mydesk',
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontSize: 30,
                                    fontWeight: FontWeight.bold,
                                    letterSpacing: 0.5,
                                  ),
                                ),
                                Text(
                                  'P2P 远程观看与操作',
                                  style: TextStyle(
                                    color:
                                        Colors.white.withValues(alpha: 0.65),
                                    fontSize: 14,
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
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 46,
                                  fontWeight: FontWeight.bold,
                                  letterSpacing: 2,
                                  shadows: [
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
                        const SizedBox(height: 20),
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
                              const SizedBox(height: 20),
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
                                    '默认已填台式机信令地址 ws://192.168.31.122:8080',
                                icon: Icons.hub_outlined,
                              ),
                              const SizedBox(height: 20),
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
                        const SizedBox(height: 20),
                        if (_session != null)
                          AnimatedBuilder(
                            animation: _session!,
                            builder: (_, __) => _StatusPill(
                              text: '状态：${_session!.statusText}',
                            ),
                          )
                        else if (_onlineError != null)
                          _StatusPill(text: _onlineError!),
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

class RemotePage extends StatelessWidget {
  const RemotePage({super.key, required this.session});

  final PeerSession session;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          Positioned.fill(
            child: LayoutBuilder(
              builder: (context, constraints) {
                void sendPointer(String type, Offset pos) {
                  session.sendInput({
                    'kind': 'mouse',
                    'type': type,
                    'x': pos.dx / constraints.maxWidth,
                    'y': pos.dy / constraints.maxHeight,
                  });
                }

                return GestureDetector(
                  onTapDown: (d) => sendPointer('down', d.localPosition),
                  onTapUp: (d) => sendPointer('up', d.localPosition),
                  onPanUpdate: (d) => sendPointer('move', d.localPosition),
                  child: RTCVideoView(
                    session.remoteRenderer,
                    objectFit:
                        RTCVideoViewObjectFit.RTCVideoViewObjectFitContain,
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
                    Container(
                      width: 9,
                      height: 9,
                      decoration: const BoxDecoration(
                        shape: BoxShape.circle,
                        color: _teal,
                        boxShadow: [
                          BoxShadow(
                            color: _teal,
                            blurRadius: 10,
                            spreadRadius: 1,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: AnimatedBuilder(
                        animation: session,
                        builder: (_, __) => Text(
                          session.statusText,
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
        ],
      ),
    );
  }
}
