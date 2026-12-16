import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../services/thumbnails.dart';
import '../theme.dart';
import 'fj_dialog.dart';

/// 拖入文件后的处理面板（5.28.0，转换和觅音共用）：
///
/// * 顶上摆出拖进来的文件（缩略图、名字、时长或尺寸）。要处理几个，拖的时候一起拖进来（5.30.0 去掉了“继续添加”）；
/// * 中间是带图标的选项或格式小方块，点一下就开始（5.30.0 图片、5.30.1 全部：不再先选中再点“开始”）；
/// * 底下一行写存到哪。关掉面板点外面或按 Esc。
///
/// 面板只管长相；选项、文字由各页面拼好交进来。

/// 文件条里的一个文件。[info] 是时长、尺寸、页数之类的一句话。
class SheetFile {
  const SheetFile(this.path, {this.info, required this.icon});

  final String path;
  final String? info;
  final IconData icon;
}

/// 面板外壳：顶部 [top]（例如几种文件之间的切换），[body]（文件条 + 选项），底下一行 [where]（存到哪），
/// 右边可以放 [whereAction]（例如“更改”）。
class DropSheet extends StatelessWidget {
  const DropSheet({
    super.key,
    this.top,
    required this.body,
    this.where = '',
    this.footer,
    this.whereTooltip,
    this.whereIcon = Icons.desktop_mac_outlined,
    this.whereAction,
  });

  final Widget? top;
  final Widget body;
  final String where;

  /// 自己画底下那一行（例如转换的“存到哪”小菜单）；给了就不用 [where]。
  final Widget? footer;

  /// 鼠标停在 [where] 上时显示的完整说明（例如完整路径）。
  final String? whereTooltip;
  final IconData whereIcon;
  final Widget? whereAction;

