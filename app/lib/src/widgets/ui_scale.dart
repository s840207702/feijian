import 'package:material_ui/material_ui.dart';

/// 把整个界面按 [scale] 统一缩放：子树按“窗口大小 ÷ scale”的设计尺寸布局，再整体缩小显示。
///
/// 文字和图形按缩放后的实际像素绘制，不会发虚；点击、拖放的坐标由 Flutter 按变换自动换算。
class UiScale extends StatelessWidget {
  const UiScale({super.key, required this.scale, required this.child});

  final double scale;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (scale == 1) return child;
    final mq = MediaQuery.of(context);
    final designSize = mq.size / scale;
    return MediaQuery(
      data: mq.copyWith(
        size: designSize,
        devicePixelRatio: mq.devicePixelRatio * scale,
        padding: mq.padding / scale,
        viewPadding: mq.viewPadding / scale,
        viewInsets: mq.viewInsets / scale,
      ),
      child: FittedBox(
        fit: BoxFit.fill,
        alignment: Alignment.topLeft,
        child: SizedBox.fromSize(size: designSize, child: child),
      ),
    );
  }
}
