import 'package:feijian/src/widgets/drop_gate.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 拖一个文件只能进当前显示的页面：IndexedStack 里看不见的页面、被对话框盖住的页面都不接收。
void main() {
  testWidgets('只有当前页、且没有对话框盖着时接收拖放', (tester) async {
    final results = <String, bool>{};
    Widget page(String name) => Builder(
      builder: (context) {
        results[name] = canAcceptDrop(context);
        return Text(name);
      },
    );
    late BuildContext appContext;
    Future<void> show(int index) => tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            appContext = context;
            return IndexedStack(
              index: index,
              children: [
                for (final (i, name) in ['分割', '觅音', '改画'].indexed) ActivePage(active: i == index, child: page(name)),
              ],
            );
          },
        ),
      ),
    );

    await show(0);
    expect(results, {'分割': true, '觅音': false, '改画': false});

    await show(2);
    expect(results, {'分割': false, '觅音': false, '改画': true});

    // 弹出对话框：底下的页面不再接收；对话框自己的拖放区（不在任何页面下）可以接收。
    bool? inDialog;
    showDialog<void>(
      context: appContext,
      builder: (context) {
        inDialog = canAcceptDrop(context);
        return const SizedBox();
      },
    );
    await tester.pumpAndSettle();
    expect(results['改画'], isFalse);
    expect(inDialog, isTrue);
  });
}
