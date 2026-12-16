import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:material_ui/material_ui.dart';

import '../theme.dart';
import 'drop_gate.dart';

/// 拖放方块（5.1 统一样式）：浅色底、浅紫灰虚线框；悬停/拖入时淡紫底、紫色虚线；放入后紫色实线框、标题变紫，
/// 图标右下角加一个对勾。图标是 `assets/icons/` 里与海报同一风格的立体图标。
///
/// 尺寸、文字位置沿用 4.0 的 180×180 方块。
class DropSquare extends StatefulWidget {
  const DropSquare({
    super.key,
    required this.icon,
    required this.title,
    required this.onPath,
    this.onTap,
    this.onDoubleTap,
    this.hint,
    this.hintStyle,
    this.filled = false,
    this.enabled = true,
    this.size = 180,
    this.imagePath,
    this.titleSize = 18,
  });

  /// 4.0 各页方块标题字号不同：分割/混合 18、抠像 16、混剪 15。
  final double titleSize;

  /// 图标资源路径，例如 `assets/icons/video.webp`。
  final String icon;
  final String title;
  final String? hint;
  final TextStyle? hintStyle;

  /// 已放入内容：紫色实线框，图标加对勾。
  final bool filled;
  final ValueChanged<String> onPath;
  final VoidCallback? onTap;
  final VoidCallback? onDoubleTap;
  final bool enabled;
  final double size;

  /// 有值时方块里显示这张图（等比完整显示），代替图标和文字（4.0 拖入后显示缩略图）。
  final String? imagePath;

  @override
  State<DropSquare> createState() => _DropSquareState();
}

class _DropSquareState extends State<DropSquare> {
  bool _hover = false;
  bool _dragging = false;

  @override
  Widget build(BuildContext context) {
    final filled = widget.filled;
    final tappable = widget.onTap != null || widget.onDoubleTap != null;
    // 鼠标移上去就亮（虚线框变紫、底色变浅紫），只能拖的方块也一样，告诉你“往这里拖”；只是不变手形。
    final active = (_hover && widget.enabled) || _dragging;
    // 图标轻轻浮起：鼠标移上去浮一点，拖着文件进来浮得更高、稍微放大（系统设了减弱动态效果时不动）。
    final still = MediaQuery.disableAnimationsOf(context);
    final lift = still ? 0.0 : (_dragging ? 1.0 : (active ? 0.55 : 0.0));
    final titleColor = filled || active ? FjColors.purple : FjColors.text;

    return DropTarget(
      enable: widget.enabled && canAcceptDrop(context),
      onDragEntered: (_) => setState(() => _dragging = true),
      onDragExited: (_) => setState(() => _dragging = false),
      onDragDone: (d) {
        setState(() => _dragging = false);
        final path = d.files.map((f) => f.path).where((x) => x.isNotEmpty).firstOrNull;
        if (path != null) widget.onPath(path);
      },
      child: MouseRegion(
        cursor: widget.enabled && tappable ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.enabled ? widget.onTap : null,
          onDoubleTap: widget.enabled ? widget.onDoubleTap : null,
          child: CustomPaint(
            foregroundPainter: filled ? null : DashedRRect(color: active ? FjColors.purple : FjColors.dropBorder),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 150),
              width: widget.size,
              height: widget.size,
              padding: EdgeInsets.all(widget.imagePath != null ? 6 : 12),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(12),
                border: filled ? Border.all(color: FjColors.purple, width: 1.5) : null,
                color: filled || active ? FjColors.dropActive : FjColors.dropIdle,
                // 亮起来时透出一点紫色的光。
                boxShadow: [
                  BoxShadow(
                    color: active ? const Color(0x246200EE) : const Color(0x006200EE),
                    blurRadius: 20,
                    offset: const Offset(0, 6),
                  ),
                ],
              ),
              child: widget.imagePath != null
                  ? ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: Image.file(
                        File(widget.imagePath!),
                        key: ValueKey(widget.imagePath),
                        fit: BoxFit.contain,
                        gaplessPlayback: true,
                      ),
                    )
                  : Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        TweenAnimationBuilder<double>(
                          tween: Tween(end: lift),
                          duration: const Duration(milliseconds: 320),
                          curve: const Cubic(0.3, 1.4, 0.5, 1),
                          builder: (context, v, child) => Transform.translate(
                            offset: Offset(0, -7 * v),
                            child: Transform.scale(scale: 1 + 0.08 * v, child: child),
                          ),
                          child: FjIcon3d(widget.icon, size: widget.size * 0.42, done: filled),
                        ),
                        const SizedBox(height: 10),
                        Text(
                          widget.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: widget.titleSize, color: titleColor),
                        ),
                        if (widget.hint != null) ...[
                          Text(
                            widget.hint!,
                            textAlign: TextAlign.center,
                            style: widget.hintStyle ?? const TextStyle(fontSize: 14, color: FjColors.textFaint),
                          ),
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

/// 立体图标（`assets/icons/`）；[done] 时右下角叠一个紫色对勾。
class FjIcon3d extends StatelessWidget {
  const FjIcon3d(this.asset, {super.key, required this.size, this.done = false});

  final String asset;
  final double size;
  final bool done;

  @override
  Widget build(BuildContext context) {
    return SizedBox.square(
      dimension: size,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned.fill(child: Image.asset(asset, filterQuality: FilterQuality.medium)),
          if (done)
            Positioned(
              right: -2,
              bottom: -2,
              child: Container(
                width: size * 0.36,
                height: size * 0.36,
                decoration: BoxDecoration(
                  color: FjColors.purple,
                  shape: BoxShape.circle,
                  border: Border.all(color: Colors.white, width: 2),
                ),
                child: Icon(Icons.check_rounded, color: Colors.white, size: size * 0.24),
              ),
            ),
        ],
      ),
    );
  }
}

/// 2px 虚线圆角边框（4.0 的 `border: 2px dashed`）。
class DashedRRect extends CustomPainter {
  DashedRRect({required this.color, this.radius = 12});

  final Color color;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2;
    final path = Path()..addRRect(RRect.fromRectAndRadius((Offset.zero & size).deflate(1), Radius.circular(radius)));
    for (final metric in path.computeMetrics()) {
      for (var d = 0.0; d < metric.length; d += 9) {
        canvas.drawPath(metric.extractPath(d, d + 5), paint);
      }
    }
  }

  @override
  bool shouldRepaint(DashedRRect old) => old.color != color || old.radius != radius;
}
