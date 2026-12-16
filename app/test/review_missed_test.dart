import 'dart:io';

import 'package:feijian/src/features/review/review_controller.dart';
import 'package:feijian/src/features/review/review_sheet.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/asr/asr_models.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian/src/theme.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

/// 哪项检查没跑成：老实说没查成，不给“可以发”（2026-12-15 复审 B08）。初审和修好后的复查一个规矩。
class _Exec implements MediaExecutor {
  double seconds = 25;
  bool hasVideo = true, hasAudio = true;

  /// 这些检查失败；[empty] 是命令跑成了但一帧画面都没有。
  final fail = <ReviewCheck>{};
  final empty = <ReviewCheck>{};

  /// 整条没声音 / 响度。
  double loudness = -14;

  /// 修的时候写出文件，写完把 [failAfterFix] 加进 [fail]。
  final failAfterFix = <ReviewCheck>{};

  @override
  String get description => 'fake';

  @override
  Future<String?> version() async => 'fake';

  @override
  Future<ProbeResult> probe(String path) async => ProbeResult(
    duration: Duration(milliseconds: (seconds * 1000).round()),
    hasAudio: hasAudio,
    hasVideo: hasVideo,
    width: hasVideo ? 1080 : null,
    height: hasVideo ? 1920 : null,
    frameRate: hasVideo ? '30/1' : null,
    videoBitRate: hasVideo ? 12000000 : null,
    videoCodec: hasVideo ? 'h264' : null,
  );

  @override
  Future<RunResult> run(
    List<String> args, {
    Duration? totalDuration,
    void Function(double)? onProgress,
    void Function(String)? onLog,
    CancelToken? cancel,
  }) async {
    RunResult done(int code, String log) => RunResult(exitCode: code, cancelled: false, log: log);
    final line = args.join(' ');
    final check = line.contains('ebur128')
        ? ReviewCheck.sound
        : line.contains('blackdetect')
        ? (args.contains('-ss') ? ReviewCheck.tail : ReviewCheck.head)
        : null;
    if (check == null) {
      File(args.last).writeAsBytesSync(List.filled(4096, 1));
      fail.addAll(failAfterFix);
      return done(0, '');
    }
    if (fail.contains(check)) return done(1, 'Invalid data found when processing input');
    if (empty.contains(check)) return done(0, 'Output file is empty, nothing was encoded(check -ss / -t / -frames)');
    if (check != ReviewCheck.sound) return done(0, '');
    return done(
      0,
      'Summary:\n  Integrated loudness:\n    I:  $loudness LUFS\n    LRA:  4.0 LU\n    Peak:  -3.0 dBFS\n',
    );
  }
}

void main() {
  late Directory tmp;
  late _Exec exec;
  late ReviewController c;
  late String file;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('review_missed_');
    AppSettings.instance = AppSettings(File(p.join(tmp.path, 'settings.json')));
    exec = _Exec();
    file = p.join(tmp.path, '口播.mp4');
    File(file).writeAsStringSync('x');
    c = ReviewController(
      EngineService.withExecutor(exec),
      outputBase: () => tmp.path,
      models: AsrModels(root: p.join(tmp.path, 'no-models')),
      workDir: Directory(p.join(tmp.path, 'work')),
    );
  });
  tearDown(() {
    c.dispose();
    tmp.deleteSync(recursive: true);
  });

  /// 审一遍；口播当作听完了、没问题。
  Future<ReviewItem> review() async {
    await c.review([file]);
    final item = c.items.single;
    if (item.words == ReviewWords.noModel) item.words = ReviewWords.done;
    return item;
  }

  test('都查成了：可以发；哪项没查成：记下来，不能发', () async {
    expect((await review()).publishable, isTrue);
    for (final check in ReviewCheck.values) {
      exec.fail
        ..clear()
        ..add(check);
      final item = await review();
      expect(item.unchecked, {check});
      expect(item.publishable, isFalse);
      expect(item.issues.where((i) => i.level != ReviewLevel.info), isEmpty, reason: '没查成不编问题出来');
    }
  });

  test('命令跑成了但那一段没有画面，也算没查成', () async {
    exec.empty.add(ReviewCheck.tail);
    final item = await review();
    expect(item.unchecked, {ReviewCheck.tail});
    expect(item.publishable, isFalse);
  });

  test('短片头尾是同一段：没查成时两头都算', () async {
    exec
      ..seconds = 8
      ..fail.add(ReviewCheck.head);
    expect((await review()).unchecked, {ReviewCheck.head, ReviewCheck.tail});
  });

  test('真的没声音：照旧说没有声音，不说没查成', () async {
    exec.loudness = -70;
    final item = await review();
    expect(item.unchecked, isEmpty);
    expect(item.words, ReviewWords.none);
    expect(item.issues.map((i) => i.kind), contains(ReviewKind.noSound));
  });

  test('纯音频没有画面要查：不算没查全', () async {
    exec.hasVideo = false;
    final item = await review();
    expect(item.unchecked, isEmpty);
    expect(item.publishable, isTrue);
  });

  test('修好以后复查没查成：不能发；查成了就能发', () async {
    for (final again in [
      <ReviewCheck>{},
      {ReviewCheck.head},
    ]) {
      exec
        ..loudness = -30
        ..fail.clear()
        ..failAfterFix.clear();
      final item = await review();
      expect(item.chosen.map((i) => i.kind), [ReviewKind.quiet]);
      exec
        ..loudness = -14
        ..failAfterFix.addAll(again);
      await c.fix();
      expect(item.fixStage, ReviewFixStage.done, reason: item.fixError);
      expect(item.unchecked, again);
      expect(item.publishable, again.isEmpty);
    }
  });

  testWidgets('界面：小签写“没查全”，点开说清楚哪项没查成', (tester) async {
    tester.view
      ..physicalSize = const Size(520, 590)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    exec.fail.addAll([ReviewCheck.head, ReviewCheck.tail]);
    final other = p.join(tmp.path, '另一条.mp4');
    File(other).writeAsStringSync('x');
    await tester.runAsync(() => c.review([file, other]));
    for (final i in c.items) {
      i.words = ReviewWords.done;
    }
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: Scaffold(body: ReviewSheet(controller: c)),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('可以发'), findsNothing);
    expect(find.text('没查全'), findsNWidgets(2));
    expect(find.textContaining('2 条没查全'), findsOneWidget);
    await tester.tap(find.text('另一条.mp4'));
    await tester.pumpAndSettle();
    expect(find.textContaining('可以发'), findsNothing);
    expect(find.textContaining('开头和结尾的画面没查成'), findsOneWidget);
    expect(find.textContaining('开头结尾'), findsNothing);
  });
}