  @override
  Widget build(BuildContext context) {
    return FjDialog(
      width: 490,
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
      children: [
        // 打开时把键盘焦点放进面板，Tab 键能在选项之间走、空格开始。
        Focus(
          autofocus: true,
          skipTraversal: true,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (top != null) ...[top!, const SizedBox(height: 12)],
              body,
              const SizedBox(height: 14),
              const Divider(height: 1, thickness: 1, color: FjInk.line),
              const SizedBox(height: 10),
              ?footer,
              if (footer == null)
                Row(
                  children: [
                    Icon(whereIcon, size: 16, color: FjInk.caption),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Tooltip(
                        message: whereTooltip ?? '',
                        child: Text(where, maxLines: 1, overflow: TextOverflow.ellipsis, style: FjType.caption),
                      ),
                    ),
                    ?whereAction,
                  ],
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 文件条：一个文件时是“缩略图 + 名字 + 信息”；多个时是一排小缩略图 + [title] / [info]。
class SheetFiles extends StatelessWidget {
  const SheetFiles({super.key, required this.files, required this.title, this.info, this.tags});

  final List<SheetFile> files;
  final String title;
  final String? info;

  /// 代替 [info] 的一排小标签（格式、尺寸、时长）；第一个是格式，带紫色。
  final List<String>? tags;

  static const _max = 4;

  @override
  Widget build(BuildContext context) {
    final single = files.length == 1;
    final shown = files.length > _max + 1 ? files.take(_max).toList() : files;
    final more = files.length - shown.length;
    return Container(
      height: 72,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(color: const Color(0xFFF6F5FA), borderRadius: BorderRadius.circular(12)),
      child: Row(
        children: [
          if (single)
            _Thumb(files.single, width: 80, height: 52)
          else ...[
            for (final (i, f) in shown.indexed) ...[
              if (i > 0) const SizedBox(width: 6),
              Tooltip(message: p.basename(f.path), child: _Thumb(f, width: 44, height: 52)),
            ],
            if (more > 0) ...[
              const SizedBox(width: 6),
              Container(
                width: 44,
                height: 52,
                alignment: Alignment.center,
                decoration: BoxDecoration(color: FjInk.fillPressed, borderRadius: BorderRadius.circular(8)),
                child: Text('+$more', style: FjType.label.copyWith(fontSize: 14, color: FjInk.body)),
              ),
            ],
          ],
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: FjType.label.copyWith(fontSize: 15)),
                if (tags case final tags? when tags.isNotEmpty) ...[
                  const SizedBox(height: 5),
                  Row(
                    children: [
                      for (final (i, t) in tags.indexed) ...[
                        if (i > 0) const SizedBox(width: 5),
                        _Tag(t, accent: i == 0),
                      ],
                    ],
                  ),
                ] else if (info != null) ...[
                  const SizedBox(height: 3),
                  Text(info!, maxLines: 1, overflow: TextOverflow.ellipsis, style: FjType.caption),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 文件条里的小标签。
class _Tag extends StatelessWidget {
  const _Tag(this.text, {this.accent = false});

  final String text;
  final bool accent;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1),
      decoration: BoxDecoration(
        color: accent ? const Color(0xFFEFE6FF) : Colors.white,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: accent ? const Color(0xFFEFE6FF) : const Color(0xFFE9E7F0)),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 13.5,
          height: 1.3,
          fontWeight: accent ? FontWeight.w700 : FontWeight.w500,
          color: accent ? FjColors.purple : FjInk.body,
        ),
      ),
    );
  }
}

/// 一个文件的缩略图；还没做好或做不出来时显示类型图标。
class _Thumb extends StatefulWidget {
  const _Thumb(this.file, {required this.width, required this.height});

  final SheetFile file;
  final double width;
  final double height;

  @override
  State<_Thumb> createState() => _ThumbState();
}

class _ThumbState extends State<_Thumb> {
  late Future<File?> _thumb = Thumbnails.instance.of(widget.file.path);

  @override
  void didUpdateWidget(_Thumb old) {
    super.didUpdateWidget(old);
    if (old.file.path != widget.file.path) _thumb = Thumbnails.instance.of(widget.file.path);
  }

  @override
  Widget build(BuildContext context) {
    final icon = Center(child: Icon(widget.file.icon, size: 22, color: FjColors.purple.withValues(alpha: 0.55)));
    return Container(
      width: widget.width,
      height: widget.height,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0xFFE9E7F0)),
        boxShadow: const [BoxShadow(color: Color(0x14000000), blurRadius: 6, offset: Offset(0, 2))],
      ),
      child: FutureBuilder<File?>(
        future: _thumb,
        // 面板打开前已经做好的直接画，不先闪一下图标。
        initialData: Thumbnails.instance.ready(widget.file.path),
        builder: (context, snap) {
          final f = snap.data;
          if (f == null) return icon;
          return Image.file(
            f,
            fit: BoxFit.cover,
            width: widget.width,
            height: widget.height,
            gaplessPlayback: true,
            // 图片还没解码出来时先显示图标，出来了淡入，不会闪一下白框。
            frameBuilder: (_, child, frame, sync) => sync
                ? child
                : AnimatedSwitcher(duration: const Duration(milliseconds: 160), child: frame == null ? icon : child),
            errorBuilder: (_, _, _) => icon,
          );
        },
      ),
    );
  }
}

/// 一组选项上面的小标题。
class SheetLabel extends StatelessWidget {
  const SheetLabel(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 14, bottom: 8),
      child: Text(text, style: FjType.label.copyWith(fontSize: 14, color: FjInk.body)),
    );
  }
}

/// 网格：每行 [columns] 个，同一行一样高。
class SheetGrid extends StatelessWidget {
  const SheetGrid({super.key, required this.children, this.columns = 3, this.fill = false});

  final List<Widget> children;
  final int columns;

  /// 各行平分父级给的高度（放在固定高度的地方，格子撑满，不留空白）；否则每行按内容高。
  final bool fill;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < children.length; i += columns) ...[
          if (i > 0) const SizedBox(height: 8),
          if (fill) Expanded(child: _row(i)) else IntrinsicHeight(child: _row(i)),
        ],
      ],
    );
  }

  Widget _row(int i) => Row(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      for (var j = i; j < i + columns; j++) ...[
        if (j > i) const SizedBox(width: 8),
        Expanded(child: j < children.length ? children[j] : const SizedBox()),
      ],
    ],
  );
}

