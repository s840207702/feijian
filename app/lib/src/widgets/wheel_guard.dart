import 'package:flutter/gestures.dart' show GestureBinding, PointerScrollEvent, PointerSignalEvent;
import 'package:material_ui/material_ui.dart';

/// 鼠标滚轮在 [child] 上滚动时不切换功能页（4.0 的 `WheelProtectedTextEdit`）。
///
/// 主界面通过 pointerSignalResolver 认领滚轮事件，先认领的生效：里面的文本框能滚动时由它滚动，
/// 已经滚到头时由这里认领一个空操作，主界面就不会切页。
class WheelGuard extends StatelessWidget {
  const WheelGuard({super.key, required this.child});

  final Widget child;

  static void _absorb(PointerSignalEvent event) {
    if (event is PointerScrollEvent) GestureBinding.instance.pointerSignalResolver.register(event, (_) {});
  }

  @override
  Widget build(BuildContext context) => Listener(onPointerSignal: _absorb, child: child);
}
