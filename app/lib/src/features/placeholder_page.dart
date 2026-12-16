import 'package:material_ui/material_ui.dart';

import '../modules.dart';
import '../theme.dart';

/// 已下线功能的占位页（5.1.3：混合；抽取的位置 5.2.0 换成了封面）：按钮先保留，位置留给之后的新功能。
class PlaceholderPage extends StatelessWidget {
  const PlaceholderPage({super.key, required this.module});

  final FeatureModule module;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 64,
              height: 64,
              decoration: const BoxDecoration(color: FjColors.dropActive, shape: BoxShape.circle),
              child: const Icon(Icons.hourglass_empty_rounded, size: 30, color: FjColors.purple),
            ),
            const SizedBox(height: 18),
            Text(
              '“${module.name}”功能已下线',
              style: TextStyle(fontSize: pt(10), fontWeight: FontWeight.bold, color: FjColors.textStrong),
            ),
            const SizedBox(height: 10),
            Text(
              '这个位置先保留，之后会换成新功能',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: pt(8), color: FjColors.textMuted, height: 1.6),
            ),
          ],
        ),
      ),
    );
  }
}