/// 能选中的一格：悬停、键盘焦点、不可选、当前格式几种样子都在这里。
///
/// * [disabled] 为 true 时不可选（灰底）；
/// * [current] 为 true 时是“已经是这个了”：虚线框、右上角一个“当前”小角标，也不可选；
/// * [big] 是第一步的大按钮：圆角大一点，底色是很淡的紫色渐变，鼠标停上去浮起来一点。
class _Choice extends StatefulWidget {
  const _Choice({
    required this.label,
    required this.disabled,
    required this.onTap,
    required this.builder,
    this.padding = const EdgeInsets.all(10),
    this.current = false,
    this.big = false,
  });

  final String label;
  final bool disabled;
  final bool current;
  final bool big;
  final VoidCallback onTap;
  final EdgeInsets padding;
  final Widget Function(bool active) builder;

  @override
  State<_Choice> createState() => _ChoiceState();
}

class _ChoiceState extends State<_Choice> {
  bool _hover = false;
  bool _focused = false;

  static const _bigIdle = LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [Color(0xFFFBF9FF), Colors.white],
    stops: [0, 0.6],
  );
  static const _bigHot = LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [Color(0xFFF1E9FF), Colors.white],
    stops: [0, 0.75],
  );

  @override
  Widget build(BuildContext context) {
    final enabled = !widget.disabled && !widget.current;
    final hot = enabled && (_hover || _focused);
    final radius = BorderRadius.circular(widget.big ? 14 : 11);
    final Color? color;
    final Gradient? gradient;
    if (widget.current) {
      (color, gradient) = (const Color(0xFFFAF9FC), null);
    } else if (!enabled) {
      (color, gradient) = (FjInk.fill, null);
    } else if (widget.big) {
      (color, gradient) = (null, hot ? _bigHot : _bigIdle);
    } else {
      (color, gradient) = (hot ? const Color(0xFFF7F2FF) : Colors.white, null);
    }
    Widget box = AnimatedContainer(
      duration: const Duration(milliseconds: 160),
      curve: Curves.easeOut,
      padding: widget.padding,
      decoration: BoxDecoration(
        color: color,
        gradient: gradient,
        borderRadius: radius,
        border: widget.current
            ? null
            : Border.all(color: hot ? const Color(0xFF8B5CF6) : const Color(0xFFE9E5F3), width: 1.2),
        boxShadow: [
          BoxShadow(
            color: FjColors.purple.withValues(alpha: hot ? (widget.big ? 0.16 : 0.08) : 0),
            blurRadius: widget.big ? 18 : 10,
            offset: Offset(0, widget.big ? 6 : 3),
          ),
        ],
      ),
      child: widget.builder(hot),
    );
    if (widget.current) {
      box = CustomPaint(
        foregroundPainter: _DashedBorder(radius: radius.topLeft.x),
        child: box,
      );
      box = Stack(
        clipBehavior: Clip.none,
        fit: StackFit.passthrough,
        children: [
          box,
          Positioned(
            top: -9,
            right: 7,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
              decoration: BoxDecoration(color: FjInk.title, borderRadius: BorderRadius.circular(5)),
              child: const Text(
                '当前',
                style: TextStyle(fontSize: 13.5, height: 1.15, color: Colors.white, fontWeight: FontWeight.w600),
              ),
            ),
          ),
        ],
      );
    }
    return Semantics(
      button: true,
      enabled: enabled,
      label: widget.label,
      child: FocusableActionDetector(
        enabled: enabled,
        mouseCursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.forbidden,
        onShowHoverHighlight: (v) => setState(() => _hover = v),
        onShowFocusHighlight: (v) => setState(() => _focused = v),
        actions: {ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) => widget.onTap())},
        child: GestureDetector(
          onPanStart: isDesktop ? (_) {} : null,
          onTap: enabled ? widget.onTap : null,
          // 大按钮停上去往上浮 2 点。
          child: AnimatedSlide(
            duration: const Duration(milliseconds: 160),
            curve: Curves.easeOut,
            offset: Offset(0, hot && widget.big ? -0.012 : 0),
            child: box,
          ),
        ),
      ),
    );
  }
}

/// “当前”格子的虚线框。
class _DashedBorder extends CustomPainter {
  const _DashedBorder({required this.radius});

  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = const Color(0xFFD3CDE3)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2;
    final path = Path()..addRRect(RRect.fromRectAndRadius(Offset.zero & size, Radius.circular(radius)).deflate(0.6));
    for (final metric in path.computeMetrics()) {
      for (var d = 0.0; d < metric.length; d += 7) {
        canvas.drawPath(metric.extractPath(d, d + 4), paint);
      }
    }
  }

  @override
  bool shouldRepaint(_DashedBorder old) => old.radius != radius;
}

