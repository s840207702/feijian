import 'package:feijian_core/feijian_core.dart';
import 'package:test/test.dart';

void main() {
  group('字号', () {
    test('文字外框约为画面面积的 1/150', () {
      final size = watermarkFontSize(1080, 1920, '非哥出品');
      final area = 4 * size * size * 1.25;
      expect(area, closeTo(1080 * 1920 / 150, 1));
    });

    test('英文字符按窄字计算，比同样字数的中文更大', () {
      expect(watermarkFontSize(1920, 1080, 'feige'), greaterThan(watermarkFontSize(1920, 1080, '非哥出品了')));
    });

    test('有上下限', () {
      expect(watermarkFontSize(100, 100, '一段很长很长很长很长很长很长的水印文字'), 12);
      expect(watermarkFontSize(0, 0, 'x'), 12);
    });
  });

  group('叠加滤镜', () {
    test('按周期显示：前 2 秒显示、5 秒一个周期', () {
      final f = watermarkOverlayFilter(const PerCyclePosition(3));
      expect(f, contains("enable='lt(mod(t,5),2)'"));
      expect(f, contains('floor(t/5)+3'));
      expect(f, contains('clip(W/4+('));
      expect(f, contains('W-w'));
    });

    test('预览用固定位置，不按时间开关', () {
      final f = watermarkOverlayFilter(const FixedPosition(0.25, 0.5), timed: false);
      expect(f, contains('W/4+(0.2500)*W/2'));
      expect(f, contains('H/4+(0.5000)*H/2'));
      expect(f, isNot(contains('enable')));
    });
  });

  group('样式', () {
    test('默认：白字带阴影、50%、21°、随机位置、显示 2 秒隐藏 3 秒', () {
      const d = WatermarkStyle();
      expect((d.color, d.opacity, d.angle, d.edge), (0xFFFFFF, 0.5, 21, WatermarkEdge.shadow));
      expect(
        (d.placement, d.always, d.showSeconds, d.hideSeconds, d.cycleSeconds),
        (WatermarkPlacement.roam, false, 2, 3, 5),
      );
    });

    test('存取一致；坏数据退回默认或收进范围', () {
      final s = const WatermarkStyle().copyWith(
        color: 0xFF3B30,
        opacity: 0.8,
        scale: 1.5,
        angle: -30,
        bold: true,
        edge: WatermarkEdge.outline,
        placement: WatermarkPlacement.fixed,
        anchor: WatermarkAnchor.topLeft,
        density: WatermarkDensity.dense,
        always: true,
        showSeconds: 4,
        hideSeconds: 10,
      );
      expect(WatermarkStyle.fromJson(s.toJson()), s);
      expect(WatermarkStyle.fromJson(null), const WatermarkStyle());
      expect(WatermarkStyle.fromJson({'color': 0x1000000}).color, 0xFFFFFF);
      expect(WatermarkStyle.fromJson({'color': -5}).color, 0xFFFFFF);
      expect(WatermarkStyle.fromJson('坏的'), const WatermarkStyle());
      final bad = WatermarkStyle.fromJson({
        'color': 'red',
        'opacity': 9,
        'scale': -1,
        'angle': 400,
        'edge': '不存在',
        'show': 0,
        'hide': 99999,
        'bold': 'yes',
      });
      expect((bad.color, bad.opacity, bad.scale, bad.angle), (0xFFFFFF, 1, 0.5, 45));
      expect((bad.edge, bad.showSeconds, bad.hideSeconds, bad.bold), (WatermarkEdge.shadow, 1, 120, false));
    });

    test('只有影响水印图的项才改变 imageKey', () {
      const d = WatermarkStyle();
      expect(d.copyWith(showSeconds: 9, anchor: WatermarkAnchor.top, always: true).imageKey, d.imageKey);
      expect(d.copyWith(placement: WatermarkPlacement.fixed).imageKey, d.imageKey);
      for (final other in [
        d.copyWith(color: 0),
        d.copyWith(opacity: 0.6),
        d.copyWith(scale: 1.2),
        d.copyWith(angle: 0),
        d.copyWith(bold: true),
        d.copyWith(edge: WatermarkEdge.none),
        d.copyWith(placement: WatermarkPlacement.tile),
        d.copyWith(placement: WatermarkPlacement.tile, density: WatermarkDensity.dense),
      ]) {
        expect(other.imageKey, isNot(d.imageKey));
      }
    });

    test('相等要逐项比：不平铺时疏密不同也算不同（否则“恢复默认”会漏掉它）', () {
      const d = WatermarkStyle();
      final dense = d.copyWith(density: WatermarkDensity.dense);
      expect(dense.imageKey, d.imageKey);
      expect(dense == d, isFalse);
      expect(d.copyWith(opacity: 0.504) == d, isFalse);
    });

    test('哪些改动会让预览图变样：节奏不会，九宫格只在“固定”时会', () {
      const d = WatermarkStyle();
      expect(d.looksSameAs(d.copyWith(always: true, showSeconds: 9, hideSeconds: 9)), isTrue);
      expect(d.looksSameAs(d.copyWith(anchor: WatermarkAnchor.top)), isTrue);
      final fixed = d.copyWith(placement: WatermarkPlacement.fixed);
      expect(fixed.looksSameAs(fixed.copyWith(anchor: WatermarkAnchor.top)), isFalse);
      expect(d.looksSameAs(fixed), isFalse);
      expect(d.looksSameAs(d.copyWith(color: 0)), isFalse);
    });

    test('字号跟大小倍数走，平铺更小；不另设像素下限（缩小的预览才能和成片成比例）', () {
      final tiny = watermarkStyledFontSize(
        const WatermarkStyle(placement: WatermarkPlacement.tile, scale: 0.5),
        3840,
        2160,
        '字' * 30,
      );
      expect(tiny, closeTo(watermarkFontSize(3840, 2160, '字' * 30) * 0.5 * kWatermarkTileScale, 0.01));
      final base = watermarkFontSize(1920, 1080, '非哥出品');
      expect(watermarkStyledFontSize(const WatermarkStyle(scale: 2), 1920, 1080, '非哥出品'), closeTo(base * 2, 0.01));
      expect(
        watermarkStyledFontSize(const WatermarkStyle(placement: WatermarkPlacement.tile), 1920, 1080, '非哥出品'),
        closeTo(base * kWatermarkTileScale, 0.01),
      );
    });

    test('固定位置：贴九个点，离边缘留短边的 4%，不按周期换位', () {
      String f(WatermarkAnchor a) => watermarkOverlayFilter(
        const PerCyclePosition(3),
        style: WatermarkStyle(placement: WatermarkPlacement.fixed, anchor: a),
      );
      expect(
        f(WatermarkAnchor.topLeft),
        contains("x='clip(min(W,H)*0.04,0,max(0,W-w))':y='clip(min(W,H)*0.04,0,max(0,H-h))'"),
      );
      expect(
        f(WatermarkAnchor.bottomRight),
        contains("x='clip(W-w-min(W,H)*0.04,0,max(0,W-w))':y='clip(H-h-min(W,H)*0.04,"),
      );
      expect(f(WatermarkAnchor.center), contains("x='clip((W-w)/2,0,max(0,W-w))':y='clip((H-h)/2,"));
      expect(f(WatermarkAnchor.center), isNot(contains('floor(t/')));
      expect(f(WatermarkAnchor.center), contains("enable='lt(mod(t,5),2)'"));
    });

    test('平铺：从左上角整幅盖上去', () {
      final f = watermarkOverlayFilter(
        const PerCyclePosition(3),
        style: const WatermarkStyle(placement: WatermarkPlacement.tile, always: true),
      );
      expect(f, "overlay=x='0':y='0'");
    });

    test('节奏：一直显示不加开关，随机位置仍每 5 秒换一次；自定秒数时周期 = 显示 + 隐藏', () {
      final always = watermarkOverlayFilter(const PerCyclePosition(7), style: const WatermarkStyle(always: true));
      expect(always, isNot(contains('enable')));
      expect(always, contains('floor(t/5)+7'));
      final custom = watermarkOverlayFilter(
        const PerCyclePosition(7),
        style: const WatermarkStyle(showSeconds: 4, hideSeconds: 6),
      );
      expect(custom, contains("enable='lt(mod(t,10),4)'"));
      expect(custom, contains('floor(t/10)+7'));
    });
  });

  group('FFmpeg 参数', () {
    test('整段加水印：单帧水印图、方形像素偶数宽高、保留音频、H.264 输出', () {
      final args = watermarkArgs(
        input: '/v/a.mp4',
        overlayPng: '/tmp/wm.png',
        output: '/out/a_水印.mp4',
        encoder: H264Encoder.x264,
        seed: 9,
      );
      expect(args, containsAllInOrder(['-i', '/v/a.mp4', '-i', '/tmp/wm.png']));
      expect(args, isNot(contains('-loop')));
      expect(
        args[args.indexOf('-filter_complex') + 1],
        allOf(
          startsWith('[0:V:0]scale=trunc(iw*sar/2)*2:trunc(ih/2)*2,setsar=1[base];[base][1:v]overlay='),
          endsWith(',format=yuv420p[v]'),
          isNot(contains('shortest')),
        ),
      );
      expect(args, containsAllInOrder(['-map', '[v]', '-map', '0:a?', '-c:v', 'libx264']));
      expect(args, containsAllInOrder(['-c:a', 'copy', '-movflags', '+faststart', '/out/a_水印.mp4']));
    });

    test('改用 AAC；mkv 不加 faststart', () {
      final args = watermarkArgs(
        input: 'a.mkv',
        overlayPng: 'w.png',
        output: 'a.mkv',
        encoder: H264Encoder.x264,
        seed: 1,
        copyAudio: false,
      );
      expect(args, containsAllInOrder(['-c:a', 'aac', '-b:a', '192k']));
      expect(args, isNot(contains('-movflags')));
    });

    test('预览分两步：先截一帧按自己的比例缩到长边 1280 以内，再在这张图上叠水印', () {
      final frame = watermarkPreviewFrameArgs(input: 'a.mp4', output: 'f.png', seconds: 3.25);
      expect(frame, containsAllInOrder(['-ss', '3.250', '-i', 'a.mp4']));
      expect(
        frame[frame.indexOf('-filter_complex') + 1],
        allOf(
          startsWith('[0:V:0]scale='),
          endsWith("[base]scale=w='if(gte(iw,ih),min(iw,1280),-2)':h='if(gte(iw,ih),-2,min(ih,1280))',setsar=1[v]"),
        ),
      );
      expect(frame, containsAllInOrder(['-frames:v', '1', 'f.png']));
      final args = watermarkPreviewArgs(frame: 'f.png', overlayPng: 'w.png', output: 'p.png', x: 0.1, y: 0.9);
      expect(args, containsAllInOrder(['-i', 'f.png', '-i', 'w.png']));
      expect(args, isNot(contains('-ss')));
      expect(
        args[args.indexOf('-filter_complex') + 1],
        allOf(startsWith('[0:v][1:v]overlay='), isNot(contains('enable'))),
      );
    });

    test('平铺：水印图先对齐到底图的尺寸再盖上去；其他位置不动水印图', () {
      String graph(WatermarkStyle style) {
        final args = watermarkArgs(
          input: 'a.mp4',
          overlayPng: 'w.png',
          output: 'o.mp4',
          encoder: H264Encoder.x264,
          seed: 1,
          style: style,
        );
        return args[args.indexOf('-filter_complex') + 1];
      }

      expect(
        graph(const WatermarkStyle(placement: WatermarkPlacement.tile, always: true)),
        endsWith("setsar=1[base];[1:v][base]scale2ref[wm][fit];[fit][wm]overlay=x='0':y='0',format=yuv420p[v]"),
      );
      expect(graph(const WatermarkStyle()), allOf(contains('[base][1:v]overlay='), isNot(contains('scale2ref'))));
    });

    test('看原大小：整幅截帧不缩小，叠完水印再裁出对着水印的那一块', () {
      final frame = watermarkPreviewFrameArgs(input: 'a.mp4', output: 'f.png', seconds: 1, fullSize: true);
      expect(frame[frame.indexOf('-filter_complex') + 1], endsWith('setsar=1[base];[base]null[v]'));

      WatermarkCrop crop(WatermarkStyle style, {double x = 0.5, double y = 0.5, int w = 3840, int h = 2160}) =>
          watermarkZoomCrop(style: style, frameWidth: w, frameHeight: h, viewWidth: 800, viewHeight: 440, x: x, y: y);
      // 随机：以水印中心为中心；靠边时不出画面。
      expect(crop(const WatermarkStyle()), (width: 800, height: 440, x: 1520, y: 860));
      expect(crop(const WatermarkStyle(), x: 0, y: 1), (width: 800, height: 440, x: 560, y: 1400));
      // 固定：贴着那个边角。
      WatermarkStyle at(WatermarkAnchor a) => WatermarkStyle(placement: WatermarkPlacement.fixed, anchor: a);
      expect(crop(at(WatermarkAnchor.topLeft)), (width: 800, height: 440, x: 0, y: 0));
      expect(crop(at(WatermarkAnchor.bottomRight)), (width: 800, height: 440, x: 3040, y: 1720));
      expect(crop(at(WatermarkAnchor.top)), (width: 800, height: 440, x: 1520, y: 0));
      // 平铺：正中。画面比预览框小：取整幅。
      expect(crop(const WatermarkStyle(placement: WatermarkPlacement.tile)).x, 1520);
      expect(crop(const WatermarkStyle(), w: 640, h: 360), (width: 640, height: 360, x: 0, y: 0));

      final args = watermarkPreviewArgs(
        frame: 'f.png',
        overlayPng: 'w.png',
        output: 'p.png',
        x: 0.5,
        y: 0.5,
        crop: (width: 800, height: 440, x: 1520, y: 860),
      );
      expect(args[args.indexOf('-filter_complex') + 1], endsWith(',crop=800:440:1520:860[v]'));
    });

    test('从 PNG 文件头读宽高', () {
      final head = [
        0x89,
        0x50,
        0x4E,
        0x47,
        0x0D,
        0x0A,
        0x1A,
        0x0A,
        0,
        0,
        0,
        13,
        73,
        72,
        68,
        82,
        0,
        0,
        5,
        0,
        0,
        0,
        2,
        0xD0,
      ];
      expect(pngSize(head), (1280, 720));
      expect(pngSize(head.sublist(0, 20)), isNull);
      expect(pngSize(List.filled(24, 0)), isNull);
    });

    test('mp4/mov 只拷贝它装得下的音频', () {
      expect(watermarkCanCopyAudio('aac', 'a.mp4'), isTrue);
      expect(watermarkCanCopyAudio('wmav2', 'a.mp4'), isFalse);
      expect(watermarkCanCopyAudio('vorbis', 'a.mov'), isFalse);
      expect(watermarkCanCopyAudio('vorbis', 'a.mkv'), isTrue);
      expect(watermarkCanCopyAudio(null, 'a.mp4'), isTrue);
    });
  });

  group('输出命名（与 4.0 相同）', () {
    final now = DateTime(2026, 11, 29, 8, 5, 3);

    test('单个视频输出到桌面，带时间戳', () {
      expect(watermarkSingleName('/v/采访.mp4', now), '采访_水印_20261129_080503.mp4');
    });

    test('多个视频放进“水印视频_时间”目录', () {
      expect(watermarkBatchFolder(now), '水印视频_20261129_080503');
      expect(watermarkBatchBaseName('/v/采访.MOV'), '采访_水印');
    });

    test('写不了 H.264 的容器改为 mp4', () {
      expect(watermarkOutputExtension('a.MOV'), '.mov');
      expect(watermarkOutputExtension('a.mkv'), '.mkv');
      expect(watermarkOutputExtension('a.rmvb'), '.mp4');
      expect(watermarkOutputExtension('a.wmv'), '.mp4');
      expect(watermarkSingleName('/v/老片.rmvb', now), '老片_水印_20261129_080503.mp4');
    });
  });

  test('格式识别与文件大小', () {
    expect(isWatermarkVideo('/a/b.M2TS'), isTrue);
    expect(isWatermarkVideo('/a/b.webm'), isTrue);
    expect(isWatermarkVideo('/a/b.txt'), isFalse);
    expect(formatFileSize(512), '512.00 B');
    expect(formatFileSize(5 * 1024 * 1024), '5.00 MB');
  });

  test('图片水印的大小：面积约占画面 1/60，跟着大小倍数走；扁长的图不超过画面；认得出图片文件', () {
    const style = WatermarkStyle();
    final (w, h) = watermarkImageSize(style, 1080, 1920, 500, 500);
    expect((w.round(), h.round()), (186, 186));
    final (w2, _) = watermarkImageSize(style.copyWith(scale: 2), 1080, 1920, 500, 500);
    expect(w2, closeTo(w * 2, 0.01));
    final (wt, _) = watermarkImageSize(style.copyWith(placement: WatermarkPlacement.tile), 1080, 1920, 500, 500);
    expect(wt, closeTo(w * kWatermarkTileScale, 0.01));
    // 2000×10 的横幅：按面积算有 2600 多宽，收到画面短边的九成；平铺四成半。
    final (bw, bh) = watermarkImageSize(style, 1080, 1920, 2000, 10);
    expect(bw, closeTo(972, 0.01));
    expect(bh, closeTo(4.86, 0.01));
    expect(
      watermarkImageSize(style.copyWith(placement: WatermarkPlacement.tile), 1080, 1920, 2000, 10).$1,
      closeTo(486, 0.01),
    );
    expect(watermarkImageSize(style, 0, 0, 10, 10), (1, 1));
    expect(isWatermarkImage('/a/Logo.PNG'), isTrue);
    expect(isWatermarkImage('/a/logo.jpeg'), isTrue);
    expect(isWatermarkImage('/a/logo.gif'), isFalse);
    expect(isWatermarkImage('/a/video.mp4'), isFalse);
  });

  test('样式预设：名字收拾干净；同名换掉、满了不收；坏的存档读不坏', () {
    expect(watermarkPresetName('  右下角\n白字  '), '右下角 白字');
    expect(watermarkPresetName('一二三四五六七八九十一二三四'), '一二三四五六七八九十一二');
    expect(watermarkPresetName('   '), '');
    // 按看得见的字数截：表情、国旗不会被劈成半个。
    expect(watermarkPresetName('一二三四五六七八九十一👨‍👩‍👧‍👦🇨🇳'), '一二三四五六七八九十一👨‍👩‍👧‍👦');

    const a = WatermarkPreset('白字', WatermarkStyle());
    final b = WatermarkPreset('平铺', const WatermarkStyle().copyWith(placement: WatermarkPlacement.tile));
    var list = watermarkPresetsWith(const [], a)!;
    list = watermarkPresetsWith(list, b)!;
    expect(list.map((x) => x.name), ['白字', '平铺']);
    // 同名：原地换掉，顺序不变。
    list = watermarkPresetsWith(list, WatermarkPreset('白字', const WatermarkStyle().copyWith(bold: true)))!;
    expect(list.map((x) => x.name), ['白字', '平铺']);
    expect(list.first.style.bold, isTrue);
    // 满了：新名字不收，同名还能换。
    final full = [for (var i = 0; i < kWatermarkPresetLimit; i++) WatermarkPreset('第$i套', const WatermarkStyle())];
    expect(watermarkPresetsWith(full, a), isNull);
    expect(
      watermarkPresetsWith(full, const WatermarkPreset('第3套', WatermarkStyle())),
      hasLength(kWatermarkPresetLimit),
    );

    // 存了再读回来一样。
    final back = watermarkPresetsFromJson([for (final x in list) x.toJson()]);
    expect(back.map((x) => (x.name, x.style)), list.map((x) => (x.name, x.style)));
    // 坏的、没名字的、重名的跳过；不是列表就当没有。
    final messy = watermarkPresetsFromJson([
      1,
      {'name': '', 'style': <String, Object?>{}},
      {
        'name': '好的',
        'style': {'color': 'x'},
      },
      {'name': '好的', 'style': <String, Object?>{}},
      {'name': '没样式'},
      for (var i = 0; i < 20; i++) {'name': '多$i', 'style': <String, Object?>{}},
    ]);
    expect(messy.first.name, '好的');
    expect(messy.first.style, const WatermarkStyle());
    expect(messy, hasLength(kWatermarkPresetLimit));
    expect(watermarkPresetsFromJson('坏了'), isEmpty);
  });
}
