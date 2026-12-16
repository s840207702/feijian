import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_online/feijian_online.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// 本地服务器：请求路径的第一段是原始域名，例如 `/api.bilibili.com/x/web-interface/view`。
class FakeWeb {
  late HttpServer server;
  final handlers = <String, Future<void> Function(HttpRequest req, String hostPath)>{};
  final requests = <String>[];

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final hostPath = req.uri.path.substring(1); // api.bilibili.com/x/...
      requests.add('${req.method} $hostPath');
      final key = handlers.keys
          .where((k) => hostPath.startsWith(k))
          .fold<String?>(null, (best, k) => best == null || k.length > best.length ? k : best);
      if (key == null) {
        req.response.statusCode = 404;
      } else {
        await handlers[key]!(req, hostPath);
      }
      await req.response.close();
    });
  }

  String local(String hostPath) => 'http://127.0.0.1:${server.port}/$hostPath';

  HttpFetcher fetcher() => HttpFetcher(
    restore: (uri) {
      if (uri.host != '127.0.0.1') return uri;
      final segments = uri.pathSegments;
      return Uri(
        scheme: 'https',
        host: segments.first,
        path: '/${segments.skip(1).join('/')}',
        query: uri.hasQuery ? uri.query : null,
      );
    },
    rewrite: (uri) => uri.host == '127.0.0.1'
        ? uri
        : Uri(
            scheme: 'http',
            host: '127.0.0.1',
            port: server.port,
            path: '/${uri.host}${uri.path}',
            query: uri.hasQuery ? uri.query : null,
          ),
  );

  void json(String hostPath, Object body) => handlers[hostPath] = (req, _) async {
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(body));
  };

  void redirect(String hostPath, String toHostPath) => handlers[hostPath] = (req, _) async {
    req.response
      ..statusCode = 302
      ..headers.set('Location', local(toHostPath));
  };

  void html(String hostPath, String body) => handlers[hostPath] = (req, _) async {
    req.response.headers.contentType = ContentType.html;
    req.response.write(body);
  };

  void bytes(String hostPath, List<int> data, String contentType) => handlers[hostPath] = (req, _) async {
    req.response.headers.set('Content-Type', contentType);
    req.response.add(data);
  };
}

