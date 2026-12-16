import 'package:material_ui/material_ui.dart';

import '../services/desktop_window.dart';

/// 主界面右侧的附加面板（例如水印的“样式与预览”）。打开时窗口加宽，关闭时恢复 520 宽。
abstract final class SidePanel {
  static const double width = 550;
  static final ValueNotifier<Widget?> content = ValueNotifier(null);

  static void open(Widget panel) {
    content.value = panel;
    DesktopWindow.setExtraWidth(width);
  }

  static void close() {
    content.value = null;
    DesktopWindow.setExtraWidth(0);
  }

  static bool get isOpen => content.value != null;
}
