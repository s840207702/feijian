import 'package:feijian/src/shell/welcome_screen.dart';
import 'package:feijian/src/theme.dart';
import 'package:feijian/src/widgets/fj_widgets.dart';
import 'package:feijian/src/widgets/progress_overlay.dart';
import 'package:feijian/src/shell/welcome_waves.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 键盘操作与 4.0（Qt 对话框）一致：Esc 关闭、空格/回车按下有焦点的按钮、Tab 切换、确认框默认焦点在安全选项。
void main() {
  // 欢迎页的浪停住不动，不然 pumpAndSettle 会一直等。
  WelcomeWaves.still = true;
  Future<BuildContext> pump(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: const Scaffold(body: SizedBox()),
      ),
    );
    return tester.element(find.byType(SizedBox));
  }

  testWidgets('Esc 关闭提示框', (tester) async {
    showInfoDialog(await pump(tester), '提示', '正文');
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('正文'), findsNothing);
  });

  testWidgets('空格按下默认焦点的“确定”', (tester) async {
    showInfoDialog(await pump(tester), '提示', '正文');
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(find.text('正文'), findsNothing);
  });

  testWidgets('确认框：默认焦点在“取消”，回车不会误确认；Tab 到确认再回车才确认', (tester) async {
    final ctx = await pump(tester);
    var r = showConfirmDialog(ctx, title: '取消批量过滤？', body: 'x', confirm: '取消任务', cancel: '继续处理');
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(await r, isFalse);

    r = showConfirmDialog(ctx, title: '取消批量过滤？', body: 'x', confirm: '取消任务', cancel: '继续处理');
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(await r, isTrue);
  });

  testWidgets('欢迎页：空格和回车都能进入', (tester) async {
    var started = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: WelcomeScreen(onStart: () => started++),
      ),
    );
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    expect(started, 1);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(started, 2);
  });
}
