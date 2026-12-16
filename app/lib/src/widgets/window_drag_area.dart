import 'package:material_ui/material_ui.dart';

import '../services/desktop_window.dart';
import '../theme.dart';

/// 按住 [child] 里的任意空白处拖动即可移动窗口（4.0：欢迎页、功能按钮之间、内容区空白处都能拖）。
///
/// 用 translucent 命中整块区域；按钮的点击、滑块和文本框的拖动、列表滚动由里层控件优先处理，不受影响。
class WindowDragArea extends StatelessWidget {
  const WindowDragArea({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!isDesktop) return child;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onPanStart: (_) => DesktopWindow.startDragging(),
      child: child,
    );
  }
}

/// 里面自己要拖的控件（例如一根可拖的前后对比线）：在这里按下时，外面的海报不把拖动当成移动窗口。
///
/// 海报用原始指针事件判断拖窗口（不走手势竞争），所以要在按下时先登记这根指针，海报看到登记过就不拖窗口。
class NoWindowDrag extends StatelessWidget {
  const NoWindowDrag({super.key, required this.child});

  final Widget child;

  static final Set<int> _claimed = {};

  /// 这根指针是不是按在 [NoWindowDrag] 里面。
  static bool claims(int pointer) => _claimed.contains(pointer);

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerDown: (e) => _claimed.add(e.pointer),
      onPointerUp: (e) => _claimed.remove(e.pointer),
      onPointerCancel: (e) => _claimed.remove(e.pointer),
      child: child,
    );
  }
}
