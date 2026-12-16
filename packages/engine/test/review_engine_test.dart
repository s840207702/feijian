import 'dart:io';

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// 用真实 ffmpeg 跑审片：检查（声音、开头结尾的画面、文件里的说明信息）→ 修 → 再审一遍。
void main() {
  final executor = ProcessMediaExecutor(FfmpegBinaries.locate());
  late Directory tmp;
  String? skip;

  setUpAll(() async {
    if (await executor.version() == null) {
      skip = '找不到 ffmpeg，跳过集成测试';
      return;
    }
    tmp = await Directory.systemTemp.createTemp('feijian_review_test');
  });

  tearDownAll(() async {
    if (skip == null && await tmp.exists()) await tmp.delete(recursive: true);
  });

  String at(String name) => p.join(tmp.path, name);

  ReviewMedia mediaOf(ProbeResult r) => ReviewMedia(
    duration: r.duration!.inMicroseconds / 1e6,
    hasVideo: r.hasVideo,
    hasAudio: r.hasAudio,
    width: r.displayWidth,
    height: r.displayHeight,
    fps: 25,
    videoBitRate: r.videoBitRate,
    videoCodec: r.videoCodec,
    colorTransfer: r.colorTransfer,
    tags: r.tags,
  );

  Future<List<ReviewIssue>> review(String path) async {
    final probe = await executor.probe(path);
    final m = mediaOf(probe);
    final sound = await executor.run(reviewSoundArgs(path));
    expect(sound.ok, isTrue, reason: sound.log);
    final head = await executor.run(reviewPictureArgs(path));
    final from = (m.duration - kReviewEdgeSeconds).clamp(0.0, double.infinity);
    final tail = await executor.run(reviewPictureArgs(path, from: from));
    return reviewIssues(
      m,
      sound: parseReviewSound(sound.log, duration: m.duration),
      head: parseReviewPicture(head.log, end: kReviewEdgeSeconds),
      tail: parseReviewPicture(tail.log, offset: from, end: m.duration),
    );
  }

  test('开头黑屏没声音、太响、结尾黑屏、带抖音编号：查出来，修好后再审只剩改不了的', () async {
    final input = at('素材.mp4');
    final made = await executor.run([
      '-y', '-loglevel', 'error', //
      '-filter_complex',
      'color=black:s=320x240:r=25:d=1.5[a];testsrc2=s=320x240:r=25:d=9.5[b];color=black:s=320x240:r=25:d=1[c];'
          "[a][b][c]concat=n=3:v=1:a=0[v];sine=f=440:d=12,volume='if(between(t,1.5,11),8,0)':eval=frame[au]",
      '-map', '[v]', '-map', '[au]',
      '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-c:a', 'aac',
      '-metadata', 'comment=vid:v0200fg10000dboi2onog65uu06p7li0',
      input,
    ]);
    expect(made.ok, isTrue, reason: made.log);

    final probe = await executor.probe(input);
    expect(probe.tags['comment'], startsWith('vid:'));

    final issues = await review(input);
    final kinds = issues.map((i) => i.kind).toSet();
    expect(kinds, containsAll([ReviewKind.loud, ReviewKind.headBlack, ReviewKind.tailBlack, ReviewKind.platformMark]));
    expect(kinds, isNot(contains(ReviewKind.headSilence)), reason: '黑屏已经把开头没声音那段剪了');

    final fix = ReviewFix(input, mediaOf(probe), issues, sourceCodec: probe.videoCodec);
    final script = at('fix.txt');
    await File(script).writeAsString(fix.filterScript()!);
    final out = reviewOutputPath(input, tmp.path, taken: (c) => File(c).existsSync());
    final r = await executor.run(fix.args(out, script: script));
    expect(r.ok, isTrue, reason: r.log);
    expect(p.basename(out), '素材_审过.mp4');

    final after = await executor.probe(out);
    expect(after.tags.containsKey('comment'), isFalse);
    final seconds = after.duration!.inMicroseconds / 1e6;
    expect(seconds, closeTo(9.5, 0.2));

    final again = await review(out);
    // 320×240 的测试画面本来就小，剩下“画质偏低”（要你看）和“横屏”（知道就行）。
    expect(again.map((i) => i.kind), [ReviewKind.lowQuality, ReviewKind.landscape]);
  }, skip: skip);

  test('只清编号：画面声音原样拷，几乎不花时间', () async {
    final input = at('下载的.mp4');
    final made = await executor.run([
      '-y', '-loglevel', 'error', //
      '-f', 'lavfi', '-i', 'testsrc2=s=240x426:r=25:d=4',
      '-f', 'lavfi', '-i', 'sine=f=300:d=4,volume=0.35',
      '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-c:a', 'aac', '-shortest',
      '-metadata', 'comment=vid:v0300fg10000dcbct6nog65pn5g443a0',
      input,
    ]);
    expect(made.ok, isTrue, reason: made.log);
    final probe = await executor.probe(input);
    final issues = await review(input);
    final fix = ReviewFix(input, mediaOf(probe), issues.where((i) => i.kind == ReviewKind.platformMark).toList());
    expect(fix.filterScript(), isNull);
    final out = at('下载的_审过.mp4');
    final r = await executor.run(fix.args(out));
    expect(r.ok, isTrue, reason: r.log);
    final after = await executor.probe(out);
    expect(after.tags.containsKey('comment'), isFalse);
    expect(after.videoCodec, 'h264');
    expect(after.duration!.inMilliseconds, closeTo(probe.duration!.inMilliseconds, 60));
  }, skip: skip);
}
