// ignore: deprecated_member_use
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

/// 界面平台：各端严格按官方规范（docs/ui-platform-spec.md）。
/// iOS/macOS=Apple HIG，安卓=Material 3，Windows=Fluent/商店，
/// TV=Leanback。TV 由 CI --dart-define=TV=true 构建，与 main.dart 同标记。
enum UiPlatform { ios, android, windows, macos, tv, other }

const bool kUiTvBuild = bool.fromEnvironment('TV');

UiPlatform detectUiPlatform() {
  if (kUiTvBuild) return UiPlatform.tv;
  return switch (defaultTargetPlatform) {
    TargetPlatform.iOS => UiPlatform.ios,
    TargetPlatform.android => UiPlatform.android,
    TargetPlatform.windows => UiPlatform.windows,
    TargetPlatform.macOS => UiPlatform.macos,
    _ => UiPlatform.other,
  };
}

/// 平台令牌：语义一致、取值按端。颜色只用系统语义色，
/// 深浅色跟随系统，禁止写死深色/自创渐变（远控视频区除外）。
class UiTokens {
  const UiTokens(this.platform, this.brightness, this.colorScheme);

  factory UiTokens.of(BuildContext context) {
    final theme = Theme.of(context);
    return UiTokens(detectUiPlatform(), theme.brightness, theme.colorScheme);
  }

  final UiPlatform platform;
  final Brightness brightness;
  final ColorScheme colorScheme;

  bool get isApple =>
      platform == UiPlatform.ios || platform == UiPlatform.macos;
  bool get isMobile =>
      platform == UiPlatform.ios || platform == UiPlatform.android;
  bool get isDesktop =>
      platform == UiPlatform.windows ||
      platform == UiPlatform.macos ||
      platform == UiPlatform.other;
  bool get isTv => platform == UiPlatform.tv;
  bool get dark => brightness == Brightness.dark;

  /// 页边距：iOS/安卓 16、桌面 24、TV 48（过扫描安全区）。
  double get pagePadding => switch (platform) {
        UiPlatform.tv => 48,
        UiPlatform.windows || UiPlatform.macos || UiPlatform.other => 24,
        _ => 16,
      };

  /// 卡片圆角：iOS/macOS 12、安卓 M3 16、Windows 8、TV 12。
  double get cardRadius => switch (platform) {
        UiPlatform.android => 16,
        UiPlatform.windows => 8,
        _ => 12,
      };

  /// 控件圆角：按钮/输入框。Windows 4、iOS 10、安卓 12。
  double get controlRadius => switch (platform) {
        UiPlatform.windows => 4,
        UiPlatform.ios || UiPlatform.macos => 10,
        _ => 12,
      };

  /// 最小触控/点击目标：iOS 44pt、安卓 48dp、桌面 40、TV 焦点区 56。
  double get minTouch => switch (platform) {
        UiPlatform.android => 48,
        UiPlatform.tv => 56,
        UiPlatform.windows || UiPlatform.macos || UiPlatform.other => 40,
        _ => 44,
      };

  /// 左侧导航宽度（桌面/TV）。
  double get navWidth => isTv ? 240 : 220;

  Color get label => colorScheme.onSurface;
  Color get secondaryLabel => colorScheme.onSurfaceVariant;
  Color get separator => colorScheme.outlineVariant;
  Color get cardColor => isApple
      ? (dark ? const Color(0xFF1C1C1E) : Colors.white)
      : colorScheme.surfaceContainerLow;
  Color get groupedBackground => isApple
      ? (dark ? Colors.black : const Color(0xFFF2F2F7))
      : colorScheme.surface;

  /// 状态语义色：在线绿/警告橙/危险红，各端系统色。
  Color get success => dark ? const Color(0xFF30D158) : const Color(0xFF34C759);
  Color get warning => dark ? const Color(0xFFFF9F0A) : const Color(0xFFFF9500);
  Color get danger => colorScheme.error;

  /// 大标题字阶：iOS 34、安卓 28、桌面 24/22、TV 32。
  TextStyle get largeTitle => TextStyle(
        fontSize: switch (platform) {
          UiPlatform.ios => 34,
          UiPlatform.tv => 32,
          UiPlatform.android => 28,
          UiPlatform.macos => 22,
          _ => 24,
        },
        fontWeight: FontWeight.bold,
        letterSpacing: isApple ? -0.5 : 0,
        color: label,
      );

