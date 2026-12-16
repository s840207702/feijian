import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:nativeapi/nativeapi.dart' as na;
import 'package:window_manager/window_manager.dart';

import '../theme.dart';

/// 版本号只在 pubspec.yaml 的 version 里改：flutter 构建时以 FLUTTER_BUILD_NAME 传入。
const kAppVersion = String.fromEnvironment('FLUTTER_BUILD_NAME', defaultValue: '5.0');

/// 构建时拿到了真实版本号（单元测试里没有，这时不查更新）。
const kAppVersionKnown = bool.hasEnvironment('FLUTTER_BUILD_NAME');

/// 桌面窗口行为：固定 520×590（按 [kUiScale] 缩放后显示）、打开时出现在鼠标旁边（沿用 4.0）；普通窗口，不置顶（4.0 是始终置顶）。
abstract final class DesktopWindow {
  static Window? _window;

  static Future<void> setUp() async {
    if (!isDesktop) return;
    final window = WindowManager.instance.getCurrent();
    if (window == null) return;
    _window = window;

    window.title = '非丨剪 v$kAppVersion';
    _lockContentSize(window, scaledWindowSize());
    window
      ..isResizable = false
      ..isMaximizable = false
      ..isAlwaysOnTop = false;
    _moveNearCursor(window);
    window
      ..show()
      ..focus();
  }

  /// 更新的事写在窗口标题后面（有新版本、下到多少、下好了）：进了功能页也看得到，不挡东西。传 null 恢复。
  static void showUpdateHint(String? hint) {
    final title = ['非丨剪 v$kAppVersion', ?hint].join(' · ');
    if (title == _title) return;
    _window?.title = _title = title;
  }

  static String? _title;

  /// 在主窗口右侧附加一块宽 [extra] 的区域（4.0 的“逐字稿”是贴在主窗口右边的独立窗口）；传 0 恢复。
  static void setExtraWidth(double extra) {
    final window = _window;
    if (window == null) return;
    _lockContentSize(window, scaledWindowSize(extra));
    if (extra > 0) _keepOnScreen(window);
  }

  /// 窗口变宽后右边伸出屏幕了就往左挪回来（主窗口靠右放着时展开侧栏，右半边会看不见）。
  static void _keepOnScreen(Window window) {
    try {
      final at = window.position, size = window.size;
      final area =
          na.DisplayManager.instance
              .getAll()
              .map((d) => d.workArea)
              .where((r) => at.x >= r.x && at.x < r.x + r.width && at.y >= r.y && at.y < r.y + r.height)
              .firstOrNull ??
          na.DisplayManager.instance.getPrimary()?.workArea;
      if (area == null) return;
      final over = at.x + size.width - (area.x + area.width);
      if (over <= 0) return;
      window.position = na.Point(x: math.max(area.x, at.x - over).toDouble(), y: at.y.toDouble());
    } catch (_) {}
  }

  /// 把窗口内容区定成 [size] 并锁住，不让拖动改大小。
  ///
  /// Windows 上最小、最大尺寸限制的是连标题栏和边框在内的整个窗口：直接锁成内容区的大小，
  /// 内容区会被挤小一圈（标题栏那么高），页面底部的东西就放不下了。所以先放开限制、设好内容区，
  /// 再按设好之后的整个窗口大小来锁。macOS 的限制本来就按内容区算。
  static void _lockContentSize(Window window, Size size) {
    final content = size.toNative();
    if (!Platform.isWindows) {
      window
        ..maximumSize = content
        ..minimumSize = content
        ..contentSize = content;
      return;
    }
    window
      ..minimumSize = na.Size(width: 0, height: 0)
      ..maximumSize = na.Size(width: 100000, height: 100000)
      ..contentSize = content;
    final outer = window.size;
    window
      ..minimumSize = outer
      ..maximumSize = outer;
  }

  /// 按住窗口空白处拖动来移动窗口（4.0 按住任意空白处、海报都能拖动）。
  static void startDragging() {
    debugDragRequests++;
    _window?.startDragging();
  }

  /// 把窗口叫到前台。文件从访达拖进来时窗口还在后台，紧接着弹出的对话框（压缩、放错区域）
  /// 第一下点击只会激活窗口、按钮没反应；放下文件就叫到前台，第一下就能点。
  static void bringToFront() {
    debugFrontRequests++;
    _window?.focus();
  }

  /// 测试用：叫到前台的次数。
  @visibleForTesting
  static int debugFrontRequests = 0;

  /// 测试用：发起拖动窗口的次数。
  @visibleForTesting
  static int debugDragRequests = 0;

  /// 窗口中心对准鼠标，并保证整个窗口留在鼠标所在屏幕的可用区域内。
  static void _moveNearCursor(Window window) {
    try {
      final cursor = na.DisplayManager.instance.getCursorPosition();
      final size = window.size;
      final displays = na.DisplayManager.instance.getAll();
      final area =
          displays
              .map((d) => d.workArea)
              .where((r) => cursor.x >= r.x && cursor.x < r.x + r.width && cursor.y >= r.y && cursor.y < r.y + r.height)
              .firstOrNull ??
          na.DisplayManager.instance.getPrimary()?.workArea;
      if (area == null) {
        window.center();
        return;
      }
      final x = (cursor.x - size.width / 2).clamp(area.x, math.max(area.x, area.x + area.width - size.width));
      final y = (cursor.y - size.height / 2).clamp(area.y, math.max(area.y, area.y + area.height - size.height));
      window.position = na.Point(x: x.toDouble(), y: y.toDouble());
    } catch (_) {
      window.center();
    }
  }
}
