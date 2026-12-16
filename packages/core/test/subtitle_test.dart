import 'package:feijian_core/feijian_core.dart';
import 'package:test/test.dart';

void main() {
  group('字幕文件', () {
    const lines = [SubtitleLine(0, 1.5, '大家好'), SubtitleLine(1.5, 3723.0456, '我是非哥')];

    test('SRT 时间戳', () {
      expect(srtTimestamp(0), '00:00:00,000');
      expect(srtTimestamp(1.5), '00:00:01,500');
      expect(srtTimestamp(3723.0456), '01:02:03,046');
      expect(srtTimestamp(-1), '00:00:00,000');
    });

    test('SRT 内容与 4.0 一致', () {
      expect(buildSrt(lines), '1\n00:00:00,000 --> 00:00:01,500\n大家好\n\n2\n00:00:01,500 --> 01:02:03,046\n我是非哥\n\n');
    });

    test('TXT 每句一行', () {
      expect(buildTxt(lines), '大家好\n我是非哥');
    });
  });

  test('格式、目录名、标题文件名', () {
    expect(isSubtitleSource('/a/b.MP4'), isTrue);
    expect(isSubtitleSource('/a/b.flac'), isTrue);
    expect(isSubtitleSource('/a/b.webm'), isTrue, reason: '5.0 认所有常见音视频（本页下载的 webm 能拖回来）');
    expect(isSubtitleSource('/a/b.txt'), isFalse);
    expect(subtitleExportFolderName(DateTime(2026, 11, 29, 8, 5, 3)), '非丨已提取_20261129_080503');
    expect(subtitleTitleFileName('a/b:c*d?"e<f>g|h#i'), 'a_b_c_d__e_f_g_h_i');
    expect(subtitleTitleFileName('  '), 'video');
    expect(subtitleTitleFileName('长' * 120).length, 100);
    expect(
      asrAudioArgs('in.mp4', 'out.pcm'),
      containsAllInOrder([
        '-map',
        '0:a:0',
        '-af',
        'aresample=async=1:first_pts=0',
        '-vn',
        '-ar',
        '16000',
        '-ac',
        '1',
        '-f',
        's16le',
      ]),
    );
    expect(subtitleTitleFileName('CON'), 'CON_');
    expect(subtitleTitleFileName('标题。。 ..'), '标题。。');
  });

  group('分享链接（移植 4.0 逻辑）', () {
    test('从分享文案里取链接，去掉结尾标点', () {
      expect(
        extractUrlFromText('8.99 复制打开抖音，看看【非哥的作品】 https://v.douyin.com/iAN6vRSx/ Dkx:/ 03/02'),
        'https://v.douyin.com/iAN6vRSx/',
      );
      expect(extractUrlFromText('看这个https://b23.tv/abc123。'), 'https://b23.tv/abc123');
      expect(extractUrlFromText('xhslink.com/a/BC12 来看'), 'https://xhslink.com/a/BC12');
      expect(extractUrlFromText('没有链接'), isNull);
      expect(extractUrlFromText(null), isNull);
    });

    test('识别平台', () {
      expect(detectPlatform('https://v.douyin.com/x/'), VideoPlatform.douyin);
      expect(detectPlatform('https://www.iesdouyin.com/share/video/1'), VideoPlatform.douyin);
      expect(detectPlatform('https://music.douyin.com/x'), VideoPlatform.qsmusic);
      expect(detectPlatform('b23.tv/x'), VideoPlatform.bilibili);
      expect(detectPlatform('https://v.kuaishou.com/x'), VideoPlatform.kuaishou);
      expect(detectPlatform('https://weibo.com/tv/show/1:2'), VideoPlatform.weibo);
      expect(detectPlatform('http://xhslink.com/x'), VideoPlatform.xhs);
      expect(detectPlatform('https://h5.pipigx.com/x'), VideoPlatform.pipigx);
      expect(detectPlatform('https://h5.pipix.com/item/1'), VideoPlatform.ppxia);
      expect(detectPlatform('https://youtube.com/watch?v=1'), VideoPlatform.unknown);
    });

    test('文件名清理', () {
      expect(sanitizeFilename('a/b  c:#d'), 'a b c d');
      expect(sanitizeFilename(''), 'video');
      expect(sanitizeFilename('///', defaultName: '图集作品'), '图集作品');
    });

    test('safeGet 支持列表下标', () {
      final data = {
        'a': [
          {'b': 1},
          {'b': 2},
        ],
      };
      expect(safeGet(data, 'a.1.b'), 2);
      expect(safeGet(data, 'a.5.b'), isNull);
      expect(safeGet(data, 'a.x'), isNull);
    });

    test('图集图片：每张只取第一个链接，转义还原', () {
      final images = [
        {
          'url_list': [r'https://p1.img/a.webp', 'https://p2.img/a.webp'],
        },
        {
          'urlList': ['https:\\/\\/p1.img\\/b.jpg'],
        },
      ];
      expect(extractPrimaryImageUrls(images), ['https://p1.img/a.webp', 'https://p1.img/b.jpg']);
      expect(extractImageUrls(images), hasLength(3));
    });

    test('抖音作品 ID', () {
      expect(extractDouyinId('https://www.douyin.com/video/7312345678901234567'), '7312345678901234567');
      expect(extractDouyinId('https://www.iesdouyin.com/share/note/123'), '123');
      expect(extractDouyinId('https://v.douyin.com/abc/'), isNull);
    });
  });
}
