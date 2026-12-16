import 'dart:ui' as ui;

import 'package:flutter/services.dart' show KeyDownEvent, LogicalKeyboardKey;
import 'package:material_ui/material_ui.dart';

import '../theme.dart';
import 'focus_tap.dart';

/// 5.0 统一的对话框样式：白色圆角面板、带语气图标的标题、统一的按钮和设置分组。
///
/// 字号与主界面一致按 4.0 在 150% 缩放下的观感取值：标题 19、正文 16、说明 14、按钮 15.5。

/// 对话框用到的颜色（中性色偏冷一点，比纯灰更干净）。
abstract final class FjInk {
  static const title = Color(0xFF1F2329);
  static const body = Color(0xFF4E5969);
  static const caption = Color(0xFF86909C);
  static const line = Color(0xFFE5E6EB);
  static const fill = Color(0xFFF7F8FA);
  static const fillHover = Color(0xFFF2F3F5);
  static const fillPressed = Color(0xFFE5E6EB);
  static const success = Color(0xFF00B42A);
  static const warning = Color(0xFFFF7D00);
  static const danger = Color(0xFFF53F3F);
  static const dangerHover = Color(0xFFD9363A);
}

abstract final class FjType {
  static const title = TextStyle(fontSize: 19, fontWeight: FontWeight.w700, color: FjInk.title, height: 1.3);
  static const subtitle = TextStyle(fontSize: 14, color: FjInk.caption, height: 1.4);
  static const body = TextStyle(fontSize: 16, color: FjInk.body, height: 1.65);
  static const label = TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600, color: FjInk.title);
  static const caption = TextStyle(fontSize: 13.5, color: FjInk.caption, height: 1.4);
  static const button = TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600);
}

/// 语气：决定标题前的图标和颜色。
enum FjTone {
  info(FjColors.purple, Icons.info_rounded),
  success(FjInk.success, Icons.check_circle_rounded),
  warning(FjInk.warning, Icons.warning_rounded),
  error(FjInk.danger, Icons.error_rounded),
  question(FjColors.purple, Icons.help_rounded);

  const FjTone(this.color, this.icon);
  final Color color;
  final IconData icon;
}

/// 打开对话框：淡入 + 轻微放大，背后的窗口轻度模糊。
Future<T?> showFjDialog<T>(BuildContext context, {required WidgetBuilder builder, bool dismissible = true}) {
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: dismissible,
    barrierLabel: '关闭',
    barrierColor: const Color(0x38000000),
    transitionDuration: const Duration(milliseconds: 180),
    pageBuilder: (context, _, _) => Builder(builder: builder),
    transitionBuilder: (context, animation, _, child) {
      final t = CurvedAnimation(parent: animation, curve: Curves.easeOutCubic, reverseCurve: Curves.easeInCubic);
      return AnimatedBuilder(
        animation: t,
        builder: (context, child) => BackdropFilter(
          filter: ui.ImageFilter.blur(sigmaX: 5 * t.value, sigmaY: 5 * t.value),
          child: Opacity(
            opacity: t.value,
            child: Transform.scale(scale: 0.96 + 0.04 * t.value, child: child),
          ),
        ),
        child: child,
      );
    },
  );
}

/// 对话框面板。[onEnter] 不为空时回车触发（一般是主按钮）。
class FjDialog extends StatelessWidget {
  const FjDialog({
    super.key,
    this.width = 420,
    required this.children,
    this.onEnter,
    this.padding = const EdgeInsets.fromLTRB(24, 22, 24, 20),
  });

  final double width;
  final List<Widget> children;
  final VoidCallback? onEnter;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    return Dialog(
      backgroundColor: Colors.white,
      surfaceTintColor: Colors.transparent,
      elevation: 18,
      shadowColor: const Color(0x40000000),
      insetPadding: const EdgeInsets.all(18),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: const BorderSide(color: Color(0x0F000000)),
      ),
      // 只是听回车键，不是一个能 Tab 到的位置（不然 Tab 会先停在看不见的地方）。
      child: Focus(
        skipTraversal: true,
        onKeyEvent: (node, event) {
          if (onEnter != null &&
              event is KeyDownEvent &&
              (event.logicalKey == LogicalKeyboardKey.enter || event.logicalKey == LogicalKeyboardKey.numpadEnter)) {
            onEnter!();
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: width),
          child: SingleChildScrollView(
            padding: padding,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: children,
            ),
          ),
        ),
      ),
    );
  }
}

