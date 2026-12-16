import 'package:flutter/services.dart' show TextInputFormatter;
import 'package:material_ui/material_ui.dart';

import '../theme.dart';
import 'fj_dialog.dart';

export 'fj_dialog.dart';

/// 4.0 风格的通用控件：按钮、对话框、胶囊开关、单选。分割、混剪等模块共用。

/// 开关：关为浅灰，开为紫色，46×26。
class FjToggle extends StatelessWidget {
  const FjToggle({super.key, required this.value, required this.onChanged});

  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      toggled: value,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onPanStart: isDesktop ? (_) {} : null,
          onTap: () => onChanged(!value),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            curve: Curves.easeOutCubic,
            width: 46,
            height: 26,
            padding: const EdgeInsets.all(3),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(13),
              color: value ? FjColors.purple : const Color(0xFFD9DBE0),
            ),
            child: AnimatedAlign(
              duration: const Duration(milliseconds: 160),
              curve: Curves.easeOutCubic,
              alignment: value ? Alignment.centerRight : Alignment.centerLeft,
              child: Container(
                width: 20,
                height: 20,
                decoration: const BoxDecoration(
                  color: Colors.white,
                  shape: BoxShape.circle,
                  boxShadow: [BoxShadow(color: Color(0x33000000), blurRadius: 3, offset: Offset(0, 1))],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class FjRadio extends StatelessWidget {
  const FjRadio({super.key, required this.label, required this.selected, required this.onTap});

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onPanStart: isDesktop ? (_) {} : null,
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: Padding(
          padding: const EdgeInsets.only(left: 12),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              AnimatedContainer(
                duration: const Duration(milliseconds: 140),
                width: 18,
                height: 18,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: selected ? FjColors.purple : const Color(0xFFC2C6CE),
                    width: selected ? 5 : 1.5,
                  ),
                ),
              ),
              const SizedBox(width: 7),
              Text(label, style: const TextStyle(fontSize: 15, color: FjInk.title)),
            ],
          ),
        ),
      ),
    );
  }
}

/// 4.0 的 MaterialButton：紫色、6px 圆角、粗体；secondary 为浅灰次要按钮。
class FjButton extends StatefulWidget {
  const FjButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.secondary = false,
    this.color,
    this.hoverColor,
    this.height = 40,
    this.fontSize = 12,
    this.bold = true,
    this.icon,
    this.radius = 6,
  });

  final String label;

  /// 文字前的线条图标（5.1 起代替 emoji）。
  final IconData? icon;
  final VoidCallback? onPressed;
  final bool secondary;
  final Color? color;
  final Color? hoverColor;
  final double height;
  final double fontSize;
  final bool bold;

  /// 圆角（技能包操作区用 10，和功能按钮一致）。
  final double radius;

  @override
  State<FjButton> createState() => _FjButtonState();
}