/// 带图标的选项：图标、标题、一句说明；不可选时说明换成 [disabled]（原因）；[current] 是“当前尺寸”这种（虚线框、角标）。
class SheetTile extends StatelessWidget {
  const SheetTile({
    super.key,
    required this.title,
    required this.subtitle,
    this.icon,
    this.leading,
    this.disabled,
    this.current = false,
    this.padding = const EdgeInsets.fromLTRB(10, 10, 6, 10),
    required this.onTap,
  });

  final String title;
  final String subtitle;
  final IconData? icon;

  /// 代替图标的小图（例如画面比例的方框）。
  final Widget? leading;
  final String? disabled;
  final bool current;

  /// 放在撑满的格子里时上下可以给小一点（内容本来就居中），字体高的系统（Windows 雅黑）也放得下。
  final EdgeInsets padding;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final off = disabled != null;
    final faded = off || current;
    return _Choice(
      label: title,
      disabled: off,
      current: current,
      onTap: onTap,
      padding: padding,
      builder: (active) => Row(
        children: [
          Container(
            width: 34,
            height: 34,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: faded ? FjInk.fillPressed.withValues(alpha: 0.6) : const Color(0xFFF1EBFF),
              borderRadius: BorderRadius.circular(9),
            ),
            child: IconTheme(
              data: IconThemeData(size: 19, color: faded ? FjInk.caption : FjColors.purple),
              child: leading ?? Icon(icon),
            ),
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: FjType.label.copyWith(
                    fontSize: 15,
                    color: faded
                        ? FjInk.caption
                        : active
                        ? FjColors.purple
                        : FjInk.title,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  current ? subtitle : (disabled ?? subtitle),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: FjType.caption,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 大按钮：上面一幅小插图（[art]，预告点进去是什么），下面标题和一句说明，用在“先选做哪件事”。
/// 放在固定高度里时撑满，内容居中。[next] 为 true 时右下角一个“›”（还有下一步）；
/// [direct] 为 true 时右上角写“直接开始”（点了就开始）；不可选时整块淡掉，说明换成 [disabled]（原因）。
/// [tag] 换掉右上角那句（例如过滤的“上次用的”）；[extra] 放在说明下面（例如过滤的“剪完 4:54”）。
class SheetBigTile extends StatelessWidget {
  const SheetBigTile({
    super.key,
    required this.art,
    required this.title,
    required this.subtitle,
    this.next = false,
    this.direct = false,
    this.tag,
    this.extra,
    this.disabled,
    required this.onTap,
  });

  final Widget art;
  final String title;
  final String subtitle;
  final bool next;
  final bool direct;
  final String? tag;
  final Widget? extra;
  final String? disabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final off = disabled != null;
    final corner = tag ?? (direct ? '直接开始' : null);
    return _Choice(
      label: title,
      disabled: off,
      big: true,
      onTap: onTap,
      padding: EdgeInsets.zero,
      // 两行排（觅音四个一起）时格子矮，插图和间距收紧一点，“直接开始”挪到标题后面，不压着插图（5.33.0）。
      builder: (active) => LayoutBuilder(
        builder: (context, box) {
          final tight = box.maxHeight < 124;
          // 小签放在标题后面：格子矮（两行排），或者又窄又不够高时放右上角会压着插图。
          // 窄但够高的（PDF 三个一排）放右上角：放标题后面会把“拆成单页”挤成“拆成…”。
          final inline = tight || (box.maxWidth < 170 && box.maxHeight < 180);
          return Stack(
            children: [
              Positioned.fill(
                child: Builder(
                  builder: (context) {
                    return Padding(
                      padding: EdgeInsets.symmetric(horizontal: 8, vertical: tight ? 6 : 10),
                      child: Opacity(
                        opacity: off ? 0.55 : 1,
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            SizedBox(
                              height: tight ? 34 : 44,
                              child: IconTheme(
                                data: IconThemeData(color: off ? FjInk.caption : FjColors.purple),
                                // 按钮窄（三个一排）时插图整体缩小，不挤出去。
                                child: Align(
                                  alignment: Alignment.bottomCenter,
                                  child: FittedBox(fit: BoxFit.scaleDown, child: art),
                                ),
                              ),
                            ),
                            SizedBox(height: tight ? 6 : 10),
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Flexible(
                                  child: Text(
                                    title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: FjType.label.copyWith(
                                      fontSize: 16,
                                      fontWeight: FontWeight.w700,
                                      color: off
                                          ? FjInk.caption
                                          : active
                                          ? FjColors.purple
                                          : FjInk.title,
                                    ),
                                  ),
                                ),
                                if (inline && corner != null && !off) ...[const SizedBox(width: 6), _CornerTag(corner)],
                              ],
                            ),
                            const SizedBox(height: 2),
                            Text(
                              disabled ?? subtitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              textAlign: TextAlign.center,
                              style: FjType.caption,
                            ),
                            if (extra != null && !off) extra!,
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
              if (next && !off)
                Positioned(
                  right: 10,
                  bottom: 8,
                  child: Icon(
                    Icons.chevron_right_rounded,
                    size: 18,
                    color: active ? const Color(0xFF8B5CF6) : const Color(0xFFC4BDDD),
                  ),
                ),
              if (corner != null && !off && !inline) Positioned(right: 8, top: 8, child: _CornerTag(corner)),
            ],
          );
        },
      ),
    );
  }
}

/// 大按钮上的小签：“直接开始”（点了不再有下一步）、“上次用的”。
class _CornerTag extends StatelessWidget {
  const _CornerTag(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
    decoration: BoxDecoration(color: const Color(0xFFF1EBFF), borderRadius: BorderRadius.circular(6)),
    child: Text(
      text,
      style: const TextStyle(fontSize: 13.5, height: 1.25, color: FjColors.purple, fontWeight: FontWeight.w600),
    ),
  );
}

/// 两步走的面板里，第二步顶上的一行：圆形“‹”回第一步（[onBack] 为 null 时不画）、标题、右边一句提示（5.33.0 从转换面板拆出来）。
class SheetStepHeader extends StatelessWidget {
  const SheetStepHeader({super.key, required this.label, this.onBack, this.hint = '点一下就开始'});

  final String label;
  final VoidCallback? onBack;
  final String hint;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: 40,
    child: Row(
      children: [
        if (onBack != null) ...[
          Tooltip(
            message: '返回（Esc）',
            child: Material(
              color: const Color(0xFFF2F0F7),
              shape: const CircleBorder(),
              child: InkWell(
                customBorder: const CircleBorder(),
                onTap: onBack,
                child: const SizedBox(
                  width: 26,
                  height: 26,
                  child: Icon(Icons.chevron_left_rounded, size: 19, color: FjInk.body),
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
        ] else
          const SizedBox(width: 2),
        Text(label, style: FjType.label.copyWith(fontSize: 14.5, fontWeight: FontWeight.w700)),
        const Spacer(),
        Text(hint, style: FjType.caption.copyWith(color: const Color(0xFFA9A6B8))),
      ],
    ),
  );
}

/// 几步之间切换：新的一步滑进来、淡入（[forward] 往下走从右边来，返回从左边来）。[id] 区分同一个面板里的几套步骤。
class SheetSteps extends StatelessWidget {
  const SheetSteps({super.key, required this.id, required this.step, required this.forward, required this.children});

  final Object id;
  final int step;
  final bool forward;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final current = ValueKey('$id-$step');
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 220),
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      layoutBuilder: (now, previous) => Stack(fit: StackFit.expand, children: [...previous, ?now]),
      transitionBuilder: (child, animation) {
        final dx = (child.key == current) == forward ? 0.08 : -0.08;
        return FadeTransition(
          opacity: animation,
          child: SlideTransition(
            position: Tween(begin: Offset(dx, 0), end: Offset.zero).animate(animation),
            child: child,
          ),
        );
      },
      child: KeyedSubtree(key: current, child: children[step]),
    );
  }
}

/// 大按钮上的小插图。颜色跟着外面的 IconTheme（不可选时是灰的）。
abstract final class SheetArt {
  /// 一排格式小块，例如 `MP4 → GIF MOV`：给了 [from] 时先画它和一个箭头。
  static Widget formats(List<String> labels, {String? from}) => _Formats(labels, from: from);

  /// 竖、方、横三个比例框，底边对齐。
  static Widget ratios() => const _Ratios();

  /// 压缩：一根进度条，填到 [ratio]（压完 / 原来）。
  static Widget shrink(double ratio) => _Shrink(ratio);

  /// 几个图标；[arrow] 为 true 时中间加箭头（例如 PDF → 图片）。
  static Widget icons(List<IconData> icons, {bool arrow = false}) => _Icons(icons, arrow: arrow);

  /// 音量统一：高低不齐的三根柱子 → 一样高的三根。
  static Widget levels() => const _Levels();

  /// 过滤：一排声波，中间空出 [gaps] 处停顿（剪得越多空当越多）。
  static Widget pauses(int gaps) => _Pauses(gaps);
}

class _Pauses extends StatelessWidget {
  const _Pauses(this.gaps);

  final int gaps;

  static const _heights = [12.0, 22.0, 16.0, 26.0, 10.0, 20.0, 14.0, 24.0, 12.0];

  @override
  Widget build(BuildContext context) {
    final color = IconTheme.of(context).color ?? FjColors.purple;
    // 停顿放在第几根柱子后面：一处在中间，两处、三处均匀分开。
    final after = switch (gaps) {
      1 => const {4},
      2 => const {2, 5},
      _ => const {1, 3, 5},
    };
    Widget gap() => Container(
      width: 10,
      height: 2,
      margin: const EdgeInsets.symmetric(horizontal: 2),
      decoration: BoxDecoration(color: color.withValues(alpha: 0.25), borderRadius: BorderRadius.circular(1)),
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final (i, h) in _heights.take(7).indexed) ...[
            if (i > 0 && !after.contains(i - 1)) const SizedBox(width: 3),
            Container(
              width: 5,
              height: h,
              decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(3)),
            ),
            if (after.contains(i)) gap(),
          ],
        ],
      ),
    );
  }
}

class _Levels extends StatelessWidget {
  const _Levels();

  @override
  Widget build(BuildContext context) {
    final color = IconTheme.of(context).color ?? FjColors.purple;
    Widget bars(List<double> heights, double alpha) => Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        for (final (i, h) in heights.indexed) ...[
          if (i > 0) const SizedBox(width: 3),
          Container(
            width: 6,
            height: h,
            decoration: BoxDecoration(
              color: color.withValues(alpha: alpha),
              borderRadius: BorderRadius.circular(3),
            ),
          ),
        ],
      ],
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          bars(const [10, 28, 15], 0.45),
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 0, 6, 6),
            child: Icon(Icons.arrow_forward_rounded, size: 15, color: color.withValues(alpha: 0.45)),
          ),
          bars(const [19, 19, 19], 1),
        ],
      ),
    );
  }
}