void main() {
  late FakeWeb web;
  late Directory tmp;

  setUp(() async {
    web = FakeWeb();
    await web.start();
    tmp = await Directory.systemTemp.createTemp('feijian_online_test');
  });

  tearDown(() async {
    await web.server.close(force: true);
    await tmp.delete(recursive: true);
  });

  group('分享链接解析', () {
    test('抖音视频：短链跳转 → ROUTER_DATA → 去水印直链', () async {
      web.redirect('v.douyin.com/abc', 'www.iesdouyin.com/share/video/7312345678901234567/');
      final data = {
        'loaderData': {
          'video_(id)/page': {
            'videoInfoRes': {
              'item_list': [
                {
                  'desc': '非哥的作品',
                  'video': {
                    'play_addr': {
                      'url_list': ['https://aweme.snssdk.com/aweme/v1/playwm/?video_id=v1'],
                    },
                  },
                },
              ],
            },
          },
        },
      };
      web.html('www.iesdouyin.com/share/video/', '<script>window._ROUTER_DATA = ${jsonEncode(data)};</script>');
      final r = await resolveVideoSource('https://v.douyin.com/abc', web.fetcher());
      expect(r.platform, VideoPlatform.douyin);
      expect(r.mediaUrl, 'https://aweme.snssdk.com/aweme/v1/play/?video_id=v1');
      expect(r.title, '非哥的作品');
      expect(r.referer, 'https://www.douyin.com/');
      expect(r.isAlbum, isFalse);
    });

    test('抖音：第一次只给访客标记，带着它再要一次才有作品信息', () async {
      final data = {
        'loaderData': {
          'video_(id)/page': {
            'videoInfoRes': {
              'item_list': [
                {
                  'desc': '第二次才给',
                  'video': {
                    'play_addr': {
                      'url_list': ['https://aweme.snssdk.com/aweme/v1/playwm/?video_id=v2'],
                    },
                  },
                },
              ],
            },
          },
        },
      };
      final seen = <String?>[];
      web.handlers['www.iesdouyin.com/share/video/'] = (req, _) async {
        final cookie = req.headers.value('cookie');
        seen.add(cookie);
        req.response.headers.contentType = ContentType.html;
        if (cookie == null) {
          req.response.cookies.add(Cookie('ttwid', 'abc123'));
          req.response.write('<script>window._ROUTER_DATA = {"loaderData":{"video_(id)/page":{}}}</script>');
        } else {
          req.response.write('<script>window._ROUTER_DATA = ${jsonEncode(data)}</script>');
        }
      };
      final r = await resolveVideoSource('https://www.douyin.com/video/7312345678901234567', web.fetcher());
      expect(seen, [null, 'ttwid=abc123']);
      expect(r.mediaUrl, 'https://aweme.snssdk.com/aweme/v1/play/?video_id=v2');
      expect(r.title, '第二次才给');
    });

    test('抖音：分享页没发访客标记，就向专门的接口领一个', () async {
      final data = {
        'loaderData': {
          'video_(id)/page': {
            'videoInfoRes': {
              'item_list': [
                {
                  'desc': '领了标记才给',
                  'video': {
                    'play_addr': {
                      'url_list': ['https://aweme.snssdk.com/aweme/v1/playwm/?video_id=v3'],
                    },
                  },
                },
              ],
            },
          },
        },
      };
      web.handlers['ttwid.bytedance.com/ttwid/union/register/'] = (req, _) async {
        req.response.cookies.add(Cookie('ttwid', 'fromapi'));
        req.response.write('{"status_code":0}');
      };
      web.handlers['www.iesdouyin.com/share/video/'] = (req, _) async {
        req.response.headers.contentType = ContentType.html;
        req.response.write(
          req.headers.value('cookie') == 'ttwid=fromapi'
              ? '<script>window._ROUTER_DATA = ${jsonEncode(data)}</script>'
              : '<script>window._ROUTER_DATA = {"loaderData":{"video_(id)/page":{}}}</script>',
        );
      };
      final r = await resolveVideoSource('https://www.douyin.com/video/7312345678901234567', web.fetcher());
      expect(r.title, '领了标记才给');
      expect(r.mediaUrl, 'https://aweme.snssdk.com/aweme/v1/play/?video_id=v3');
    });

    test('抖音标题：去掉话题，最多 40 个字', () {
      const desc =
          '普通人用AI做App怎么收全球的钱？一张国内卡全搞定 普通人用 AI 做了 App，上架之后怎么把全球用户的钱收进国内银行卡，还能把苹果 30% 抽成降到 15%？ # AI开发 # 独立开发 #AppStore';
      final t = douyinTitle(desc)!;
      expect(t.runes.length, lessThanOrEqualTo(40));
      expect(t, startsWith('普通人用AI做App怎么收全球的钱？一张国内卡全搞定'));
      expect(douyinTitle('短标题 #话题 # 另一个'), '短标题');
      expect(douyinTitle('#只有话题'), '#只有话题');
      expect(douyinTitle(''), isNull);
    });

    test('抖音要人机验证：认出来，下载时直接说清楚，不再去试', () async {
      web.html('www.iesdouyin.com/share/video/', '<html><title>验证码中间页</title></html>');
      const url = 'https://www.douyin.com/video/7312345678901234567';
      final r = await resolveVideoSource(url, web.fetcher());
      expect(r.parserSource, douyinCaptchaSource);
      final before = web.requests.length;
      final d = await SmartVideoDownloader(fetcher: web.fetcher()).download(url, tmp.path);
      expect(d.ok, isFalse);
      expect(d.error, contains('人机验证'));
      expect(d.error, isNot(contains('http')));
      expect(web.requests.length - before, lessThanOrEqualTo(2), reason: '只看一眼分享页，不反复请求');
    });

    test('抖音：标记也领不到时不报错，交给 yt-dlp', () async {
      web.html('www.iesdouyin.com/share/video/', '<script>window._ROUTER_DATA = {"loaderData":{}}</script>');
      final r = await resolveVideoSource('https://www.douyin.com/video/7312345678901234567', web.fetcher());
      expect(r.mediaUrl, isNull);
    });

    test('抖音图集', () async {
      final data = {
        'loaderData': {
          'video_(id)/page': {
            'videoInfoRes': {
              'item_list': [
                {
                  'desc': '图文',
                  'aweme_type': 2,
                  'images': [
                    {
                      'url_list': ['https://p1/a.webp', 'https://p2/a.webp'],
                    },
                    {
                      'url_list': ['https://p1/b.webp'],
                    },
                  ],
                },
              ],
            },
          },
        },
      };
      web.html('www.iesdouyin.com/share/video/', '<script>window._ROUTER_DATA = ${jsonEncode(data)}</script>');
      final r = await resolveVideoSource('https://www.douyin.com/note/7312345678901234567', web.fetcher());
      expect(r.isAlbum, isTrue);
      expect(r.images, ['https://p1/a.webp', 'https://p1/b.webp']);
    });

    test('B站：b23 短链 → view → playurl', () async {
      web.redirect('b23.tv/xyz', 'www.bilibili.com/video/BV1ab411c7de?p=1');
      web.json('api.bilibili.com/x/web-interface/view', {
        'code': 0,
        'data': {
          'title': '非哥教程',
          'pages': [
            {'cid': 555},
          ],
        },
      });
      web.handlers['api.bilibili.com/x/player/playurl'] = (req, _) async {
        expect(req.uri.queryParameters['cid'], '555');
        expect(req.uri.queryParameters['bvid'], 'BV1ab411c7de');
        req.response.write(
          jsonEncode({
            'data': {
              'durl': [
                {'url': 'https://upos/video.mp4'},
              ],
            },
          }),
        );
      };
      final r = await resolveVideoSource('https://b23.tv/xyz', web.fetcher());
      expect(r.platform, VideoPlatform.bilibili);
      expect(r.mediaUrl, 'https://upos/video.mp4');
      expect(r.title, '非哥教程');
      expect(r.parserSource, 'bilibili_api');
    });

    test('快手：页面正则取播放地址', () async {
      web.html('v.kuaishou.com/k1', r'{"caption":"快手标题","photoUrl":"https://k.cdn/v.mp4"}');
      final r = await resolveVideoSource('https://v.kuaishou.com/k1', web.fetcher());
      expect(r.mediaUrl, 'https://k.cdn/v.mp4');
      expect(r.title, '快手标题');
    });

    test('小红书视频优先 h265，图文作品按图集', () async {
      final video = {
        'note': {
          'data': {
            'title': '小红书视频',
            'video': {
              'media': {
                'stream': {
                  'h265': [
                    {'masterUrl': 'https://x/h265.mp4'},
                  ],
                  'h264': [
                    {'masterUrl': 'https://x/h264.mp4'},
                  ],
                },
              },
            },
          },
        },
      };
      web.html(
        'xhslink.com/v',
        '<script>window.__INITIAL_STATE__=${jsonEncode(video).replaceAll('null', 'undefined')}</script>',
      );
      final r = await resolveVideoSource('http://xhslink.com/v', web.fetcher());
      expect(r.mediaUrl, 'https://x/h265.mp4');

      final album = {
        'note': {
          'data': {
            'title': '图文笔记',
            'type': 'normal',
            'imageList': [
              {'urlDefault': 'https://x/1.jpg'},
              {'urlDefault': 'https://x/2.jpg'},
            ],
          },
        },
      };
      web.html('xhslink.com/a', '<script>window.__INITIAL_STATE__=${jsonEncode(album)}</script>');
      final a = await resolveVideoSource('http://xhslink.com/a', web.fetcher());
      expect(a.isAlbum, isTrue);
      expect(a.images, ['https://x/1.jpg', 'https://x/2.jpg']);
    });

    test('小红书一条链接只请求一次页面', () async {
      var hits = 0;
      web.redirect('xhslink.com/once', 'www.xiaohongshu.com/discovery/item/1');
      web.handlers['www.xiaohongshu.com/discovery/item/1'] = (req, _) async {
        hits++;
        req.response.headers.contentType = ContentType.html;
        req.response.write(
          '<script>window.__INITIAL_STATE__={"note":{"data":{"title":"一次","video":{"media":{"stream":'
          '{"h264":[{"masterUrl":"https://x/once.mp4"}]}}}}}}</script>',
        );
      };
      final r = await resolveVideoSource('http://xhslink.com/once', web.fetcher());
      expect(r.mediaUrl, 'https://x/once.mp4');
      expect(r.resolvedUrl, contains('www.xiaohongshu.com/discovery/item/1'));
      expect(hits, 1);
    });

    test('小红书被风控拦下：说清楚，不接着请求', () async {
      var hits = 0;
      web.redirect('www.xiaohongshu.com/discovery/item/2', 'www.xiaohongshu.com/404/sec_abc?source=xhs_sec_server');
      web.handlers['www.xiaohongshu.com/404/sec_abc'] = (req, _) async {
        hits++;
        req.response.headers.contentType = ContentType.html;
        req.response.write('<script>window.__INITIAL_STATE__={"global":{}}</script>');
      };
      final r = await SmartVideoDownloader(
        fetcher: web.fetcher(),
      ).download('https://www.xiaohongshu.com/discovery/item/2', Directory.systemTemp.createTempSync('xhs_').path);
      expect(r.ok, isFalse);
      expect(r.error, contains('小红书这次没给'));
      expect(hits, 1);
    });

    test('微博组件接口', () async {
      web.handlers['weibo.com/tv/api/component'] = (req, _) async {
        expect(await utf8.decodeStream(req), 'data={"Component_Play_Playinfo":{"oid":"1034:4900"}}');
        req.response.write(
          jsonEncode({
            'data': {
              'Component_Play_Playinfo': {
                'title': '微博视频',
                'urls': {'高清 720P': 'https://wb/v.mp4'},
              },
            },
          }),
        );
      };
      web.html('weibo.com/tv/show/1034:4900', 'ok');
      final r = await resolveVideoSource('https://weibo.com/tv/show/1034:4900', web.fetcher());
      expect(r.mediaUrl, 'https://wb/v.mp4');
      expect(r.title, '微博视频');
    });

    test('解析出错时只返回原链接，不抛异常', () async {
      web.html('v.douyin.com/bad', 'not a page');
      final r = await resolveVideoSource('https://v.douyin.com/bad', web.fetcher());
      expect(r.mediaUrl, isNull);
      expect(r.isAlbum, isFalse);
    });
  });

  group('yt-dlp 进度', () {
    test('认出进度行，视频、声音先后两个文件时不往回跳', () {
      final seen = <(double?, int?)>[];
      final p = YtDlpProgress((f, b) => seen.add((f, b)));
      expect(p.take('普通的标题'), isFalse);
      expect(p.take('[fj-progress]500/1000/NA'), isTrue);
      expect(seen.last, (0.45, 500));
      expect(p.take('[fj-progress]1000/1000/NA'), isTrue);
      expect(seen.last.$1, closeTo(0.9, 1e-9));
      // 第二个文件（声音）从头开始：算最后一成。
      p.take('[fj-progress]100/200/NA');
      expect(seen.last.$1, closeTo(0.95, 1e-9));
      expect(seen.last.$2, 1100);
      // 不知道总大小：只报字节；估计值也认。
      p.take('[fj-progress]300/NA/NA');
      expect(seen.last.$1, isNull);
      p.take('[fj-progress]300/NA/600.0');
      expect(seen.last.$1, closeTo(0.95, 1e-9));
      expect(p.take('[fj-progress]NA/NA/NA'), isTrue, reason: '读不出数的进度行也不当成输出');
    });
  });

  group('下载', () {
    void bilibili(String mediaHostPath) {
      web.redirect('b23.tv/v', 'www.bilibili.com/video/BV1x');
      web.json('api.bilibili.com/x/web-interface/view', {
        'code': 0,
        'data': {
          'title': '非哥/教程:1',
          'pages': [
            {'cid': 1},
          ],
        },
      });
      web.json('api.bilibili.com/x/player/playurl', {
        'data': {
          'durl': [
            {'url': 'https://$mediaHostPath'},
          ],
        },
      });
    }

    test('没有 yt-dlp 时按直链下载，文件名用标题', () async {
      bilibili('upos.cdn/v.mp4');
      web.bytes('upos.cdn/v.mp4', [1, 2, 3], 'video/mp4');
      final r = await SmartVideoDownloader(fetcher: web.fetcher()).download('看这个 https://b23.tv/v 。', tmp.path);
      expect(r.ok, isTrue, reason: r.error);
      expect(r.source, 'direct-http');
      expect(p.basename(r.filePath!), '非哥 教程 1.mp4');
      expect(File(r.filePath!).readAsBytesSync(), [1, 2, 3]);
    });

    test('直链下载报进度：字节数涨到底', () async {
      bilibili('upos.cdn/v.mp4');
      web.bytes('upos.cdn/v.mp4', List.filled(5000, 7), 'video/mp4');
      final seen = <(double?, int?)>[];
      final r = await SmartVideoDownloader(
        fetcher: web.fetcher(),
      ).download('https://b23.tv/v', tmp.path, onProgress: (f, b) => seen.add((f, b)));
      expect(r.ok, isTrue, reason: r.error);
      expect(seen, isNotEmpty);
      expect(seen.last.$2, 5000);
      expect(seen.last.$1 == null || seen.last.$1 == 1.0, isTrue);
    });

    test('yt-dlp 成功时直接用它的结果', () async {
      bilibili('upos.cdn/v.mp4');
      final yt = _FakeYtDlp(succeed: true, dir: tmp.path);
      final r = await SmartVideoDownloader(fetcher: web.fetcher(), ytDlp: yt).download('https://b23.tv/v', tmp.path);
      expect(r.source, 'yt-dlp');
      expect(yt.urls.first, contains('/www.bilibili.com/video/BV1x'), reason: '先试解析后的地址');
    });

    test('yt-dlp 失败时退回直链；同名文件追加 _1', () async {
      bilibili('upos.cdn/v.mp4');
      web.bytes('upos.cdn/v.mp4', [9], 'video/mp4');
      File(p.join(tmp.path, '非哥 教程 1.mp4')).writeAsBytesSync([0]);
      final yt = _FakeYtDlp(succeed: false, dir: tmp.path);
      final r = await SmartVideoDownloader(fetcher: web.fetcher(), ytDlp: yt).download('https://b23.tv/v', tmp.path);
      expect(r.ok, isTrue, reason: r.error);
      expect(p.basename(r.filePath!), '非哥 教程 1_1.mp4');
      expect(yt.urls, hasLength(2), reason: '解析地址和原地址各试一次');
    });

    test('都失败时汇总前 3 条错误', () async {
      bilibili('upos.cdn/missing.mp4');
      final yt = _FakeYtDlp(succeed: false, dir: tmp.path);
      final r = await SmartVideoDownloader(fetcher: web.fetcher(), ytDlp: yt).download('https://b23.tv/v', tmp.path);
      expect(r.ok, isFalse);
      expect(r.error!.split('; '), hasLength(3));
      expect(r.error, contains('直链下载失败'));
    });

    test('图集保存成文件夹，图片按 001、002 编号', () async {
      web.redirect('xhslink.com/a', 'www.xiaohongshu.com/explore/1');
      final album = {
        'note': {
          'data': {
            'title': '图文笔记',
            'type': 'normal',
            'imageList': [
              {'urlDefault': 'https://img.cdn/1.webp'},
              {'urlDefault': 'https://img.cdn/2'},
            ],
          },
        },
      };
      web.html('www.xiaohongshu.com/explore/1', '<script>window.__INITIAL_STATE__=${jsonEncode(album)}</script>');
      web.bytes('img.cdn/', [7, 7], 'image/webp');
      final r = await SmartVideoDownloader(fetcher: web.fetcher()).download('http://xhslink.com/a', tmp.path);
      expect(r.ok, isTrue, reason: r.error);
      expect(r.isAlbum, isTrue);
      expect(r.imageCount, 2);
      expect(Directory(r.filePath!).listSync().map((f) => p.basename(f.path)).toList()..sort(), [
        '001.webp',
        '002.jpg',
      ]);
    });

    test('文案里没有链接', () async {
      final r = await SmartVideoDownloader(fetcher: web.fetcher()).download('   ', tmp.path);
      expect(r.error, '未找到有效的视频链接');
    });
  });
}

class _FakeYtDlp implements YtDlp {
  _FakeYtDlp({required this.succeed, required this.dir});

  final bool succeed;
  final String dir;
  final urls = <String>[];

  @override
  Future<YtDlpResult> download(
    String url,
    String outputDir, {
    void Function(double? fraction, int? bytes)? onProgress,
  }) async {
    urls.add(url);
    if (!succeed) return const YtDlpResult(ok: false, error: 'yt-dlp失败: Unsupported URL');
    final f = File(p.join(dir, 'yt.mp4'))..writeAsBytesSync([5]);
    return YtDlpResult(ok: true, filePath: f.path, title: 'yt标题');
  }
}
