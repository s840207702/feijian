import 'package:feijian_core/feijian_core.dart';
import 'package:test/test.dart';

void main() {
  group('成片码率的依据', () {
    test('按画面大小给：1080p 30 帧约 5M，4K 更多，小画面不低于 1M', () {
      expect(const VideoRate(width: 1920, height: 1080, fps: 30).standard, closeTo(5000000, 30000));
      expect(const VideoRate(width: 3840, height: 2160, fps: 30).standard, closeTo(20000000, 100000));
      expect(const VideoRate(width: 3840, height: 2160, fps: 120).standard, closeTo(40000000, 200000));
      expect(const VideoRate(width: 320, height: 240).standard, 1000000);
    });

    test('上限跟原片挂钩，按原片的格式放宽：AV1 压得狠，换成 H.264 要多给', () {
      VideoRate of(String codec, int bitRate) =>
          VideoRate(width: 1920, height: 1080, fps: 30, sourceBitRate: bitRate, sourceCodec: codec);
      expect(of('h264', 4000000).cap, 6000000);
      expect(of('hevc', 4000000).cap, 10000000);
      expect(of('av1', 2000000).cap, 8000000);
      expect(of('mpeg2video', 4000000).cap, 6000000);
      // 原片码率极低：上限不低于每像素 0.015 比特。
      expect(of('h264', 100000).cap, closeTo(933120, 10));
      expect(const VideoRate(width: 1920, height: 1080).cap, isNull);
      // 只能按码率编的编码器：按画面大小给，但不超过上限。
      expect(of('h264', 2000000).target, 3000000);
      expect(of('h264', 20000000).target, closeTo(5000000, 30000));
    });

    test('读错的尺寸、帧率和离谱的码率都给出能用的数', () {
      const odd = VideoRate(width: 0, height: -1, fps: double.nan, sourceBitRate: 10, sourceCodec: 'h264');
      expect(odd.standard, closeTo(5000000, 30000));
      expect(odd.cap, greaterThanOrEqualTo(VideoRate.minCap));
      // 800 Mbps 的原片：上限封在 FFmpeg 缓冲参数装得下的范围里（上限的两倍不超过 32 位）。
      const huge = VideoRate(width: 3840, height: 2160, sourceBitRate: 800000000, sourceCodec: 'av1');
      expect(huge.cap, VideoRate.maxCap);
      expect(huge.cap! * 2, lessThan(2147483647));
      expect(rateSamplePoints(double.nan), isEmpty);
      expect(rateSamplePoints(double.infinity), isEmpty);
    });

    test('CPU：CRF 加码率上限；不知道原片码率就不封顶', () {
      const rate = VideoRate(width: 1920, height: 1080, sourceBitRate: 2000000, sourceCodec: 'h264');
      expect(
        h264EncodeArgs(H264Encoder.x264, crf: 20, rate: rate).join(' '),
        '-c:v libx264 -preset veryfast -crf 20 -maxrate 3000000 -bufsize 6000000 -threads 4',
      );
      expect(
        h264EncodeArgs(H264Encoder.x264, rate: const VideoRate(width: 1920, height: 1080)).join(' '),
        '-c:v libx264 -preset veryfast -crf 23 -threads 4',
      );
    });

    test('VideoToolbox：能按画质编就按画质；试编估出来超上限的改成按上限编；Intel 上按码率', () {
      const quality = VideoRate(
        width: 1920,
        height: 1080,
        sourceBitRate: 2000000,
        sourceCodec: 'h264',
        hardwareQuality: true,
      );
      expect(h264EncodeArgs(H264Encoder.videoToolbox, rate: quality).join(' '), '-c:v h264_videotoolbox -q:v 65');
      expect(
        h264EncodeArgs(H264Encoder.videoToolbox, crf: 20, rate: quality).join(' '),
        '-c:v h264_videotoolbox -q:v 70',
      );
      expect(
        h264EncodeArgs(H264Encoder.videoToolbox, rate: quality.withSample(2500000)).join(' '),
        '-c:v h264_videotoolbox -q:v 65',
      );
      expect(
        h264EncodeArgs(H264Encoder.videoToolbox, rate: quality.withSample(4000000)).join(' '),
        '-c:v h264_videotoolbox -b:v 3000000 -maxrate 4800000 -bufsize 6000000',
      );
      const intel = VideoRate(width: 3840, height: 2160, fps: 30, sourceBitRate: 50000000, sourceCodec: 'h264');
      expect(
        h264EncodeArgs(H264Encoder.videoToolbox, rate: intel).join(' '),
        '-c:v h264_videotoolbox -b:v 19906560 -maxrate 31850496 -bufsize 39813120',
      );
      // Windows 的硬件编码器同样按码率，保留各自的 -preset。
      expect(
        h264EncodeArgs(H264Encoder.nvenc, rate: intel).join(' '),
        startsWith('-c:v h264_nvenc -preset fast -b:v 19906560'),
      );
      // 不给依据：沿用固定的 5M。
      expect(h264EncodeArgs(H264Encoder.videoToolbox).join(' '), contains('-b:v 5M -maxrate 8M'));
    });

    test('成片用 H.265：换成对应的编码器，码率和上限按 0.75 折算，带 hvc1 标记', () {
      const rate = VideoRate(
        width: 1920,
        height: 1080,
        fps: 30,
        sourceBitRate: 2000000,
        sourceCodec: 'h264',
        hardwareQuality: true,
        hevc: true,
      );
      expect(rate.cap, 2250000);
      expect(rate.standard, closeTo(3732480, 10));
      expect(
        h264EncodeArgs(H264Encoder.videoToolbox, crf: 20, rate: rate).join(' '),
        '-c:v hevc_videotoolbox -q:v 70 -tag:v hvc1',
      );
      expect(
        h264EncodeArgs(H264Encoder.videoToolbox, rate: rate.withSample(3000000)).join(' '),
        '-c:v hevc_videotoolbox -b:v 2250000 -maxrate 3600000 -bufsize 4500000 -tag:v hvc1',
      );
      expect(
        h264EncodeArgs(H264Encoder.x264, crf: 20, rate: rate).join(' '),
        '-c:v libx265 -preset veryfast -crf 22 -maxrate 2250000 -bufsize 4500000 -x265-params log-level=error:pools=4 -tag:v hvc1',
      );
      expect(
        h264EncodeArgs(H264Encoder.nvenc, rate: rate).join(' '),
        startsWith('-c:v hevc_nvenc -preset fast -b:v 2250000'),
      );
      expect(encoderTestArgs(H264Encoder.qsv, hevc: true), contains('hevc_qsv'));
      // AMD 没有 -preset medium，用它自己的档位写法。
      expect(h264EncodeArgs(H264Encoder.amf, rate: rate).join(' '), startsWith('-c:v hevc_amf -quality balanced -b:v'));
      expect(h264EncodeArgs(H264Encoder.amf).join(' '), startsWith('-c:v h264_amf -quality balanced -b:v 5M'));
      expect(
        rateSampleArgs(input: 'a', output: 'b', seconds: 1, duration: 3, quality: 60, hevc: true),
        contains('hevc_videotoolbox'),
      );
    });

    test('HDR 原片：保留时一定是 10 位 H.265 并写上色彩标记；水印压暗后在 10 位里叠', () {
      expect(HdrTransfer.of('arib-std-b67'), HdrTransfer.hlg);
      expect(HdrTransfer.of('smpte2084'), HdrTransfer.pq);
      expect(HdrTransfer.of('bt709'), isNull);
      expect(HdrTransfer.of(null), isNull);

      const rate = VideoRate(width: 1080, height: 1920, hardwareQuality: true, hdr: HdrTransfer.hlg);
      expect(rate.hevc, isTrue, reason: 'H.264 装不了 HDR');
      expect(rate.pixelFormat, 'yuv420p10le');
      expect(
        h264EncodeArgs(H264Encoder.videoToolbox, crf: 20, rate: rate).join(' '),
        '-c:v hevc_videotoolbox -q:v 70 -tag:v hvc1 -profile:v main10 '
        '-color_primaries bt2020 -color_trc arib-std-b67 -colorspace bt2020nc',
      );
      final cpu = h264EncodeArgs(H264Encoder.x264, rate: rate).join(' ');
      expect(cpu, startsWith('-c:v libx265 '));
      expect(cpu, isNot(contains('-profile:v')));
      expect(cpu, endsWith('-color_trc arib-std-b67 -colorspace bt2020nc'));

      final keep = watermarkArgs(
        input: 'a.mov',
        overlayPng: 'w.png',
        output: 'o.mov',
        encoder: H264Encoder.x264,
        seed: 1,
        rate: rate,
      );
      final filter = keep[keep.indexOf('-filter_complex') + 1];
      expect(
        filter,
        contains('setsar=1,format=yuv420p10le,${hdrTagFilter(HdrTransfer.hlg)},$dropDolbyVisionFilter[base]'),
      );
      expect(rate.worthSampling, isFalse, reason: '试编是 8 位的，和 10 位成片对不上');
      expect(filter, contains('[1:v]colorchannelmixer=rr=0.75:gg=0.75:bb=0.75,scale=out_color_matrix=bt2020nc'));
      expect(filter, contains('[base][wmk]overlay='));
      expect(filter, contains(':format=yuv420p10'));
      expect(filter, endsWith(',format=yuv420p10le[v]'));
      // 带 zscale 时水印图按色彩科学换到 HDR（彩色 logo 不偏色），普通白色放在 203 尼特。
      final exact = watermarkArgs(
        input: 'a.mov',
        overlayPng: 'w.png',
        output: 'o.mov',
        encoder: H264Encoder.x264,
        seed: 1,
        rate: rate,
        exactHdrColor: true,
      );
      final exactFilter = exact[exact.indexOf('-filter_complex') + 1];
      expect(
        exactFilter,
        contains(
          '[1:v]format=gbrap,zscale=pin=bt709:tin=iec61966-2-1:rin=full:p=bt2020:t=arib-std-b67:m=bt2020nc:r=limited:npl=203,format=yuva420p10le[wmk];',
        ),
      );
      expect(exactFilter, isNot(contains('colorchannelmixer')));
      // PQ 的普通白色更低。
      const pq = VideoRate(width: 1080, height: 1920, hdr: HdrTransfer.pq);
      final pqArgs = watermarkArgs(
        input: 'a.mov',
        overlayPng: 'w.png',
        output: 'o.mov',
        encoder: H264Encoder.x264,
        seed: 1,
        rate: pq,
        style: const WatermarkStyle(placement: WatermarkPlacement.tile),
      );
      expect(pqArgs[pqArgs.indexOf('-filter_complex') + 1], contains('rr=0.58'));
      expect(pqArgs[pqArgs.indexOf('-filter_complex') + 1], contains('[wmk][base]scale2ref'));

      final split = subclipArgs(
        input: 'a.mov',
        segment: const Segment(0, 2),
        output: 'o.mp4',
        encoder: H264Encoder.x264,
        rate: rate,
      );
      expect(split[split.indexOf('-pix_fmt') + 1], 'yuv420p10le');
      expect(split[split.indexOf('-filter_complex') + 1], contains(',${hdrTagFilter(HdrTransfer.hlg)},crop='));
    });

    test('HDR 原片转成普通画面：水印、分割、混剪、预览都先过转换滤镜', () {
      const rate = VideoRate(width: 1080, height: 1920);
      final sdr = hdrToSdrFilter(HdrTransfer.hlg);
      // 色彩标记不全、奇数尺寸的素材也转得了；转完不带 HDR 的亮度信息。
      expect(
        sdr,
        startsWith('crop=trunc(iw/2)*2:trunc(ih/2)*2,setparams=color_primaries=bt2020:color_trc=arib-std-b67:'),
      );
      expect(sdr, endsWith('type=CONTENT_LIGHT_LEVEL'));
      expect(hdrToSdrFilter(HdrTransfer.pq), contains('color_trc=smpte2084'));
      String filterOf(List<String> args) => args[args.indexOf('-filter_complex') + 1];
      final wm = watermarkArgs(
        input: 'a.mov',
        overlayPng: 'w.png',
        output: 'o.mov',
        encoder: H264Encoder.x264,
        seed: 1,
        rate: rate,
        toSdr: HdrTransfer.hlg,
      );
      expect(filterOf(wm), startsWith('[0:V:0]$sdr,scale='));
      expect(filterOf(wm), endsWith(',format=yuv420p[v]'));
      expect(
        filterOf(watermarkPreviewFrameArgs(input: 'a.mov', output: 'f.png', seconds: 1, toSdr: HdrTransfer.hlg)),
        startsWith('[0:V:0]${hdrShrinkFilter(kWatermarkPreviewLongSide, kWatermarkPreviewLongSide)},$sdr,'),
      );
      expect(
        filterOf(watermarkPreviewFrameArgs(input: 'a.mov', output: 'f.png', seconds: 1)),
        isNot(contains('zscale')),
      );

      final split = subclipArgs(
        input: 'a.mov',
        segment: const Segment(0, 2),
        output: 'o.mp4',
        encoder: H264Encoder.x264,
        rate: rate,
        toSdr: HdrTransfer.hlg,
      );
      expect(filterOf(split), contains('setpts=PTS-STARTPTS,$sdr,crop='));
      expect(split[split.indexOf('-pix_fmt') + 1], 'yuv420p');

      final montage = montageArgs(
        pieces: const [
          MontagePiece(input: 'a.mov', start: 0, duration: 2),
          MontagePiece(input: 'b.mp4', start: 0, duration: 2),
        ],
        output: 'o.mp4',
        width: 1080,
        height: 1920,
        encoder: H264Encoder.x264,
        hdrInputs: const {'a.mov': HdrTransfer.hlg},
      );
      final parts = filterOf(montage).split(';');
      expect(
        parts.firstWhere((f) => f.startsWith('[0:v]')),
        contains('fps=30:start_time=0,${hdrShrinkFilter(1080, 1920)},$sdr,'),
      );
      expect(parts.firstWhere((f) => f.startsWith('[1:v]')), isNot(contains('zscale')));
    });

    test('高码率素材不用试编；短视频不试编', () {
      VideoRate of(int bitRate) =>
          VideoRate(width: 1920, height: 1080, fps: 30, sourceBitRate: bitRate, hardwareQuality: true);
      expect(of(3000000).worthSampling, isTrue);
      expect(of(15000000).worthSampling, isFalse);
      expect(
        const VideoRate(width: 1920, height: 1080, sourceBitRate: 3000000).worthSampling,
        isFalse,
        reason: '不是画质模式不用试',
      );
      expect(rateSamplePoints(5), isEmpty);
      expect(rateSamplePoints(100).map((s) => s.seconds), [18.5, 48.5, 78.5]);
    });

    test('混剪：上限取素材里最高的；有素材读不到码率就不封顶', () {
      MontageClip clip(int? bitRate, String codec) =>
          MontageClip(path: 'a', relativePath: 'a', duration: 10, bitRate: bitRate, codec: codec);
      final rate = montageRate([clip(8000000, 'h264'), clip(4000000, 'hevc')], width: 1080, height: 1920);
      expect(rate.cap, 12000000);
      expect(montageRate([clip(8000000, 'h264'), clip(null, 'h264')], width: 1080, height: 1920).cap, isNull);
    });
  });
}