class _Formats extends StatelessWidget {
  const _Formats(this.labels, {this.from});

  final List<String> labels;
  final String? from;

  @override
  Widget build(BuildContext context) {
    final color = IconTheme.of(context).color ?? FjColors.purple;
    Widget badge(String t, {double opacity = 1}) => Opacity(
      opacity: opacity,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: color.withValues(alpha: 0.22)),
          boxShadow: const [BoxShadow(color: Color(0x0D000000), blurRadius: 2, offset: Offset(0, 1))],
        ),
        child: Text(
          t,
          style: TextStyle(fontSize: 13.5, height: 1.1, fontWeight: FontWeight.w800, color: color, letterSpacing: 0.3),
        ),
      ),
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        if (from != null) ...[
          badge(from!, opacity: 0.55),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Icon(Icons.arrow_forward_rounded, size: 14, color: color.withValues(alpha: 0.45)),
          ),
        ],
        for (final (i, l) in labels.indexed) ...[
          if (i > 0) const SizedBox(width: 5),
          badge(l, opacity: i < 2 ? 1 : 0.6),
        ],
      ],
    );
  }
}

class _Ratios extends StatelessWidget {
  const _Ratios();

  @override
  Widget build(BuildContext context) {
    final color = IconTheme.of(context).color ?? FjColors.purple;
    Widget box(double w, double h) => Container(
      width: w,
      height: h,
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.07),
        border: Border.all(color: color.withValues(alpha: 0.8), width: 2),
        borderRadius: BorderRadius.circular(4),
      ),
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [box(17, 30), const SizedBox(width: 7), box(26, 26), const SizedBox(width: 7), box(40, 23)],
    );
  }
}

