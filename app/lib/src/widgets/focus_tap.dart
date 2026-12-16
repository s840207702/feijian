import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:material_ui/material_ui.dart';

import '../theme.dart';

/// 能用键盘操作的点按区域：Tab 能聚焦，回车 / 空格触发，聚焦时 [builder] 收到 focused = true（画焦点框）。
class FocusTap extends StatefulWidget {
  const FocusTap({super.key, required this.onTap, required this.builder, this.label, this.selected});

  final VoidCallback? onTap;
  final Widget Function(BuildContext context, bool hover, bool focused) builder;
  final String? label;
  final bool? selected;

  @override
  State<FocusTap> createState() => _FocusTapState();
}

class _FocusTapState extends State<FocusTap> {
  bool _hover = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    return Semantics(
      button: true,
      enabled: enabled,
      selected: widget.selected,
      label: widget.label,
      child: FocusableActionDetector(
        enabled: enabled,
        mouseCursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.forbidden,
        onShowHoverHighlight: (v) => setState(() => _hover = v),
        onShowFocusHighlight: (v) => setState(() => _focused = v),
        actions: {ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) => widget.onTap?.call())},
        shortcuts: const {
          SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
        },
        child: GestureDetector(
          onPanStart: isDesktop ? (_) {} : null,
          onTap: widget.onTap,
          child: widget.builder(context, _hover && enabled, _focused),
        ),
      ),
    );
  }
}

/// 只能拖、不能点的区域用：鼠标移上去 [builder] 拿到 hover = true（让它亮起来，告诉你往这里拖），不变手形。
class HoverRegion extends StatefulWidget {
  const HoverRegion({super.key, required this.builder});

  final Widget Function(BuildContext context, bool hover) builder;

  @override
  State<HoverRegion> createState() => _HoverRegionState();
}

class _HoverRegionState extends State<HoverRegion> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) => MouseRegion(
    onEnter: (_) => setState(() => _hover = true),
    onExit: (_) => setState(() => _hover = false),
    child: widget.builder(context, _hover),
  );
}