/// 标题行：可选的语气图标（浅色圆底）+ 标题 + 副标题。
class FjDialogHeader extends StatelessWidget {
  const FjDialogHeader(
    this.title, {
    super.key,
    this.subtitle,
    this.subtitleMaxLines,
    this.tone,
    this.icon,
    this.bottom = 16,
  });

  final String title;
  final String? subtitle;

  /// 副标题最多几行，超出用省略号；为空时不限。副标题里放文件名这类长短不定的内容时要给，免得把对话框撑高。
  final int? subtitleMaxLines;
  final FjTone? tone;

  /// 用线条图标代替语气图标（紫色，5.1 起代替 emoji），放在同样的浅色圆底里。
  final IconData? icon;
  final double bottom;

  @override
  Widget build(BuildContext context) {
    final color = tone?.color ?? FjColors.purple;
    final badge = tone != null || icon != null
        ? Container(
            width: 38,
            height: 38,
            alignment: Alignment.center,
            decoration: BoxDecoration(color: color.withValues(alpha: 0.10), shape: BoxShape.circle),
            child: Icon(icon ?? tone!.icon, size: 21, color: color),
          )
        : null;
    return Padding(
      padding: EdgeInsets.only(bottom: bottom),
      child: Row(
        children: [
          if (badge != null) ...[badge, const SizedBox(width: 12)],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: FjType.title),
                if (subtitle != null) ...[
                  const SizedBox(height: 2),
                  Text(
                    subtitle!,
                    maxLines: subtitleMaxLines,
                    overflow: subtitleMaxLines == null ? null : TextOverflow.ellipsis,
                    style: FjType.subtitle,
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 正文（可选中复制，报错时方便发给别人看）。
class FjDialogBody extends StatelessWidget {
  const FjDialogBody(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => SelectableText(text, style: FjType.body);
}

enum FjActionKind { primary, secondary, danger }

/// 对话框底部的按钮。
class FjAction {
  const FjAction(this.label, this.onPressed, {this.kind = FjActionKind.primary, this.autofocus, this.enterKey = true});

  const FjAction.secondary(this.label, this.onPressed, {this.autofocus, this.enterKey = true})
    : kind = FjActionKind.secondary;

  final String label;
  final VoidCallback? onPressed;
  final FjActionKind kind;

  /// 打开对话框时键盘焦点是否落在这个按钮上（与 Qt 对话框一样，空格 / 回车按下有焦点的按钮）。
  /// 为 null 时由 [FjDialogActions] 决定：默认落在最右边的按钮。
  final bool? autofocus;

  /// 有焦点时回车是否按下这个按钮；为 false 时回车交给对话框（例如水印预览里回车始终是“确定”）。
  final bool enterKey;
}

/// 底部按钮行：靠右排列，主按钮在最右。[expand] 为 true 时按钮平分整行。
class FjDialogActions extends StatelessWidget {
  const FjDialogActions(this.actions, {super.key, this.expand = false, this.top = 22});

  final List<FjAction> actions;
  final bool expand;
  final double top;

  @override
  Widget build(BuildContext context) {
    final anyFocus = actions.any((a) => a.autofocus ?? false);
    final buttons = [
      for (final (i, a) in actions.indexed)
        FjDialogButton(action: a, autofocus: a.autofocus ?? (!anyFocus && i == actions.length - 1)),
    ];
    return Padding(
      padding: EdgeInsets.only(top: top),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          for (final (i, b) in buttons.indexed) ...[
            if (i > 0) const SizedBox(width: 10),
            if (expand) Expanded(child: b) else b,
          ],
        ],
      ),
    );
  }
}

class FjDialogButton extends StatefulWidget {
  const FjDialogButton({super.key, required this.action, this.autofocus = false});

  final FjAction action;
  final bool autofocus;

  @override
  State<FjDialogButton> createState() => _FjDialogButtonState();
}

class _FjDialogButtonState extends State<FjDialogButton> {
  bool _hover = false;
  bool _down = false;
  bool _focused = false;

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    final a = widget.action;
    if (event is! KeyDownEvent || a.onPressed == null) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final enter = key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter;
    if (key == LogicalKeyboardKey.space || (enter && a.enterKey)) {
      a.onPressed!();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final a = widget.action;
    final enabled = a.onPressed != null;
    final (Color bg, Color fg) = switch (a.kind) {
      _ when !enabled => (FjInk.fillHover, FjInk.caption),
      FjActionKind.primary => (_down || _hover ? FjColors.purpleHover : FjColors.purple, Colors.white),
      FjActionKind.danger => (_down || _hover ? FjInk.dangerHover : FjInk.danger, Colors.white),
      FjActionKind.secondary => (_down ? FjInk.fillPressed : (_hover ? FjInk.fillHover : FjInk.fill), FjInk.body),
    };
    return Focus(
      autofocus: widget.autofocus && enabled,
      canRequestFocus: enabled,
      onKeyEvent: _onKey,
      onFocusChange: (v) => setState(() => _focused = v),
      child: Semantics(
        button: true,
        label: a.label,
        child: MouseRegion(
          cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            onPanStart: isDesktop ? (_) {} : null,
            onTapDown: enabled ? (_) => setState(() => _down = true) : null,
            onTapUp: enabled ? (_) => setState(() => _down = false) : null,
            onTapCancel: () => setState(() => _down = false),
            onTap: a.onPressed,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 120),
              height: 40,
              constraints: const BoxConstraints(minWidth: 88),
              padding: const EdgeInsets.symmetric(horizontal: 20),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: bg,
                borderRadius: BorderRadius.circular(10),
                border: a.kind == FjActionKind.secondary && enabled
                    ? Border.all(color: _focused ? FjColors.purple : FjInk.line, width: _focused ? 1.5 : 1)
                    : null,
                // 键盘焦点：外圈一道浅紫光晕（Qt 里有焦点的按钮会高亮）。
                boxShadow: _focused && enabled ? const [BoxShadow(color: Color(0x596200EE), spreadRadius: 2.5)] : null,
              ),
              child: Text(a.label, maxLines: 1, style: FjType.button.copyWith(color: fg)),
            ),
          ),
        ),
      ),
    );
  }
}

/// 说明条：浅紫底，左侧细色条。
class FjNote extends StatelessWidget {
  const FjNote(this.text, {super.key, this.color = FjColors.purple});

  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 11, 14, 11),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(10),
        border: Border(left: BorderSide(color: color.withValues(alpha: 0.8), width: 3)),
      ),
      child: Text(text, style: FjType.body.copyWith(fontSize: 14.5, height: 1.6)),
    );
  }
}

