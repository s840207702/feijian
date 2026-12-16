import 'package:feijian_engine/feijian_engine.dart';
import 'package:test/test.dart';

void main() {
  test('只取带 K 的包，减去 format.start_time，记下解码顺序里的包序号', () {
    final k = parseKeyframes([
      '1.400000,K__',
      '1.533333,___',
      '1.466666,___',
      '3.400000,K__',
      '3.533333,___',
      '5.400000,K_',
      '5.433333,___',
      '1.400000',
    ]);
    expect(k.times, [0, 2, 4]);
    expect(k.packetIndex, [0, 3, 5]);
    expect(k.packetCount, 7);
    expect(k.framesBetween(0, 2), 3);
    expect(k.framesBetween(2, 4), 2);
    expect(k.framesBetween(4, null), 2);
  });

  test('没有 start_time 时以最早的关键帧为 0；第一个关键帧视为 0', () {
    expect(parseKeyframes(['10.5,K__', '12.5,K__']).times, [0, 2]);
    expect(parseKeyframes(['0.04,K__', '2.04,K__', '0.000000']).times, [0, 2.04]);
    final none = parseKeyframes(['1.0,___', '1.04,___']);
    expect(none.isEmpty, isTrue);
    expect(none.packetCount, 2);
  });
}
