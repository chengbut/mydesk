// ignore: deprecated_member_use
import 'package:flutter/cupertino.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'tokens.dart';

/// 自适应组件层：页面逻辑只写一份，内部按平台选官方规范形态。
/// iOS=Cupertino Tab Bar，安卓=M3 NavigationBar（药丸指示器），
/// Windows=NavigationView 风左导航，Mac=Sidebar 风，TV=Leanback 左导航。

class AdaptiveNavItem {
  const AdaptiveNavItem({
    required this.label,
    required this.icon,
    this.selectedIcon,
    this.cupertinoIcon,
  });

  final String label;
  final IconData icon;
  final IconData? selectedIcon;

  /// iOS/macOS 用 CupertinoIcons（SF Symbols 近似），不混 Material 图标。
  final IconData? cupertinoIcon;
}

class AdaptiveScaffold extends StatelessWidget {
  const AdaptiveScaffold({
    super.key,
    required this.items,
    required this.index,
    required this.onChanged,
    required this.body,
  });

  final List<AdaptiveNavItem> items;
  final int index;
  final ValueChanged<int> onChanged;
  final Widget body;

  @override
  Widget build(BuildContext context) {
    final tokens = UiTokens.of(context);
    if (tokens.platform == UiPlatform.ios) {
      return Scaffold(
        body: body,
        bottomNavigationBar: CupertinoTabBar(
          currentIndex: index,
          onTap: onChanged,
          activeColor: tokens.colorScheme.primary,
          inactiveColor: tokens.secondaryLabel,
          items: [
            for (final item in items)
              BottomNavigationBarItem(
                icon: Icon(item.cupertinoIcon ?? item.icon),
                label: item.label,
              ),
          ],
        ),
      );
    }
    if (tokens.platform == UiPlatform.android) {
      return Scaffold(
        body: body,
        bottomNavigationBar: NavigationBar(
          selectedIndex: index,
          onDestinationSelected: onChanged,
          destinations: [
            for (final item in items)
              NavigationDestination(
                icon: Icon(item.icon),
                selectedIcon: Icon(item.selectedIcon ?? item.icon),
                label: item.label,
              ),
          ],
        ),
      );
    }
    // 桌面/TV：左侧导航 + 内容区。Windows NavigationView 风（选中竖条）、
    // Mac Sidebar 风（选中圆角高亮）、TV Leanback（大字+焦点白框）。
    return Scaffold(
      body: Row(
        children: [
          _SideNav(
            tokens: tokens,
            items: items,
            index: index,
            onChanged: onChanged,
          ),
          const VerticalDivider(width: 1),
          Expanded(child: body),
        ],
      ),
    );
  }
}

class _SideNav extends StatelessWidget {
  const _SideNav({
    required this.tokens,
    required this.items,
    required this.index,
    required this.onChanged,
  });

  final UiTokens tokens;
  final List<AdaptiveNavItem> items;
  final int index;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    final scheme = tokens.colorScheme;
    return Container(
      width: tokens.navWidth,
      color: tokens.platform == UiPlatform.macos
          ? scheme.surfaceContainerLow.withValues(alpha: 0.72)
          : scheme.surfaceContainerLow,
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(
                tokens.isTv ? 32 : 20,
                tokens.isTv ? 36 : 24,
                16,
                16,
              ),
              child: Text(
                'mydesk',
                style: TextStyle(
                  fontSize: tokens.isTv ? 28 : 20,
                  fontWeight: FontWeight.bold,
                  color: tokens.label,
                ),
              ),
            ),
            for (var i = 0; i < items.length; i++)
              _SideNavTile(
                tokens: tokens,
                item: items[i],
                selected: i == index,
                autofocus: tokens.isTv && i == index,
                onTap: () => onChanged(i),
              ),
            const Spacer(),
          ],
        ),
      ),
    );
  }
}

class _SideNavTile extends StatefulWidget {
  const _SideNavTile({
    required this.tokens,
    required this.item,
    required this.selected,
    required this.autofocus,
    required this.onTap,
  });

  final UiTokens tokens;
  final AdaptiveNavItem item;
  final bool selected;
  final bool autofocus;
  final VoidCallback onTap;

  @override
  State<_SideNavTile> createState() => _SideNavTileState();
}