class _Shrink extends StatelessWidget {
  const _Shrink(this.ratio);

  final double ratio;

  @override
  Widget build(BuildContext context) {
    final color = IconTheme.of(context).color ?? FjColors.purple;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.image_outlined, size: 24, color: color.withValues(alpha: 0.45)),
          const SizedBox(width: 8),
          Container(
            width: 76,
            height: 7,
            alignment: Alignment.centerLeft,
            decoration: BoxDecoration(color: color.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(4)),
            child: FractionallySizedBox(
              widthFactor: ratio.clamp(0.08, 1.0),
              child: Container(
                decoration: BoxDecoration(color: color.withValues(alpha: 0.85), borderRadius: BorderRadius.circular(4)),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _Icons extends StatelessWidget {
  const _Icons(this.icons, {this.arrow = false});

  final List<IconData> icons;
  final bool arrow;

  @override
  Widget build(BuildContext context) {
    final color = IconTheme.of(context).color ?? FjColors.purple;
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final (i, icon) in icons.indexed) ...[
            if (i > 0)
              arrow
                  ? Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 5),
                      child: Icon(Icons.arrow_forward_rounded, size: 15, color: color.withValues(alpha: 0.45)),
                    )
                  : const SizedBox(width: 4),
            Icon(icon, size: 30, color: i == 0 && icons.length > 1 ? color.withValues(alpha: 0.5) : color),
          ],
        ],
      ),
    );
  }
}

