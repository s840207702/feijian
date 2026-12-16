import 'dart:typed_data';

import 'package:feijian_core/feijian_core.dart';
import 'package:test/test.dart';

import 'native_path.dart';

void main() {
  group('按类型分组', () {
    test('视频、音频、图片各归各的，不支持的丢掉，组内顺序不变', () {
      final g = groupByConvertKind([
        '/a/1.MP4',
        '/a/x.heic',
        '/a/2.mov',
        '/a/s.Mp3',
        '/a/说明.txt',
        '/a/y.PNG',
        '/a/z.gif',
      ]);
      expect(g.keys, [ConvertKind.video, ConvertKind.audio, ConvertKind.image]);
      expect(groupByConvertKind(['/a/b.pdf', '/a/1.mp4']).keys, [ConvertKind.video, ConvertKind.pdf]);
      expect(g[ConvertKind.video], ['/a/1.MP4', '/a/2.mov']);
      expect(g[ConvertKind.audio], ['/a/s.Mp3']);
      expect(g[ConvertKind.image], ['/a/x.heic', '/a/y.PNG']);
    });

    test('常见图片格式都认，GIF 不算图片，PDF 单独一类', () {
      for (final ext in ['jpg', 'jpeg', 'png', 'webp', 'heic', 'heif', 'avif', 'bmp', 'tif', 'tiff']) {
        expect(convertKindOf('a.$ext'), ConvertKind.image, reason: ext);
      }
      expect(convertKindOf('a.gif'), isNull);
      expect(convertKindOf('a.pdf'), ConvertKind.pdf);
      expect(convertKindOf('合同.PDF'), ConvertKind.pdf);
    });
  });

  group('存成什么格式', () {
    String graph(List<String> args) => args[args.indexOf('-filter_complex') + 1];

    test('转成 JPG：带透明背景的存 PNG，其余存 JPG；别的格式照转', () {
      expect(imageTargetFormat(ImageFormat.jpg, hasAlpha: false), ImageFormat.jpg);
      expect(imageTargetFormat(ImageFormat.jpg, hasAlpha: true), ImageFormat.png);
      expect(imageTargetFormat(ImageFormat.webp, hasAlpha: true), ImageFormat.webp);
      expect(imageTargetFormat(ImageFormat.avif, hasAlpha: false), ImageFormat.avif);
    });

    test('图标：放原图装得下的几种尺寸，太小的图至少放 16', () {
      expect(icoSizesFor(4000), [16, 32, 48, 64, 128, 256]);
      expect(icoSizesFor(100), [16, 32, 48, 64]);
      expect(icoSizesFor(10), [16]);
    });

    test('图标的命令：缩进透明正方形，分几路缩到各个尺寸，存成 ICO', () {
      final args = imageArgs(input: 'a.jpg', output: 'a.ico', format: ImageFormat.ico, iconSizes: [16, 32, 256]);
      final g = graph(args);
      expect(g, contains('scale=256:256:force_original_aspect_ratio=decrease'));
      expect(g, contains('pad=256:256:(ow-iw)/2:(oh-ih)/2:color=black@0,split=3[s0][s1][s2]'));
      expect(g, contains('[s0]scale=16:16:flags=lanczos[o0]'));
      expect(g, contains('[s2]scale=256:256:flags=lanczos[o2]'));
      expect(args, containsAllInOrder(['-map', '[o0]', '-map', '[o1]', '-map', '[o2]']));
      expect(args, containsAllInOrder(['-c:v', 'png', '-f', 'ico', 'a.ico']));
    });

    test('AVIF：存 4:4:4；带透明的透明度单独存一路', () {
      final plain = imageArgs(input: 'a.jpg', output: 'a.avif', format: ImageFormat.avif);
      expect(graph(plain), endsWith('format=yuv444p[o]'));
      expect(plain, containsAllInOrder(['-c:v', 'libaom-av1', '-still-picture', '1']));
      final alpha = imageArgs(input: 'a.png', output: 'a.avif', format: ImageFormat.avif, hasAlpha: true);
      expect(graph(alpha), endsWith('format=yuva444p,split[c][a];[c]format=yuv444p[o];[a]alphaextract[al]'));
      expect(alpha, containsAllInOrder(['-map', '[o]', '-map', '[al]']));
    });

    test('压缩：照片存 JPG，带透明的和 WebP 存 WebP，AVIF 保持 AVIF', () {
      expect(imageCompressFormat('a.png', hasAlpha: false), ImageFormat.jpg);
      expect(imageCompressFormat('a.png', hasAlpha: true), ImageFormat.webp);
      expect(imageCompressFormat('a.avif', hasAlpha: true), ImageFormat.avif);
      expect(imageCompressFormat('a.png', hasAlpha: true), ImageFormat.webp);
      expect(imageCompressFormat('a.webp', hasAlpha: false), ImageFormat.webp);
      expect(imageCompressFormat('a.heic', hasAlpha: false), ImageFormat.jpg);
    });

    test('.jpeg 也算已经是 JPG', () {
      expect(ImageFormat.jpg.matches('.jpeg'), isTrue);
      expect(ImageFormat.png.matches('.jpeg'), isFalse);
    });
  });

  group('FFmpeg 参数', () {
    String graph(List<String> args) => args[args.indexOf('-filter_complex') + 1];

    test('普通图片转 JPG：最高质量、去掉附带信息、只出一张', () {
      final args = imageArgs(input: 'a.png', output: 'a.jpg', format: ImageFormat.jpg);
      expect(graph(args), '[0:v:0]sidedata=mode=delete,format=rgb24[o]');
      expect(args, containsAllInOrder(['-map', '[o]', '-map_metadata', '-1', '-frames:v', '1']));
      expect(args, containsAllInOrder(['-c:v', 'mjpeg', '-q:v', '2']));
      expect(args.last, 'a.jpg');
    });

    test('切块存的 HEIC 从整组读；P3 先换算成 sRGB', () {
      final g = graph(
        imageArgs(input: 'a.heic', output: 'a.jpg', format: ImageFormat.jpg, tileGrid: 0, displayP3: true),
      );
      expect(g, startsWith('[0:g:0]format=gbrp,zscale=primariesin=smpte432'));
      expect(g, contains('primaries=bt709'));
    });

    test('缩小：长边不超过目标，不放大', () {
      final g = graph(imageArgs(input: 'a.jpg', output: 'b.jpg', format: ImageFormat.jpg, maxEdge: 1920));
      expect(g, contains("scale='min(iw,1920)':'min(ih,1920)':force_original_aspect_ratio=decrease"));
    });

    test('带透明：存 JPG 垫白底，存 PNG、WebP 保留透明', () {
      final jpg = graph(imageArgs(input: 'a.png', output: 'a.jpg', format: ImageFormat.jpg, hasAlpha: true));
      expect(jpg, contains('color=white'));
      expect(jpg, endsWith('format=rgb24[o]'));
      for (final f in [ImageFormat.png, ImageFormat.webp]) {
        final g = graph(imageArgs(input: 'a.png', output: 'a${f.extension}', format: f, hasAlpha: true));
        expect(g, isNot(contains('color=white')));
        expect(g, endsWith('format=rgba[o]'));
      }
    });

    test('压缩档位对应不同的质量；WebP 不带 -update（它的封装不认）', () {
      final jpg = imageArgs(input: 'a.jpg', output: 'b.jpg', format: ImageFormat.jpg, quality: ImageQuality.balanced);
      expect(jpg, containsAllInOrder(['-q:v', '6']));
      final webp = imageArgs(
        input: 'a.webp',
        output: 'b.webp',
        format: ImageFormat.webp,
        quality: ImageQuality.balanced,
      );
      expect(webp, containsAllInOrder(['-c:v', 'libwebp', '-quality', '80']));
      expect(webp, isNot(contains('-update')));
    });
  });

  group('输出文件名', () {
    test('转格式、做图标用原名，压缩带“压缩”', () {
      bool free(String _) => false;
      expect(
        imageOutputPath(
          native('/in/照片.heic'),
          native('/out'),
          action: ImageAction.format,
          format: ImageFormat.jpg,
          taken: free,
        ),
        native('/out/照片.jpg'),
      );
      expect(
        imageOutputPath(
          native('/in/a.png'),
          native('/out'),
          action: ImageAction.ico,
          format: ImageFormat.ico,
          taken: free,
        ),
        native('/out/a.ico'),
      );
      expect(
        imageOutputPath(
          native('/in/a.png'),
          native('/out'),
          action: ImageAction.compress,
          format: ImageFormat.jpg,
          taken: free,
        ),
        native('/out/a_压缩.jpg'),
      );
    });

    test('重名加序号；不会盖掉原图', () {
      expect(
        imageOutputPath(
          native('/in/a.png'),
          native('/out'),
          action: ImageAction.format,
          format: ImageFormat.jpg,
          taken: (c) => c == native('/out/a.jpg') || c == native('/out/a_1.jpg'),
        ),
        native('/out/a_2.jpg'),
      );
      expect(
        imageOutputPath(
          native('/out/a.jpg'),
          native('/out'),
          action: ImageAction.format,
          format: ImageFormat.jpg,
          taken: (_) => false,
        ),
        native('/out/a_1.jpg'),
      );
    });

    test('文件夹名', () {
      expect(imageFolderName(DateTime(2026, 12, 11, 9, 5, 7)), '非丨图片_20261211_090507');
    });
  });

  group('色彩配置', () {
    /// 造一份最小的配置：头 128 字节 + 标签表 + 红、绿两个基色。
    Uint8List profile(double redX, double greenX) {
      final b = ByteData(132 + 24 + 40);
      b.setUint32(0, b.lengthInBytes);
      for (final (i, c) in 'acsp'.codeUnits.indexed) {
        b.setUint8(36 + i, c);
      }
      b.setUint32(128, 2);
      void tag(int n, String name, double x) {
        final entry = 132 + n * 12, at = 156 + n * 20;
        for (final (i, c) in name.codeUnits.indexed) {
          b.setUint8(entry + i, c);
        }
        b.setUint32(entry + 4, at);
        b.setUint32(entry + 8, 20);
        for (final (i, c) in 'XYZ '.codeUnits.indexed) {
          b.setUint8(at + i, c);
        }
        b.setInt32(at + 8, (x * 65536).round());
      }

      tag(0, 'rXYZ', redX);
      tag(1, 'gXYZ', greenX);
      return b.buffer.asUint8List();
    }

    test('按基色坐标认 P3，sRGB 不算', () {
      expect(iccIsDisplayP3(profile(0.5151, 0.2920)), isTrue);
      expect(iccIsDisplayP3(profile(0.4361, 0.3851)), isFalse);
      expect(iccIsDisplayP3(Uint8List(10)), isFalse);
    });

    test('从文件开头找出配置：前面有别的数据也能定位', () {
      final icc = profile(0.5151, 0.2920);
      final file = Uint8List.fromList([...List.filled(300, 7), ...icc, ...List.filled(50, 9)]);
      expect(findIccProfile(file), icc);
      expect(findIccProfile(Uint8List.fromList(List.filled(500, 7))), isNull);
    });

    test('PNG 里的配置是压缩的，用传入的解压函数读', () {
      final icc = profile(0.5151, 0.2920);
      List<int> chunk(String type, List<int> data) => [
        (data.length >> 24) & 255, (data.length >> 16) & 255, (data.length >> 8) & 255, data.length & 255, //
        ...type.codeUnits, ...data, 0, 0, 0, 0,
      ];
      final png = Uint8List.fromList([
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
        ...chunk('IHDR', List.filled(13, 0)),
        ...chunk('iCCP', [...'P3'.codeUnits, 0, 0, 1, 2, 3]),
        ...chunk('IDAT', [0]),
      ]);
      Uint8List? seen;
      final found = findIccProfile(
        png,
        inflate: (z) {
          seen = z;
          return icc;
        },
      );
      expect(seen, [1, 2, 3]);
      expect(found, icc);
      expect(findIccProfile(png), isNull, reason: '没有解压函数时读不了');
    });
  });

  group('PDF', () {
    test('页码后缀：位数跟着总页数走，只有一页不加', () {
      expect(pdfPageSuffix(1, 1), '');
      expect(pdfPageSuffix(3, 9), '_第03页');
      expect(pdfPageSuffix(3, 20), '_第03页');
      expect(pdfPageSuffix(7, 120), '_第007页');
      expect(pdfPageSuffix(120, 120), '_第120页');
    });

    test('成品路径：带后缀，重名加序号，不盖掉原文件', () {
      bool free(String _) => false;
      expect(
        pdfOutputPath(native('/in/合同.pdf'), native('/out'), suffix: '_第01页', extension: '.jpg', taken: free),
        native('/out/合同_第01页.jpg'),
      );
      expect(
        pdfOutputPath(native('/in/合同.pdf'), native('/out'), extension: '.png', taken: free),
        native('/out/合同.png'),
      );
      expect(
        pdfOutputPath(
          native('/in/a.pdf'),
          native('/out'),
          suffix: '_合并',
          extension: '.pdf',
          taken: (c) => c == native('/out/a_合并.pdf'),
        ),
        native('/out/a_合并_1.pdf'),
      );
      // 图片合成 PDF、成品和原文件在同一个文件夹同名时。
      expect(
        pdfOutputPath(native('/out/a.pdf'), native('/out'), extension: '.pdf', taken: free),
        native('/out/a_1.pdf'),
      );
      expect(
        pdfOutputPath(native('/in/截图.png'), native('/out'), suffix: '_等12张', extension: '.pdf', taken: free),
        native('/out/截图_等12张.pdf'),
      );
    });

    test('文件夹名', () {
      expect(pdfFolderName(DateTime(2026, 12, 11, 23, 30, 5)), '非丨PDF_20261211_233005');
    });

    test('页面转图片的尺寸：200 DPI，特别大的页面封顶', () {
      expect(pdfRenderSize(595, 842), (1653, 2339)); // A4
      expect(pdfRenderSize(842, 595), (2339, 1653));
      // 2 米长的海报：长边封顶 6000，比例不变。
      final (w, h) = pdfRenderSize(2835, 5669);
      expect(h, 6000);
      expect(w, closeTo(3000, 2));
      expect(pdfRenderSize(0.1, 0.1), (1, 1));
    });

    test('图片放进 PDF 的页面：同比例，长边 842 点', () {
      expect(pdfPageSizeForImage(1600, 900), (842.0, 842.0 * 900 / 1600));
      expect(pdfPageSizeForImage(3024, 4032), (842.0 * 3024 / 4032, 842.0));
      expect(pdfPageSizeForImage(1000, 1000), (842.0, 842.0));
      expect(pdfPageSizeForImage(0, 0), (595.0, 842.0));
    });

    test('四件事：两种转图片、拆、合', () {
      expect(PdfAction.values.where((a) => a.toImage), [PdfAction.toJpg, PdfAction.toPng]);
      expect(
        imageOutputPath(
          native('/in/a.png'),
          native('/out'),
          action: ImageAction.pdf,
          format: ImageFormat.jpg,
          taken: (_) => false,
        ),
        native('/out/a.jpg'),
      );
    });
  });
}
