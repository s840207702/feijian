import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../theme.dart';

/// 轻提示：窗口底部的深色圆角条，几秒后自动消失。[action] 是条上的一个按钮（例如“撤销”），点了提示条就收起。
void showToast(
  BuildContext context,
  String message, {
  Duration duration = const Duration(milliseconds: 2600),
  (String, VoidCallback)? action,
}) {
  final overlay = Overlay.maybeOf(context, rootOverlay: true);
  if (overlay == null) return;
  _current?.remove();
  late final OverlayEntry entry;
  // 已经被新的一条换掉的不能再收一次：换掉到刷新之间倒计时正好到了会报错。
  void dismiss() {
    if (_current != entry) return;
    _current = null;
    entry.remove();
  }

  entry = OverlayEntry(
    builder: (context) => Positioned(
      left: 24,
      right: 24,
      bottom: 64,
      child: IgnorePointer(
        ignoring: action == null,
        child: Center(
          child: TweenAnimationBuilder<double>(
            tween: Tween(begin: 0, end: 1),
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeOutCubic,
            builder: (context, t, child) => Opacity(
              opacity: t,
              child: Transform.translate(offset: Offset(0, 8 * (1 - t)), child: child),
            ),
            // 提示条在最上层、不在页面里，要自己带上主题字体；不然 Windows 上会换成另一种字体。
            child: DefaultTextStyle(
              style: TextStyle(
                fontFamily: platformFontFamily,
                fontFamilyFallback: const ['PingFang SC', 'Microsoft YaHei', 'Noto Sans CJK SC'],
                fontWeight: FontWeight.w600,
              ),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                decoration: BoxDecoration(
                  color: const Color(0xEB1F2329),
                  borderRadius: BorderRadius.circular(12),
                  boxShadow: const [BoxShadow(color: Color(0x33000000), blurRadius: 16, offset: Offset(0, 4))],
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: Text(
                        message,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 15,
                          height: 1.5,
                          decoration: TextDecoration.none,
                        ),
                      ),
                    ),
                    if (action case (final label, final onTap)) ...[
                      const SizedBox(width: 16),
                      GestureDetector(
                        onTap: () {
                          dismiss();
                          onTap();
                        },
                        child: MouseRegion(
                          cursor: SystemMouseCursors.click,
                          child: Text(
                            label,
                            style: const TextStyle(
                              color: Color(0xFFC9A8FF),
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              height: 1.5,
                              decoration: TextDecoration.none,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  _current = entry;
  overlay.insert(entry);
  Timer(duration, dismiss);
}

OverlayEntry? _current;