/// 格式小方块：大字 [label]，可选的小字 [caption]；不可选时小字换成 [disabled]；
/// [current] 是“当前格式”（虚线框、角标，小字照常写用途）。
class SheetChip extends StatelessWidget {
  const SheetChip({
    super.key,
    required this.label,
    this.caption,
    this.disabled,
    this.current = false,
    required this.onTap,
  });

  final String label;
  final String? caption;
  final String? disabled;
  final bool current;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final off = disabled != null;
    final small = current ? caption : (disabled ?? caption);
    return _Choice(
      label: label,
      disabled: off,
      current: current,
      onTap: onTap,
      padding: EdgeInsets.symmetric(horizontal: 6, vertical: small == null ? 11 : 8),
      builder: (active) => Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.3,
              color: off || current
                  ? const Color(0xFFA9A6B8)
                  : active
                  ? FjColors.purple
                  : FjInk.title,
            ),
          ),
          if (small != null) ...[
            const SizedBox(height: 1),
            Text(small, maxLines: 1, overflow: TextOverflow.ellipsis, style: FjType.caption),
          ],
        ],
      ),
    );
  }
}

/// 画面比例的小方框（改尺寸用）：长边 20，按 [width]:[height] 画。
class RatioBox extends StatelessWidget {
  const RatioBox(this.width, this.height, {super.key});

  final int width;
  final int height;

  @override
  Widget build(BuildContext context) {
    final color = IconTheme.of(context).color ?? FjColors.purple;
    const edge = 20.0;
    final w = width >= height ? edge : edge * width / height;
    final h = height >= width ? edge : edge * height / width;
    return Container(
      width: w,
      height: h,
      decoration: BoxDecoration(
        border: Border.all(color: color, width: 2),
        borderRadius: BorderRadius.circular(3),
      ),
    );
  }
}

/// 输出位置的说法：一个成品放桌面，多个放进桌面上新建的文件夹。
String sheetWhere(int outputs) => outputs <= 1 ? '存到桌面' : '放进桌面上新建的文件夹';

/// 时长的说法：`3:24`、`1:02:05`。
String sheetDuration(Duration d) {
  final s = d.inSeconds;
  String two(int v) => v.toString().padLeft(2, '0');
  return s >= 3600 ? '${s ~/ 3600}:${two(s % 3600 ~/ 60)}:${two(s % 60)}' : '${s ~/ 60}:${two(s % 60)}';
}

/// 文件大小的说法：`820KB`、`12.3MB`。
String sheetBytes(int n) => n >= 1000 * 1000 ? '${(n / 1e6).toStringAsFixed(1)}MB' : '${(n / 1000).round()}KB';