  TextStyle get sectionTitle => TextStyle(
        fontSize: isTv ? 22 : 17,
        fontWeight: FontWeight.w600,
        color: label,
      );

  TextStyle get body => TextStyle(
        fontSize: switch (platform) {
          UiPlatform.tv => 20,
          UiPlatform.macos => 13,
          UiPlatform.windows => 14,
          UiPlatform.ios => 17,
          _ => 16,
        },
        color: label,
      );

  TextStyle get secondary => TextStyle(
        fontSize: isTv ? 17 : 13,
        color: secondaryLabel,
        height: 1.35,
      );

  /// 设备码等宽数字大字。
  TextStyle get deviceCode => TextStyle(
        fontSize: isTv ? 52 : 40,
        fontWeight: FontWeight.bold,
        letterSpacing: 2,
        fontFeatures: const [FontFeature.tabularFigures()],
        color: label,
      );
}

Color _seedFor(UiPlatform platform) => switch (platform) {
      // iOS/macOS 系统蓝；Windows 系统强调蓝；安卓种子蓝生成 M3 色板
      // （动态取色需额外包，未引入前用种子蓝，不冒充 Material You）。
      UiPlatform.ios || UiPlatform.macos => const Color(0xFF007AFF),
      UiPlatform.windows => const Color(0xFF0067C0),
      _ => const Color(0xFF0B57D0),
    };

/// 按平台+深浅色生成主题。字体只用系统字体：
/// iOS/macOS SF Pro、安卓 Roboto、Windows Segoe UI Variable。
ThemeData buildUiTheme(UiPlatform platform, Brightness brightness) {
  final scheme = ColorScheme.fromSeed(
    seedColor: _seedFor(platform),
    brightness: brightness,
  );
  final tokens = UiTokens(platform, brightness, scheme);
  final radius = BorderRadius.circular(tokens.controlRadius);
  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    fontFamily: platform == UiPlatform.windows ? 'Segoe UI Variable' : null,
    scaffoldBackgroundColor: tokens.groupedBackground,
    focusColor: scheme.primary.withValues(alpha: 0.24),
    dividerTheme: DividerThemeData(color: scheme.outlineVariant, space: 1),
    cardTheme: CardThemeData(
      color: tokens.cardColor,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(tokens.cardRadius),
        side: platform == UiPlatform.windows
            ? BorderSide(color: scheme.outlineVariant)
            : BorderSide.none,
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: tokens.isApple
          ? (tokens.dark
              ? const Color(0xFF1C1C1E)
              : const Color(0xFFE3E3E8).withValues(alpha: 0.6))
          : scheme.surfaceContainerHighest,
      border: OutlineInputBorder(
        borderRadius: radius,
        borderSide: BorderSide.none,
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: radius,
        borderSide: BorderSide.none,
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: radius,
        borderSide: BorderSide(color: scheme.primary, width: 1.6),
      ),
      contentPadding:
          const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: Size(72, tokens.minTouch),
        shape: RoundedRectangleBorder(borderRadius: radius),
        textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        minimumSize: Size(72, tokens.minTouch),
        shape: RoundedRectangleBorder(borderRadius: radius),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        minimumSize: Size(64, tokens.minTouch),
        shape: RoundedRectangleBorder(borderRadius: radius),
      ),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected)
            ? Colors.white
            : scheme.outline,
      ),
      trackColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected)
            ? (tokens.isApple ? tokens.success : scheme.primary)
            : scheme.surfaceContainerHighest,
      ),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: scheme.surfaceContainer,
      indicatorColor: scheme.secondaryContainer,
      labelTextStyle: WidgetStateProperty.all(
        const TextStyle(fontSize: 12, fontWeight: FontWeight.w500),
      ),
    ),
    chipTheme: ChipThemeData(
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(tokens.controlRadius),
      ),
      side: BorderSide(color: scheme.outlineVariant),
    ),
    dialogTheme: DialogThemeData(
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(tokens.cardRadius + 4),
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(tokens.controlRadius),
      ),
    ),
    cupertinoOverrideTheme: CupertinoThemeData(
      brightness: brightness,
      primaryColor: scheme.primary,
      scaffoldBackgroundColor: tokens.groupedBackground,
      barBackgroundColor: tokens.dark
          ? const Color(0xCC1C1C1E)
          : const Color(0xCCF6F6F6),
    ),
  );
}