/// 设置分组：浅灰圆角底，行与行之间细分隔线。
class FjOptionGroup extends StatelessWidget {
  const FjOptionGroup({super.key, required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(color: FjInk.fill, borderRadius: BorderRadius.circular(12)),
      child: Column(
        children: [
          for (final (i, c) in children.indexed) ...[
            if (i > 0) const Divider(height: 1, thickness: 1, indent: 14, endIndent: 14, color: FjInk.line),
            c,
          ],
        ],
      ),
    );
  }
}

/// 设置行：图标、标题、说明，右侧放开关 / 分段选择。
class FjOptionRow extends StatelessWidget {
  const FjOptionRow({super.key, required this.icon, required this.title, this.hint, required this.trailing});

  final IconData icon;
  final String title;
  final String? hint;
  final Widget trailing;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      child: Row(
        children: [
          Icon(icon, size: 19, color: FjColors.purple),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: FjType.label),
                if (hint != null) ...[
                  const SizedBox(height: 2),
                  Text(hint!, maxLines: 2, overflow: TextOverflow.ellipsis, style: FjType.caption),
                ],
              ],
            ),
          ),
          const SizedBox(width: 10),
          trailing,
        ],
      ),
    );
  }
}

/// 选项行右边的小按钮（白底细边）。
class FjRowButton extends StatelessWidget {
  const FjRowButton({super.key, required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: onTap,
          onPanStart: (_) {},
          child: Container(
            height: 30,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: FjInk.line),
            ),
            child: Text(
              label,
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: FjInk.title),
            ),
          ),
        ),
      ),
    );
  }
}