class _FjButtonState extends State<FjButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onPressed != null;
    final Color bg;
    final Color fg;
    if (!enabled) {
      bg = const Color(0xFFE0E0E0);
      fg = const Color(0xFF9E9E9E);
    } else if (widget.secondary) {
      bg = _hover ? FjColors.buttonHover : FjColors.button;
      fg = _hover ? FjColors.purple : FjColors.textMuted;
    } else {
      bg = _hover ? (widget.hoverColor ?? FjColors.purpleHover) : (widget.color ?? FjColors.purple);
      fg = Colors.white;
    }
    return Semantics(
      button: true,
      label: widget.label,
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          // 4.0：按钮自己接收鼠标，按住按钮拖动不会移动窗口。
          onPanStart: isDesktop ? (_) {} : null,
          onTap: widget.onPressed,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            height: widget.height,
            alignment: Alignment.center,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(widget.radius)),
            child: FjLabel(
              widget.label,
              icon: widget.icon,
              style: TextStyle(
                fontSize: widget.fontSize,
                fontWeight: widget.bold ? FontWeight.bold : FontWeight.normal,
                color: fg,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 提示框：语气图标 + 标题、正文、“确定”；[autoClose] 不为空时到时自动关闭（4.0 下载/提取完成后 3 秒自动关）。
Future<void> showInfoDialog(
  BuildContext context,
  String title,
  String body, {
  Duration? autoClose,
  bool error = false,
  FjTone? tone,
}) {
  return showFjDialog<void>(
    context,
    builder: (context) {
      if (autoClose != null) {
        Future<void>.delayed(autoClose, () {
          if (context.mounted && ModalRoute.of(context)?.isCurrent == true) Navigator.of(context).pop();
        });
      }
      return FjDialog(
        width: 400,
        onEnter: () => Navigator.pop(context),
        children: [
          FjDialogHeader(title, tone: tone ?? (error ? FjTone.error : FjTone.info)),
          FjDialogBody(body),
          FjDialogActions([FjAction('确定', () => Navigator.pop(context))]),
        ],
      );
    },
  );
}

/// 结果框：成功语气的标题 + 一组信息行（图标、名称、内容），用于“处理完成”这类提示。
Future<void> showResultDialog(
  BuildContext context,
  String title, {
  String? subtitle,
  required List<(IconData icon, String label, String value)> rows,
  List<(IconData icon, String label, String value)> warnings = const [],
  FjTone tone = FjTone.success,
  Duration? autoClose,
}) {
  return showFjDialog<void>(
    context,
    builder: (context) {
      if (autoClose != null) {
        Future<void>.delayed(autoClose, () {
          if (context.mounted && ModalRoute.of(context)?.isCurrent == true) Navigator.of(context).pop();
        });
      }
      return FjDialog(
        width: 420,
        onEnter: () => Navigator.pop(context),
        children: [
          FjDialogHeader(title, tone: tone, subtitle: subtitle),
          FjOptionGroup(
            children: [
              for (final (icon, label, value) in rows) FjInfoRow(icon: icon, label: label, value: value),
              for (final (icon, label, value) in warnings)
                FjInfoRow(icon: icon, label: label, value: value, warn: true),
            ],
          ),
          FjDialogActions([FjAction('好的', () => Navigator.pop(context))]),
        ],
      );
    },
  );
}

Future<void> showErrorDialog(BuildContext context, String title, String body) =>
    showInfoDialog(context, title, body, error: true);

/// 4.0 的灰色次要按钮：浅灰底，悬停时文字变色（默认紫色，停止类按钮用红色）；不可点时文字变浅。
class FjGreyButton extends StatefulWidget {
  const FjGreyButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.hoverColor = FjColors.purple,
    this.width = 100,
    this.height = 36,
    this.fontSize = 13,
    this.bold = true,
    this.icon,
  });

  final String label;

  /// 文字前的线条图标（5.1 起代替 emoji）。
  final IconData? icon;
  final VoidCallback? onPressed;
  final Color hoverColor;
  final double width;
  final double height;
  final double fontSize;
  final bool bold;

  @override
  State<FjGreyButton> createState() => _FjGreyButtonState();
}

