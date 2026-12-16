import 'dart:io';

import 'package:feijian/src/features/review/review_controller.dart';
import 'package:feijian/src/features/review/review_sheet.dart';
import 'package:feijian/src/services/app_progress.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian/src/shell/batch_progress_bar.dart';
import 'package:feijian/src/theme.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

/// 审片的“可以发”只在真的查完、没剩问题时出现（审查 R08）；顶部进度条不被上一批的失败盖住（审查 R09）。
void main() {
  late Directory tmp;
  final executor = ProcessMediaExecutor(FfmpegBinaries.locate());

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('review_verdict_test');
    AppSettings.instance = AppSettings(File(p.join(tmp.path, 'settings.json')));
  });
  tearDown(() => tmp.delete(recursive: true));

  const quiet = ReviewIssue(kind: ReviewKind.quiet, level: ReviewLevel.fix, title: '声音太小');

  Future<ReviewController> show(WidgetTester tester, List<ReviewItem> items) async {
    tester.view
      ..physicalSize = const Size(520, 590)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final c = ReviewController(EngineService.withExecutor(executor), workDir: tmp)
      ..items = items
      ..phase = ReviewPhase.reviewed;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: Scaffold(body: ReviewSheet(controller: c)),
      ),
    );
    await tester.pumpAndSettle();
    return c;
  }

  testWidgets('口播没听成、能修的没勾：都不写“可以发”', (tester) async {
    final a = ReviewItem(p.join(tmp.path, 'failed.mp4'))
      ..stage = ReviewStage.done
      ..words = ReviewWords.failed;
    final b = ReviewItem(p.join(tmp.path, 'quiet.mp4'))
      ..stage = ReviewStage.done
      ..words = ReviewWords.done
      ..issues = [quiet];
    final c = await show(tester, [a, b]);
    expect(find.text('口播没听成'), findsOneWidget);
    expect(find.text('能修 1'), findsOneWidget);
    c.toggle(b, ReviewKind.quiet);
    await tester.pumpAndSettle();
    expect(find.textContaining('可以发'), findsNothing);
    expect(a.publishable, isFalse);
    expect(b.publishable, isFalse);
  });

  testWidgets('都查完、没问题的写“可以发”；修过但没能复查的不写', (tester) async {
    final ok = ReviewItem(p.join(tmp.path, 'ok.mp4'))
      ..stage = ReviewStage.done
      ..words = ReviewWords.done;
    final silent = ReviewItem(p.join(tmp.path, 'silent.mp4'))
      ..stage = ReviewStage.done
      ..words = ReviewWords.none;
    final fixed = ReviewItem(p.join(tmp.path, 'fixed.mp4'))
      ..stage = ReviewStage.done
      ..words = ReviewWords.done
      ..issues = [quiet]
      ..fixStage = ReviewFixStage.done
      ..output = p.join(tmp.path, 'fixed_审过.mp4');
    await show(tester, [ok, silent, fixed]);
    expect(find.text('✓ 可以发'), findsNWidgets(2));
    expect(find.text('修好了，没复查'), findsOneWidget);
    expect(fixed.publishable, isFalse);
    fixed.after = const [];
    expect(fixed.publishable, isTrue);
  });

  testWidgets('上一批有失败，后来的任务进度照样显示', (tester) async {
    final e = EngineService.withExecutor(executor);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: BatchProgressBar(engine: e)),
      ),
    );
    await tester.runAsync(() async {
      e.queue!.addAll([
        FfmpegJob(
          title: 'bad',
          args: ['-v', 'error', '-i', p.join(tmp.path, 'missing.mp4'), p.join(tmp.path, 'bad.mp4')],
          outputPath: p.join(tmp.path, 'bad.mp4'),
        ),
      ]);
      await e.queue!.changes.firstWhere((jobs) => jobs.every((j) => j.isFinished));
      await Future<void>.delayed(const Duration(milliseconds: 40));
    });
    await tester.pumpAndSettle();
    expect(find.text('完成 · 1 个失败'), findsOneWidget);
    AppProgress.set(25, '正在审片');
    await tester.pumpAndSettle();
    expect(find.text('25% - 正在审片'), findsOneWidget);
    expect(find.textContaining('失败'), findsNothing);
    AppProgress.current.value = null;
  });
}
