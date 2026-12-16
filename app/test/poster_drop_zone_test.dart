import 'package:desktop_drop/desktop_drop.dart';
import 'package:feijian/src/services/desktop_window.dart';
import 'package:feijian/src/widgets/poster_drop_zone.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 浅色海报：底部提示文字、顶部模式切换条。
void main() {
  Future<void> pump(
    WidgetTester tester, {
    required int index,
    required void Function(int) onSelected,
    VoidCallback? onDoubleTap,
    bool busy = false,
  }) => tester.pumpWidget(
    MaterialApp(
      home: Center(
        child: SizedBox(
          width: 460,
          height: 345,
          child: PosterDropZone(
            poster: 'assets/posters/miyin_1.webp',
            aspect: 4 / 3,
            onPaths: (_) {},
            onDoubleTap: onDoubleTap,
            busy: busy,
            hint: '拖入视频或文件夹，提取音频',
            modes: const ['提取音频', '格式转换'],
            modeIndex: index,
            onModeSelected: onSelected,
          ),
        ),
      ),
    ),
  );

  testWidgets('单击切换条立即切换，不经过海报的双击', (tester) async {
    final selected = <int>[];
    var doubleTaps = 0;
    await pump(tester, index: 0, onSelected: selected.add, onDoubleTap: () => doubleTaps++);

    expect(find.text('拖入视频或文件夹，提取音频'), findsOneWidget);

    // 当前模式点了没反应；另一个模式单击就切，不用等双击判定。
    await tester.tap(find.text('提取音频'));
    await tester.tap(find.text('格式转换'));
    await tester.pump();
    expect(selected, [1]);

    // 在切换条上连点两下：只当作切换，不触发海报的双击。
    await tester.tap(find.text('格式转换'));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.text('格式转换'));
    await tester.pumpAndSettle();
    expect(selected, [1, 1, 1]);
    expect(doubleTaps, 0);
  });

  testWidgets('读取文件时不显示切换条', (tester) async {
    await pump(tester, index: 0, onSelected: (_) {}, busy: true);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(ModeSwitch), findsNothing);
    expect(find.text('正在读取文件…'), findsOneWidget);
  });

  testWidgets('放下文件：先把窗口叫到前台（接着弹出的对话框第一下就能点），再交出文件', (tester) async {
    final got = <List<String>>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: SizedBox(
            width: 220,
            height: 260,
            child: PosterDropZone(poster: 'assets/posters/miyin_1.webp', onPaths: got.add),
          ),
        ),
      ),
    );
    DesktopWindow.debugFrontRequests = 0;
    final target = tester.widget<DropTarget>(find.byType(DropTarget));
    target.onDragDone!(
      DropDoneDetails(files: [DropItemFile('/tmp/a.png')], localPosition: Offset.zero, globalPosition: Offset.zero),
    );
    expect(got, [
      ['/tmp/a.png'],
    ]);
    expect(DesktopWindow.debugFrontRequests, 1);
    // 空的拖放（比如拖进来的是一段文字）：不叫前台、不交出。
    target.onDragDone!(const DropDoneDetails(files: [], localPosition: Offset.zero, globalPosition: Offset.zero));
    expect(got, hasLength(1));
    expect(DesktopWindow.debugFrontRequests, 1);
  });
}
