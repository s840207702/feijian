import 'package:feijian_core/feijian_core.dart';
import 'package:test/test.dart';

final _ios = PhoneModel(phoneSpecById('iphone16pro')!);
final _android = PhoneModel(phoneSpecById('xiaomi15')!);

void main() {
  test('手机壳尺寸与屏幕偏移：按真机尺寸算，画面比屏幕开口每边大 2 像素', () {
    // iPhone 16 Pro：71.5 × 149.6 毫米、460 ppi → 机身 1294 × 2710，四周留 16 给按键；屏幕 1206 × 2622 居中。
    expect((_ios.frameWidth, _ios.frameHeight), (1326, 2742));
    expect((_ios.screenX, _ios.screenY, _ios.screenWidth, _ios.screenHeight), (58, 58, 1210, 2626));
    expect(_ios.cornerRadius, 188);
    for (final spec in phoneSpecs) {
      for (final finish in spec.finishes) {
        final m = PhoneModel(spec, finish);
        expect(m.screenX, greaterThan(0), reason: m.key);
        expect(m.screenX + m.screenWidth, lessThan(m.frameWidth), reason: m.key);
        expect(m.screenY + m.screenHeight, lessThan(m.frameHeight), reason: m.key);
        // 屏幕四周至少留出边框和一点黑边（曲面屏也一样）。
        final l = spec.layout;
        expect(l.border, greaterThanOrEqualTo((spec.metal + 0.35) * spec.pxPerMm - 0.01), reason: m.key);
      }
    }
  });

  test('横放：按素材方向选，壳和画面区域由竖放的转 90°（摄像头在左）', () {
    expect(_ios.orientedFor(1080, 1920).landscape, isFalse);
    expect(_ios.orientedFor(1080, 1080).landscape, isFalse, reason: '正方形用竖的');
    expect(_ios.orientedFor(null, 1080).landscape, isFalse, reason: '读不出尺寸用竖的');
    final l = _ios.orientedFor(1920, 1080);
    expect(l.landscape, isTrue);
    expect(identical(l.orientedFor(1920, 1080), l), isTrue);
    expect(l.orientedFor(1080, 1920), _ios);
    expect(l == _ios, isFalse);
    expect(l.key, _ios.key, reason: '设置里只记机型和配色');
    expect((l.frameWidth, l.frameHeight), (_ios.frameHeight, _ios.frameWidth));
    expect((l.screenWidth, l.screenHeight), (_ios.screenHeight, _ios.screenWidth));
    // 竖放的屏幕上边 → 横放的左边；竖放的右边 → 横放的上边。
    expect(l.screenX, _ios.screenY);
    expect(l.screenY, _ios.frameWidth - _ios.screenX - _ios.screenWidth);
    expect(l.cornerRadius, _ios.cornerRadius);
    for (final spec in phoneSpecs) {
      final m = PhoneModel(spec).orientedFor(2, 1);
      expect(m.screenX + m.screenWidth, lessThan(m.frameWidth), reason: spec.id);
      expect(m.screenY + m.screenHeight, lessThan(m.frameHeight), reason: spec.id);
      expect(m.screenY, greaterThan(0), reason: spec.id);
    }
  });

  test('机型清单：id 不重复，配色不重名，读回设置', () {
    expect(phoneSpecs.map((s) => s.id).toSet(), hasLength(phoneSpecs.length));
    for (final s in phoneSpecs) {
      expect(s.finishes.map((f) => f.name).toSet(), hasLength(s.finishes.length), reason: s.id);
    }
    expect(phoneBrands, ['苹果', '小米', '华为', 'vivo', 'OPPO', '荣耀', '一加']);
    final m = PhoneModel(phoneSpecById('xiaomi15')!, phoneSpecById('xiaomi15')!.finishes[2]);
    expect(PhoneModel.parse(m.key), m);
    // 旧设置、删掉的机型、不认识的配色：退回默认或那个机型的第一种配色。
    expect(PhoneModel.parse(null), PhoneModel.standard());
    expect(PhoneModel.parse('ios'), PhoneModel.standard());
    expect(PhoneModel.parse('xiaomi15/金色').finish, phoneSpecById('xiaomi15')!.finishes.first);
  });

  test('格式识别（与 4.0 相同）', () {
    expect(isProtectImage('/a/b.WEBP'), isTrue);
    expect(isProtectImage('/a/b.heic'), isFalse);
    expect(isProtectVideo('/a/b.flv'), isTrue);
    expect(isProtectVideo('/a/b.webm'), isFalse);
  });

  group('图片拼贴布局', () {
    test('2~3 张横排，间距 50', () {
      final l = imageCollageLayout(3, 100, 200);
      expect((l.width, l.height), (400, 200));
      expect(l.positions, [(0, 0), (150, 0), (300, 0)]);
    });

    test('横放的手机 2~3 台上下排', () {
      final l = imageCollageLayout(3, 200, 100);
      expect((l.width, l.height), (200, 400));
      expect(l.positions, [(0, 0), (0, 150), (0, 300)]);
    });

    test('4 张以上按 ⌈√n⌉ 列网格', () {
      final l = imageCollageLayout(5, 100, 200);
      expect((l.width, l.height), (3 * 100 + 2 * 50, 2 * 200 + 50));
      expect(l.positions, [(0, 0), (150, 0), (300, 0), (0, 250), (150, 250)]);
    });
  });

  group('视频拼贴布局（移植 4.0，补上屏幕偏移）', () {
    final m = _ios;

    test('2 个上下排列，都在屏幕里', () {
      final tiles = videoCollageLayout([16 / 9, 9 / 16], m);
      expect(tiles[0].y, lessThan(tiles[1].y));
      for (final t in tiles) {
        expect(t.x, greaterThanOrEqualTo(m.screenX));
        expect(t.y, greaterThanOrEqualTo(m.screenY));
        expect(t.x + t.width, lessThanOrEqualTo(m.screenX + m.screenWidth));
        expect(t.y + t.height, lessThanOrEqualTo(m.screenY + m.screenHeight));
      }
      // 横屏那格铺满屏幕宽（取偶），竖屏那格水平居中。
      expect(tiles[0].width, m.screenWidth ~/ 2 * 2);
      expect(tiles[1].x * 2 + tiles[1].width, closeTo(m.screenX * 2 + m.screenWidth, 2));
    });

    test('3 个：上一下二', () {
      final tiles = videoCollageLayout([9 / 16, 9 / 16, 9 / 16], m);
      expect(tiles, hasLength(3));
      expect(tiles[1].y, tiles[2].y);
      expect(tiles[1].x, lessThan(tiles[2].x));
      expect(tiles[0].y, lessThan(tiles[1].y));
    });

    test('4 个：田字格；宽高都是偶数', () {
      final tiles = videoCollageLayout([1, 1, 1, 1], m);
      expect(tiles.map((t) => t.width % 2 + t.height % 2), everyElement(0));
      expect(tiles[0].y, tiles[1].y);
      expect(tiles[2].x, tiles[0].x);
    });

    test('只支持 2~4 个', () {
      expect(() => videoCollageLayout([1], m), throwsArgumentError);
      expect(() => videoCollageLayout([1, 1, 1, 1, 1], m), throwsArgumentError);
    });
  });

  group('FFmpeg 参数', () {
    test('单图：裁切铺满屏幕、圆角、放进壳、叠壳', () {
      final args = framedImageArgs(input: 'a.jpg', mask: 'm.png', frame: 'f.png', output: 'o.png', model: _ios);
      final f = args[args.indexOf('-filter_complex') + 1];
      expect(f, contains('scale=1210:2626:force_original_aspect_ratio=increase:flags=lanczos,crop=1210:2626'));
      expect(f, contains('alphamerge[ar];[ar]pad=1326:2742:58:58:color=black@0.0'));
      expect(f, endsWith('[a][2:v]overlay=0:0:format=auto,format=rgba[out]'));
      expect(args, containsAllInOrder(['-frames:v', '1', 'o.png']));
    });

    test('单个视频：透明 ProRes 4444，最长边 1280，音频拷贝或 AAC 128k', () {
      final args = framedVideoArgs(input: 'a.mp4', mask: 'm.png', frame: 'f.png', output: 'o.mov', model: _android);
      expect(
        args,
        containsAllInOrder(['-c:v', 'prores_ks', '-profile:v', '4444', '-pix_fmt', 'yuva444p10le', '-alpha_bits', '8']),
      );
      expect(args, containsAllInOrder(['-q:v', '24']));
      expect(args.join(' '), contains("scale='if(gt(max(iw,ih),1280)"));
      expect(args, containsAllInOrder(['-map', '0:a?', '-c:a', 'copy']));
      final aac = framedVideoArgs(input: 'a', mask: 'm', frame: 'f', output: 'o', model: _ios, copyAudio: false);
      expect(aac, containsAllInOrder(['-c:a', 'aac', '-b:a', '128k']));
    });

    test('圆角蒙版用 geq 生成', () {
      final args = roundedMaskArgs(width: 200, height: 100, radius: 20, output: 'm.png');
      expect(args.join(' '), contains("geq=lum='if(lte("));
      expect(args, contains('color=c=black:s=200x100:d=1'));
    });

    test('视频拼贴：不带音频，短视频结束后格子消失', () {
      final tiles = videoCollageLayout([1, 1], _ios);
      final args = videoCollageArgs(
        videos: ['a', 'b'],
        masks: ['ma', 'mb'],
        tiles: tiles,
        frame: 'f',
        model: _ios,
        durationSeconds: 3,
        fps: 30,
        output: 'o.mov',
      );
      final f = args[args.indexOf('-filter_complex') + 1];
      expect(f, contains('eof_action=pass'));
      expect(f, contains('d=3.000:r=30.000'));
      expect(args, contains('-an'));
      expect(args, isNot(contains('-loop')));
    });
  });

  group('体积压缩比例（4.0 规则）', () {
    test('单图：目标 1.95MB，第一次 √(目标/当前)×0.9，之后 0.8', () {
      final s = framedImageShrink(kFramedImageTargetBytes * 4);
      expect(s, closeTo(0.45, 1e-9));
      expect(framedImageShrink(1, firstPass: false), 0.8);
    });

    test('拼贴：目标 2MB×0.95，第一次不小于 0.5', () {
      expect(collageShrink(kCollageTargetBytes * 100), 0.5);
      expect(collageShrink(kCollageTargetBytes * 4), closeTo(0.45 < 0.5 ? 0.5 : 0.45, 1e-9));
      expect(collageShrink(kCollageTargetBytes * 4, firstPass: false), closeTo(0.45, 1e-9));
    });
  });

  test('命名（与 4.0 相同）', () {
    final now = DateTime(2026, 11, 29, 8, 5, 3);
    expect(framedOutputName('/a/采访.jpg', now, video: false), '已加壳_采访_20261129080503.png');
    expect(framedOutputName('/a/采访.mp4', now, video: true), '已加壳_采访_20261129080503.mov');
    expect(framedBatchFolder(now, video: false), '非丨已处理完毕_20261129080503');
    expect(framedBatchFolder(now, video: true), '视频丨已处理完毕_20261129080503');
    expect(imageCollageName(now), '已加壳_组合_20261129080503.png');
    expect(videoCollageName(now), '视频拼贴_20261129080503.mov');
  });

  test('5.0：只取真正的画面、还原像素比例、保留素材透明、单张输出不展开 %03d', () {
    final args = framedImageArgs(input: 'i', mask: 'm', frame: 'f', output: '第%03d张.png', model: _ios);
    final f = args[args.indexOf('-filter_complex') + 1];
    expect(f, startsWith('[0:V:0]scale=trunc(iw*sar/2)*2:ih,setsar=1,'));
    expect(f, contains('alphaextract'));
    expect(f, contains('blend=all_mode=multiply'));
    expect(args, containsAllInOrder(['-update', '1', '第%03d张.png']));
    final v = framedVideoArgs(input: 'i', mask: 'm', frame: 'f', output: 'o.mov', model: _ios, videoEnd: 5);
    expect(v, containsAllInOrder(['-t', '5.000000', 'o.mov']));
  });

  test('透明视频：HEVC 带透明保持壳原尺寸，ProRes 压到 1280；HDR 原片先转普通画面', () {
    List<String> v(TransparentEncoding e, {HdrTransfer? hdr}) =>
        framedVideoArgs(input: 'i', mask: 'm', frame: 'f', output: 'o.mov', model: _ios, encoding: e, toSdr: hdr);
    final hevc = v(TransparentEncoding.hevcQuality);
    final fc = hevc[hevc.indexOf('-filter_complex') + 1];
    expect(fc, isNot(contains(transparentScaleFilter())));
    expect(hevc, containsAllInOrder(['-c:v', 'hevc_videotoolbox', '-pix_fmt', 'bgra', '-alpha_quality']));
    expect(hevc, containsAllInOrder(['-q:v', '$kTransparentHevcQuality', '-tag:v', 'hvc1']));
    expect(v(TransparentEncoding.hevcBitrate), containsAllInOrder(['-b:v', kTransparentHevcBitrate]));
    final prores = v(TransparentEncoding.prores);
    expect(prores[prores.indexOf('-filter_complex') + 1], contains(transparentScaleFilter()));
    expect(prores, contains('prores_ks'));
    final hdr = v(TransparentEncoding.hevcQuality, hdr: HdrTransfer.hlg);
    expect(hdr[hdr.indexOf('-filter_complex') + 1], startsWith('[0:V:0]${hdrToSdrFilter(HdrTransfer.hlg)},'));
    final collage = videoCollageArgs(
      videos: ['a', 'b'],
      masks: ['ma', 'mb'],
      tiles: const [CollageTile(0, 0, 100, 100), CollageTile(0, 100, 100, 100)],
      frame: 'f',
      model: _ios,
      durationSeconds: 2,
      fps: 30,
      output: 'c.mov',
      encoding: TransparentEncoding.hevcQuality,
      toSdr: [null, HdrTransfer.pq],
    );
    final cf = collage[collage.indexOf('-filter_complex') + 1];
    expect(cf, contains('[1:V:0]setpts=PTS-STARTPTS,${hdrToSdrFilter(HdrTransfer.pq)},'));
    expect(cf, isNot(contains('[0:V:0]setpts=PTS-STARTPTS,crop')));
    expect(collage, contains('hevc_videotoolbox'));
  });
}
