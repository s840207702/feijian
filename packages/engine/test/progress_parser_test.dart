import 'package:feijian_engine/feijian_engine.dart';
import 'package:test/test.dart';

void main() {
  test('按 out_time_us 计算进度', () {
    final parser = ProgressParser(totalDuration: const Duration(seconds: 10));
    expect(parser.addLine('frame=12'), isNull);
    expect(parser.addLine('out_time_us=2500000'), closeTo(0.25, 1e-9));
    expect(parser.addLine('out_time_ms=5000000'), closeTo(0.5, 1e-9));
  });

  test('未结束前进度不会到 100%', () {
    final parser = ProgressParser(totalDuration: const Duration(seconds: 1));
    expect(parser.addLine('out_time_us=3000000'), lessThan(1));
    expect(parser.addLine('progress=end'), 1);
    expect(parser.ended, isTrue);
  });

  test('N/A 和未知时长返回 null', () {
    expect(ProgressParser(totalDuration: const Duration(seconds: 1)).addLine('out_time_us=N/A'), isNull);
    expect(ProgressParser().addLine('out_time_us=1000'), isNull);
  });
}
