import 'package:material_ui/material_ui.dart';

import '../theme.dart';
import 'fj_widgets.dart';

/// 4.0 的批量进度遮罩（过滤、混合共用）：半透明灰底 + 白色圆角卡片，标题、当前文件、大号进度、取消按钮。
class ProgressOverlay extends StatelessWidget {
  const ProgressOverlay({
    super.key,
    required this.title,
    required this.detail,
    required this.progress,
    required this.onCancel,
    this.titleColor = FjColors.purple,
    this.progressStyle = const TextStyle(fontSize: 34, fontWeight: FontWeight.bold, color: FjColors.textStrong),
    this.cancelColor = const Color(0xFFFF5722),
    this.cancelHoverColor = const Color(0xFFE64A19),
  });

  final String title;
  final String detail;
  final String progress;
  final VoidCallback onCancel;
  final Color titleColor;
  final TextStyle progressStyle;
  final Color cancelColor;
  final Color cancelHoverColor;

  @override
  Widget build(BuildContext context) {
    return Container(
      color: const Color(0xEBF0F0F0),
      alignment: Alignment.center,
      child: Container(
        width: 420,
        padding: const EdgeInsets.fromLTRB(32, 28, 32, 26),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: const Color(0x4DC8C8C8)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              title,
              style: TextStyle(fontSize: 19, fontWeight: FontWeight.bold, color: titleColor),
            ),
            const SizedBox(height: 18),
            Text(
              detail,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 14, color: Color(0xFF4A5568), height: 1.6),
            ),
            const SizedBox(height: 14),
            Text(progress, style: progressStyle),
            const SizedBox(height: 22),
            SizedBox(
              width: 120,
              child: FjButton(
                label: '取消任务',
                height: 38,
                color: cancelColor,
                hoverColor: cancelHoverColor,
                onPressed: onCancel,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 确认框：警告语气，“取消”在左、确认在右（默认红色，表示有后果）。
Future<bool> showConfirmDialog(
  BuildContext context, {
  required String title,
  required String body,
  String confirm = '确定',
  String cancel = '取消',
  bool danger = true,
}) async {
  final yes = await showFjDialog<bool>(
    context,
    builder: (context) => FjDialog(
      width: 400,
      children: [
        FjDialogHeader(title, tone: FjTone.warning),
        FjDialogBody(body),
        FjDialogActions([
          // 与 4.0 的确认框一样，默认焦点在不造成后果的按钮上。
          FjAction.secondary(cancel, () => Navigator.pop(context, false), autofocus: true),
          FjAction(
            confirm,
            () => Navigator.pop(context, true),
            kind: danger ? FjActionKind.danger : FjActionKind.primary,
          ),
        ]),
      ],
    ),
  );
  return yes ?? false;
}