/// 分段选择：浅灰槽里一组选项，选中项白底浮起。
class FjSegmented<T> extends StatelessWidget {
  const FjSegmented({
    super.key,
    required this.values,
    required this.labelOf,
    required this.value,
    required this.onChanged,
  });

  final List<T> values;
  final String Function(T) labelOf;
  final T value;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: FjInk.fillPressed.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(9),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final v in values)
            Semantics(
              button: true,
              selected: v == value,
              label: labelOf(v),
              child: MouseRegion(
                cursor: SystemMouseCursors.click,
                child: GestureDetector(
                  onPanStart: isDesktop ? (_) {} : null,
                  onTap: () => onChanged(v),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 140),
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                    decoration: BoxDecoration(
                      color: v == value ? Colors.white : Colors.transparent,
                      borderRadius: BorderRadius.circular(7),
                      boxShadow: v == value
                          ? const [BoxShadow(color: Color(0x1F000000), blurRadius: 4, offset: Offset(0, 1))]
                          : null,
                    ),
                    child: Text(
                      labelOf(v),
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: v == value ? FontWeight.w600 : FontWeight.w400,
                        color: v == value ? FjColors.purple : FjInk.body,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 选项卡片：白底细边，悬停紫边浅紫底；不可选时变淡。
class FjChoiceCard extends StatefulWidget {
  const FjChoiceCard({
    super.key,
    required this.title,
    this.lines = const [],
    this.footnote,
    this.leading,
    this.dot,
    this.enabled = true,
    this.selected = false,
    required this.onTap,
  });

  /// 标题前的小色点（例如觅音各音频格式的代表色）。
  final Color? dot;
  final String title;
  final List<String> lines;
  final String? footnote;
  final IconData? leading;
  final bool enabled;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<FjChoiceCard> createState() => _FjChoiceCardState();
}

class _FjChoiceCardState extends State<FjChoiceCard> {
  bool _hover = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.enabled;
    final active = enabled && (_hover || widget.selected || _focused);
    return Semantics(
      button: true,
      enabled: enabled,
      selected: widget.selected,
      label: widget.title,
      // 键盘：Tab 聚焦、回车 / 空格选中。
      child: FocusableActionDetector(
        enabled: enabled,
        mouseCursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.forbidden,
        onShowHoverHighlight: (v) => setState(() => _hover = v),
        onShowFocusHighlight: (v) => setState(() => _focused = v),
        actions: {ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) => widget.onTap())},
        child: GestureDetector(
          onPanStart: isDesktop ? (_) {} : null,
          onTap: enabled ? widget.onTap : null,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
            decoration: BoxDecoration(
              color: !enabled ? FjInk.fill : (active ? const Color(0xFFF8F4FF) : Colors.white),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: active ? FjColors.purple : FjInk.line, width: 1.5),
              boxShadow: active
                  ? const [BoxShadow(color: Color(0x146200EE), blurRadius: 12, offset: Offset(0, 3))]
                  : null,
            ),
            child: Opacity(
              opacity: enabled ? 1 : 0.55,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      if (widget.dot != null) ...[
                        Icon(Icons.circle, size: 10, color: widget.dot),
                        const SizedBox(width: 7),
                      ],
                      if (widget.leading != null) ...[
                        Icon(widget.leading, size: 20, color: FjColors.purple),
                        const SizedBox(width: 6),
                      ],
                      Expanded(
                        child: Text(
                          widget.title,
                          style: FjType.label.copyWith(fontSize: 16, color: active ? FjColors.purple : FjInk.title),
                        ),
                      ),
                    ],
                  ),
                  for (final line in widget.lines) ...[
                    const SizedBox(height: 3),
                    Text(
                      line,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: FjType.caption.copyWith(color: FjInk.body),
                    ),
                  ],
                  if (widget.footnote != null) ...[
                    const SizedBox(height: 5),
                    Text(widget.footnote!, maxLines: 1, overflow: TextOverflow.ellipsis, style: FjType.caption),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 结果信息行：图标、名称、内容。
class FjInfoRow extends StatelessWidget {
  const FjInfoRow({super.key, required this.icon, required this.label, required this.value, this.warn = false});

  final IconData icon;
  final String label;
  final String value;
  final bool warn;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(icon, size: 16, color: warn ? FjInk.warning : FjColors.purple),
          ),
          const SizedBox(width: 8),
          SizedBox(width: 72, child: Text(label, style: FjType.caption.copyWith(fontSize: 14.5))),
          Expanded(
            child: Text(
              value,
              // 标题、路径再长也最多 3 行，不把对话框撑出窗口。
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 14.5, height: 1.4, color: warn ? FjInk.warning : FjInk.title),
            ),
          ),
        ],
      ),
    );
  }
}

