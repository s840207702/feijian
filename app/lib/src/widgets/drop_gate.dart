import 'package:material_ui/material_ui.dart';

/// 标记一个功能页当前是否显示。
///
/// 12 个功能页叠在 IndexedStack 里（切页时保留状态），而 desktop_drop 的 DropTarget 只按坐标判断，
/// 不显示的页面也会收到拖放：拖一个文件会同时触发多个模块。拖放组件用 [canAcceptDrop] 决定是否接收。
class ActivePage extends InheritedWidget {
  const ActivePage({super.key, required this.active, required super.child});

  final bool active;

  @override
  bool updateShouldNotify(ActivePage oldWidget) => active != oldWidget.active;
}

/// 只有当前显示的页面、且上面没有盖着对话框时才接收拖放。
/// 对话框自己里面的拖放区（例如混合的“批量合成”）不在任何页面下，按对话框是否在最上层判断。
bool canAcceptDrop(BuildContext context) {
  final page = context.dependOnInheritedWidgetOfExactType<ActivePage>();
  final onTop = ModalRoute.of(context)?.isCurrent ?? true;
  return (page?.active ?? true) && onTop;
}