class _FjGreyButtonState extends State<FjGreyButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onPressed != null;
    final fg = !enabled ? const Color(0xFFCCCCCC) : (_hover ? widget.hoverColor : FjColors.textMuted);
    return Semantics(
      button: true,
      label: widget.label,
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          // 4.0：按钮自己接收鼠标，按住按钮拖动不会移动窗口。
          onPanStart: isDesktop ? (_) {} : null,
          onTap: widget.onPressed,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            width: widget.width,
            height: widget.height,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: enabled && _hover ? FjColors.buttonHover : FjColors.button,
              borderRadius: BorderRadius.circular(8),
            ),
            child: FjLabel(
              widget.label,
              icon: widget.icon,
              style: TextStyle(
                fontSize: widget.fontSize,
                fontWeight: widget.bold ? FontWeight.bold : FontWeight.normal,
                color: fg,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 4.0 的单行输入框，固定高度、文字垂直居中。两种外观：
/// [FjTextBoxStyle.material]（MaterialLineEdit：浅灰底、1px 浅边，悬停变亮，聚焦紫边白底）；
/// [FjTextBoxStyle.outlined]（抽取页关键词框：白底、2px 深灰边）；
/// [FjTextBoxStyle.filled]（5.39.0 技能包操作区：和功能按钮一样的灰底大圆角、没有边，聚焦紫边白底）。
enum FjTextBoxStyle { material, outlined, filled }

class FjTextBox extends StatefulWidget {
  const FjTextBox({
    super.key,
    required this.controller,
    required this.height,
    this.style = FjTextBoxStyle.material,
    this.focusNode,
    this.hintText,
    this.onChanged,
    this.onSubmitted,
    this.inputFormatters,
    this.keyboardType,
    this.autofocus = false,
    this.textAlign = TextAlign.start,
    this.fontSize = 12,
    this.sidePadding,
  });

  final TextEditingController controller;
  final double height;
  final double fontSize;
  final FjTextBoxStyle style;
  final FocusNode? focusNode;
  final String? hintText;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final List<TextInputFormatter>? inputFormatters;
  final TextInputType? keyboardType;
  final bool autofocus;
  final TextAlign textAlign;

  /// 文字左右的留白；不给时按样式（12 或 14）。窄框里填得下更多字时用小的。
  final double? sidePadding;

  @override
  State<FjTextBox> createState() => _FjTextBoxState();
}

class _FjTextBoxState extends State<FjTextBox> {
  FocusNode? _own;
  FocusNode get _focus => widget.focusNode ?? (_own ??= FocusNode());
  bool _hover = false;

  @override
  void initState() {
    super.initState();
    _focus.addListener(_onFocus);
  }

  void _onFocus() => setState(() {});

  @override
  void dispose() {
    _focus.removeListener(_onFocus);
    _own?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final focused = _focus.hasFocus;
    final (Color bg, Color border, double width) = switch (widget.style) {
      FjTextBoxStyle.material =>
        focused
            ? (Colors.white, FjColors.purple, 1.0)
            : _hover
            ? (const Color(0xFFFAFAFA), const Color(0xFFBDBDBD), 1.0)
            : (FjColors.button, FjColors.separator, 1.0),
      FjTextBoxStyle.outlined => (Colors.white, focused ? FjColors.purple : FjColors.text, 2.0),
      FjTextBoxStyle.filled =>
        focused
            ? (Colors.white, FjColors.purple, 1.5)
            : (_hover ? FjColors.buttonHover : FjColors.button, Colors.transparent, 1.5),
    };
    final radius = widget.style == FjTextBoxStyle.filled ? 10.0 : 6.0;
    return MouseRegion(
      cursor: SystemMouseCursors.text,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: _focus.requestFocus,
        child: Container(
          height: widget.height,
          padding: EdgeInsets.symmetric(
            horizontal: widget.sidePadding ?? (widget.style == FjTextBoxStyle.filled ? 14 : 12),
          ),
          alignment: Alignment.centerLeft,
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(radius),
            border: Border.all(color: border, width: width),
          ),
          child: TextField(
            controller: widget.controller,
            focusNode: _focus,
            autofocus: widget.autofocus,
            onChanged: widget.onChanged,
            onSubmitted: widget.onSubmitted,
            inputFormatters: widget.inputFormatters,
            keyboardType: widget.keyboardType,
            textAlign: widget.textAlign,
            maxLines: 1,
            style: TextStyle(fontSize: widget.fontSize, color: FjColors.text),
            cursorColor: FjColors.purple,
            decoration: InputDecoration.collapsed(
              hintText: widget.hintText,
              hintStyle: TextStyle(fontSize: widget.fontSize, color: FjColors.textFaint),
            ),
          ),
        ),
      ),
    );
  }
}

/// 按钮文字：可选的线条图标 + 文字，图标与文字同色、大小随字号（5.1 起按钮不再用 emoji）。
class FjLabel extends StatelessWidget {
  const FjLabel(this.text, {super.key, this.icon, required this.style});

  final String text;
  final IconData? icon;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    final label = Text(text, maxLines: 1, overflow: TextOverflow.ellipsis, style: style);
    if (icon == null) return label;
    final size = (style.fontSize ?? 14) * 1.15;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: size, color: style.color),
        SizedBox(width: size * 0.3),
        Flexible(child: label),
      ],
    );
  }
}

/// 页面上的灰色提示行：灯泡线条图标 + 文字（代替 4.0 的“💡 提示：”）。
class FjTip extends StatelessWidget {
  const FjTip(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    return FjLabel(
      text,
      icon: Icons.lightbulb_outline_rounded,
      style: TextStyle(fontSize: pt(9), color: FjColors.textFaint),
    );
  }
}