class _SideNavTileState extends State<_SideNavTile> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final tokens = widget.tokens;
    final scheme = tokens.colorScheme;
    final isMac = tokens.platform == UiPlatform.macos;
    final selected = widget.selected;
    final bg = selected
        ? (isMac
            ? scheme.primary
            : scheme.surfaceContainerHighest)
        : Colors.transparent;
    final fg = selected && isMac ? Colors.white : tokens.label;
    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: tokens.isTv ? 20 : 12,
        vertical: 3,
      ),
      child: Material(
        color: bg,
        borderRadius: BorderRadius.circular(isMac ? 7 : 6),
        child: InkWell(
          onTap: widget.onTap,
          autofocus: widget.autofocus,
          onFocusChange: (v) => setState(() => _focused = v),
          borderRadius: BorderRadius.circular(isMac ? 7 : 6),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            constraints: BoxConstraints(minHeight: tokens.minTouch + 8),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(isMac ? 7 : 6),
              border: Border.all(
                // TV 焦点白框；桌面焦点主色描边。未聚焦不占视觉。
                color: _focused
                    ? (tokens.isTv ? tokens.label : scheme.primary)
                    : Colors.transparent,
                width: tokens.isTv ? 3 : 2,
              ),
            ),
            child: Row(
              children: [
                // Windows NavigationView 选中竖条指示器。
                Container(
                  width: 3,
                  height: 20,
                  margin: const EdgeInsets.only(left: 4, right: 9),
                  decoration: BoxDecoration(
                    color: selected && !isMac
                        ? scheme.primary
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                Icon(
                  tokens.isApple
                      ? (widget.item.cupertinoIcon ?? widget.item.icon)
                      : (selected
                          ? (widget.item.selectedIcon ?? widget.item.icon)
                          : widget.item.icon),
                  size: tokens.isTv ? 28 : 21,
                  color: fg,
                ),
                const SizedBox(width: 12),
                Text(
                  widget.item.label,
                  style: TextStyle(
                    fontSize: tokens.isTv ? 22 : 15,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                    color: fg,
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

/// 分组卡片：iOS inset grouped 白卡、安卓 M3 filled card、
/// Windows 描边卡、Mac 分组底、TV 大卡。只用语义色。
class AdaptiveCard extends StatelessWidget {
  const AdaptiveCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(20),
    this.radius,
  });

  final Widget child;
  final EdgeInsets padding;
  final double? radius;

  @override
  Widget build(BuildContext context) {
    final tokens = UiTokens.of(context);
    final r = BorderRadius.circular(radius ?? tokens.cardRadius);
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: tokens.cardColor,
        borderRadius: r,
        border: tokens.platform == UiPlatform.windows
            ? Border.all(color: tokens.separator)
            : null,
      ),
      child: child,
    );
  }
}

/// 主/次按钮：primary=Filled（iOS filled、M3 Filled、Fluent accent），
/// 次级=Tonal/Outlined。TV/键盘焦点描边必达。
class AdaptiveButton extends StatefulWidget {
  const AdaptiveButton({
    super.key,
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
  State<AdaptiveButton> createState() => _AdaptiveButtonState();
}

class _AdaptiveButtonState extends State<AdaptiveButton> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final tokens = UiTokens.of(context);
    final scheme = tokens.colorScheme;
    final child = Row(
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Icon(widget.icon, size: tokens.isTv ? 26 : 20),
        const SizedBox(width: 8),
        Flexible(
          child: Text(
            widget.label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
    final style = ButtonStyle(
      minimumSize: WidgetStateProperty.all(Size(72, tokens.minTouch)),
      padding: WidgetStateProperty.all(
        const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
      ),
      shape: WidgetStateProperty.all(
        RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(tokens.controlRadius),
          side: _focused
              ? BorderSide(
                  color: tokens.isTv ? tokens.label : scheme.primary,
                  width: tokens.isTv ? 3 : 2,
                )
              : BorderSide.none,
        ),
      ),
    );
    final button = widget.primary
        ? FilledButton(
            style: style,
            autofocus: widget.autofocus,
            onFocusChange: (v) => setState(() => _focused = v),
            onPressed: widget.onPressed,
            child: child,
          )
        : FilledButton.tonal(
            style: style,
            autofocus: widget.autofocus,
            onFocusChange: (v) => setState(() => _focused = v),
            onPressed: widget.onPressed,
            child: child,
          );
    return Semantics(button: true, label: widget.label, child: button);
  }
}

/// 输入框：iOS 搜索/表单风、M3 filled、Fluent 描边由主题令牌统一。
class AdaptiveField extends StatelessWidget {
  const AdaptiveField({
    super.key,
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
    final tokens = UiTokens.of(context);
    return TextField(
      controller: controller,
      obscureText: obscure,
      keyboardType: keyboardType,
      onSubmitted: onSubmitted,
      style: tokens.body,
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        helperText: helper,
        prefixIcon: Icon(icon, color: tokens.secondaryLabel),
      ),
    );
  }
}

/// 开关：iOS/macOS CupertinoSwitch，其余 Material Switch。
class AdaptiveSwitch extends StatelessWidget {
  const AdaptiveSwitch({
    super.key,
    required this.value,
    required this.onChanged,
  });

  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final tokens = UiTokens.of(context);
    if (tokens.isApple) {
      return CupertinoSwitch(
        value: value,
        activeTrackColor: tokens.success,
        onChanged: onChanged,
      );
    }
    return Switch(value: value, onChanged: onChanged);
  }
}

/// 状态条：状态点+文字，不只靠颜色。连接层/在线状态共用。
class AdaptiveStatusPill extends StatelessWidget {
  const AdaptiveStatusPill({
    super.key,
    required this.text,
    required this.dotColor,
  });

  final String text;
  final Color dotColor;

  @override
  Widget build(BuildContext context) {
    final tokens = UiTokens.of(context);
    return Center(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        decoration: BoxDecoration(
          color: tokens.cardColor,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: tokens.separator),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 9,
              height: 9,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: dotColor,
              ),
            ),
            const SizedBox(width: 10),
            Flexible(
              child: Text(
                text,
                style: TextStyle(
                  color: tokens.label,
                  fontSize: tokens.isTv ? 18 : 14,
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

/// 如实空状态：未连接/未开通不做假入口。
class AdaptiveEmptyState extends StatelessWidget {
  const AdaptiveEmptyState({
    super.key,
    required this.icon,
    required this.title,
    required this.message,
    this.actionLabel,
    this.onAction,
  });

  final IconData icon;
  final String title;
  final String message;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final tokens = UiTokens.of(context);
    return AdaptiveCard(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 36),
      child: Column(
        children: [
          Icon(icon, size: 44, color: tokens.secondaryLabel),
          const SizedBox(height: 14),
          Text(title, style: tokens.sectionTitle, textAlign: TextAlign.center),
          const SizedBox(height: 8),
          Text(message, style: tokens.secondary, textAlign: TextAlign.center),
          if (actionLabel != null && onAction != null) ...[
            const SizedBox(height: 18),
            AdaptiveButton(
              label: actionLabel!,
              icon: Icons.link_rounded,
              primary: true,
              onPressed: onAction,
            ),
          ],
        ],
      ),
    );
  }
}

/// 未开通功能行：禁用态+「未开通」标注，点了不假装能用。
class AdaptiveUnavailableRow extends StatelessWidget {
  const AdaptiveUnavailableRow({
    super.key,
    required this.icon,
    required this.label,
  });

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    final tokens = UiTokens.of(context);
    return Semantics(
      label: '$label，未开通',
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: tokens.minTouch),
        child: Row(
          children: [
            Icon(icon, color: tokens.secondaryLabel),
            const SizedBox(width: 14),
            Expanded(
              child: Text(
                label,
                style: tokens.body.copyWith(color: tokens.secondaryLabel),
              ),
            ),
            Text('未开通', style: tokens.secondary),
          ],
        ),
      ),
    );
  }
}

/// 确认弹窗：iOS/macOS CupertinoAlertDialog，其余 Material AlertDialog
/// （Windows ContentDialog 风由 dialogTheme 圆角/居中近似，未引入 fluent_ui）。
Future<bool> showAdaptiveConfirm(
  BuildContext context, {
  required String title,
  required String content,
  required String confirmLabel,
  String cancelLabel = '取消',
}) async {
  final tokens = UiTokens.of(context);
  if (tokens.isApple) {
    final ok = await showCupertinoDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => CupertinoAlertDialog(
        title: Text(title),
        content: Text(content),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(context, false),
            child: Text(cancelLabel),
          ),
          CupertinoDialogAction(
            isDefaultAction: true,
            onPressed: () => Navigator.pop(context, true),
            child: Text(confirmLabel),
          ),
        ],
      ),
    );
    return ok ?? false;
  }
  final ok = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: Text(content),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: Text(cancelLabel),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: Text(confirmLabel),
        ),
      ],
    ),
  );
  return ok ?? false;
}