/// 滑块式分段选择：选中的白色滑块平滑滑到新位置，文字颜色跟着渐变（不会出现两个选项同时半亮的“粘连”）。
///
/// [segmentWidth] 为空时铺满整行、各段平分；给了就每段固定宽度。
class FjSlidingSegmented<T> extends StatelessWidget {
  const FjSlidingSegmented({
    super.key,
    required this.values,
    required this.labelOf,
    required this.value,
    required this.onChanged,
    this.iconOf,
    this.segmentWidth,
    this.height = 36,
    this.solid = false,
  });

  /// 选中的那块紫底白字（技能包操作区里，和左边的功能按钮一样）。
  final bool solid;

  final List<T> values;
  final String Function(T) labelOf;
  final IconData? Function(T)? iconOf;
  final T value;
  final ValueChanged<T> onChanged;
  final double? segmentWidth;
  final double height;

  static const _pad = 3.0;
  static const _duration = Duration(milliseconds: 280);

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final segW = segmentWidth ?? (constraints.maxWidth - _pad * 2) / values.length;
        final index = values.indexOf(value);
        return Container(
          width: segW * values.length + _pad * 2,
          height: height,
          padding: const EdgeInsets.all(_pad),
          decoration: BoxDecoration(
            color: solid ? FjColors.button : FjInk.fillPressed.withValues(alpha: 0.7),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Stack(
            children: [
              AnimatedPositioned(
                duration: _duration,
                curve: Curves.easeOutCubic,
                left: segW * index,
                top: 0,
                bottom: 0,
                width: segW,
                child: Container(
                  decoration: BoxDecoration(
                    color: solid ? FjColors.purple : Colors.white,
                    borderRadius: BorderRadius.circular(8),
                    boxShadow: const [
                      BoxShadow(color: Color(0x1A000000), blurRadius: 6, offset: Offset(0, 1)),
                      BoxShadow(color: Color(0x0A000000), blurRadius: 1),
                    ],
                  ),
                ),
              ),
              // 铺满整个高度，文字和图标才会上下居中。
              Positioned.fill(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final v in values)
                      SizedBox(
                        width: segW,
                        child: FocusTap(
                          onTap: () => onChanged(v),
                          label: labelOf(v),
                          selected: v == value,
                          builder: (context, hover, focused) => Container(
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(color: focused ? FjColors.purple : Colors.transparent, width: 2),
                            ),
                            child: TweenAnimationBuilder<Color?>(
                              tween: ColorTween(
                                end: v == value ? (solid ? Colors.white : FjColors.purple) : FjInk.body,
                              ),
                              duration: _duration,
                              curve: Curves.easeOutCubic,
                              builder: (context, color, _) => Row(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  if (iconOf?.call(v) case final icon?) ...[
                                    Icon(icon, size: 16, color: color),
                                    const SizedBox(width: 6),
                                  ],
                                  Flexible(
                                    child: Text(
                                      labelOf(v),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 14.5,
                                        fontWeight: v == value ? FontWeight.w600 : FontWeight.w500,
                                        color: color,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
