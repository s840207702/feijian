import 'dart:convert';

import 'package:feijian_core/feijian_core.dart';

import 'http_fetcher.dart';

/// 分享链接解析结果（4.0 `resolve_video_source` 返回的字典）。
class ResolvedSource {
  const ResolvedSource({
    required this.platform,
    required this.resolvedUrl,
    this.mediaUrl,
    this.title,
    this.referer,
    this.userAgent,
    this.parserSource = 'none',
    this.isAlbum = false,
    this.images = const [],
  });

  final VideoPlatform platform;

  /// 跟随短链跳转后的页面地址。
  final String resolvedUrl;

  /// 解析出的视频直链；没解析出时为 null，下载时只能靠 yt-dlp。
  final String? mediaUrl;
  final String? title;
  final String? referer;
  final String? userAgent;
  final String parserSource;

  /// 图集/图文作品。
  final bool isAlbum;
  final List<String> images;

  ResolvedSource withPlatform(VideoPlatform p) => ResolvedSource(
    platform: p,
    resolvedUrl: resolvedUrl,
    mediaUrl: mediaUrl,
    title: title,
    referer: referer,
    userAgent: userAgent,
    parserSource: parserSource,
    isAlbum: isAlbum,
    images: images,
  );
}

/// 识别平台并解析；解析出错时只返回原链接（与 4.0 一样吞掉异常，交给 yt-dlp）。
Future<ResolvedSource> resolveVideoSource(String url, HttpFetcher http) async {
  final normalized = ensureScheme(url.trim());
  final platform = detectPlatform(normalized);
  final parser = switch (platform) {
    VideoPlatform.douyin => parseDouyin,
    VideoPlatform.bilibili => parseBilibili,
    VideoPlatform.kuaishou => parseKuaishou,
    VideoPlatform.weibo => parseWeibo,
    VideoPlatform.xhs => parseXhs,
    VideoPlatform.pipigx => parsePipigx,
    VideoPlatform.ppxia => parsePpxia,
    _ => null,
  };
  if (parser == null) return ResolvedSource(platform: platform, resolvedUrl: normalized);
  try {
    return (await parser(normalized, http)).withPlatform(platform);
  } catch (_) {
    return ResolvedSource(platform: platform, resolvedUrl: normalized, parserSource: '${platform.name}_parser');
  }
}

ResolvedSource _only(String resolved) => ResolvedSource(platform: VideoPlatform.unknown, resolvedUrl: resolved);

/// [ResolvedSource.parserSource] 的一个取值：抖音要求做人机验证，拿不到作品信息。
const douyinCaptchaSource = 'douyin_captcha';

/// [ResolvedSource.parserSource] 的一个取值：小红书的风控拦下了这次请求（随机的，隔一会儿再来多半就给）。
const xhsBlockedSource = 'xhs_blocked';

/// 抖音：从分享页的 `window._ROUTER_DATA` 里取视频直链（去水印）或图集。
Future<ResolvedSource> parseDouyin(String url, HttpFetcher http) async {
  const headers = {
    'User-Agent': mobileUserAgent,
    'Referer': 'https://www.douyin.com/',
    'Origin': 'https://www.douyin.com',
  };
  final resolved = await http.finalUrl(url, headers: headers);
  var videoId = extractDouyinId(resolved);
  if (videoId == null) {
    try {
      final html = (await http.get(resolved, headers: headers)).text;
      videoId = RegExp(r'https://www\.iesdouyin\.com/share/video/(\d+)').firstMatch(html)?.group(1);
    } catch (_) {}
  }
  if (videoId == null) return _only(resolved);

  final page = 'https://www.iesdouyin.com/share/video/$videoId';
  Object? itemsIn(String html) {
    if (html.contains('tiktok.com') || html.contains('访问受限')) return null;
    final m = RegExp(r'window\._ROUTER_DATA\s*=\s*(.*?)</script>', dotAll: true).firstMatch(html);
    if (m == null) return null;
    var jsonStr = m.group(1)!.trim();
    if (jsonStr.endsWith(';')) jsonStr = jsonStr.substring(0, jsonStr.length - 1);
    return safeGet(jsonDecode(jsonStr), 'loaderData.video_(id)/page.videoInfoRes.item_list');
  }

  // 抖音要求先做人机验证（同一个网络短时间里取了太多次）：不绕过，标出来让下载那边说清楚。
  ResolvedSource? captcha(String html) => html.contains('验证码中间页')
      ? ResolvedSource(platform: VideoPlatform.douyin, resolvedUrl: resolved, parserSource: douyinCaptchaSource)
      : null;

  final first = await http.get(page, headers: headers);
  if (captcha(first.text) case final blocked?) return blocked;
  var itemList = itemsIn(first.text);
  // 抖音现在第一次只发一个访客标记（cookie），不给作品信息；带着它再要一次才给。
  // 分享页自己发不发这个标记时有时无，没发就向专门发标记的接口领一个。
  if (itemList is! List || itemList.isEmpty) {
    final ttwid = first.cookies['ttwid'] ?? await _douyinVisitorId(http);
    if (ttwid != null) {
      final second = (await http.get(page, headers: {...headers, 'Cookie': 'ttwid=$ttwid'})).text;
      if (captcha(second) case final blocked?) return blocked;
      itemList = itemsIn(second);
    }
  }
  if (itemList is! List || itemList.isEmpty) return _only(resolved);
  final video = (itemList.first as Map?) ?? const {};
  final images = video['images'] ?? video['image_infos'] ?? video['image_post_info'];
  if (images != null || video['aweme_type'] == 2) {
    return ResolvedSource(
      platform: VideoPlatform.douyin,
      resolvedUrl: resolved,
      isAlbum: true,
      images: extractPrimaryImageUrls(images),
      title: douyinTitle(video['desc']) ?? 'douyin_album',
      referer: 'https://www.douyin.com/',
      userAgent: mobileUserAgent,
      parserSource: 'douyin_router_data',
    );
  }
  final playUrls = safeGet(video, 'video.play_addr.url_list');
  final media = playUrls is List && playUrls.isNotEmpty ? '${playUrls.first}'.replaceAll('playwm', 'play') : '';
  if (media.isEmpty) return _only(resolved);
  return ResolvedSource(
    platform: VideoPlatform.douyin,
    resolvedUrl: resolved,
    mediaUrl: media,
    title: douyinTitle(video['desc']) ?? 'douyin_video',
    referer: 'https://www.douyin.com/',
    userAgent: mobileUserAgent,
    parserSource: 'douyin_router_data',
  );
}

/// 抖音的“标题”其实是整段文案加话题，拿来当文件名太长：去掉话题，最多留 40 个字。
String? douyinTitle(Object? desc) {
  var t = '${desc ?? ''}'.replaceAll(RegExp(r'#\s*\S+'), ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
  if (t.isEmpty) t = '${desc ?? ''}'.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (t.isEmpty) return null;
  final chars = t.runes.toList();
  return chars.length > 40 ? String.fromCharCodes(chars.take(40)).trim() : t;
}

/// 领一个抖音的访客标记（ttwid，不用登录）；领不到返回 null。
Future<String?> _douyinVisitorId(HttpFetcher http) async {
  try {
    final r = await http.postJson(
      'https://ttwid.bytedance.com/ttwid/union/register/',
      const {
        'region': 'cn',
        'aid': 1768,
        'needFid': false,
        'service': 'www.ixigua.com',
        'migrate_info': {'ticket': '', 'source': 'node'},
        'cbUrlProtocol': 'https',
        'union': true,
      },
      headers: const {'User-Agent': mobileUserAgent},
    );
    return _nonEmpty(r.cookies['ttwid']);
  } catch (_) {
    return null;
  }
}

/// B 站：用公开 view / playurl 接口取 mp4 直链。链接带 `?p=2` 时取对应的分 P（4.0 一律取第一个）；
/// 直链分成好几段时不用直链（只会下到第一段），交给 yt-dlp。
Future<ResolvedSource> parseBilibili(String url, HttpFetcher http) async {
  final resolved = await http.finalUrl(url, headers: const {'User-Agent': desktopUserAgent});
  final bvid = RegExp(r'/video/([^/?]+)').firstMatch(Uri.parse(resolved).path)?.group(1);
  if (bvid == null) return _only(resolved);
  const headers = {'User-Agent': desktopUserAgent, 'Referer': 'https://www.bilibili.com/'};
  final info = (await http.get(
    'https://api.bilibili.com/x/web-interface/view',
    query: {'bvid': bvid},
    headers: headers,
  )).json;
  if (info is! Map || info['code'] != 0) return _only(resolved);
  final data = (info['data'] as Map?) ?? const {};
  final pages = data['pages'];
  if (pages is! List || pages.isEmpty) return _only(resolved);
  final part = int.tryParse(Uri.parse(resolved).queryParameters['p'] ?? Uri.parse(url).queryParameters['p'] ?? '') ?? 1;
  final page = part >= 1 && part <= pages.length ? pages[part - 1] : pages.first;
  final cid = (page as Map?)?['cid'];
  if (cid == null) return _only(resolved);
  final play = (await http.get(
    'https://api.bilibili.com/x/player/playurl',
    query: {
      'otype': 'json',
      'fnver': 0,
      'fnval': 3,
      'player': 3,
      'qn': 112,
      'bvid': bvid,
      'cid': cid,
      'platform': 'html5',
      'high_quality': 1,
    },
    headers: headers,
  )).json;
  final durl = safeGet(play, 'data.durl');
  final media = durl is List && durl.length == 1 ? '${(durl.first as Map?)?['url'] ?? ''}' : '';
  return ResolvedSource(
    platform: VideoPlatform.bilibili,
    resolvedUrl: resolved,
    mediaUrl: media.isEmpty ? null : media,
    title: _nonEmpty(data['title']) ?? 'bilibili_video',
    referer: 'https://www.bilibili.com/',
    userAgent: desktopUserAgent,
    parserSource: 'bilibili_api',
  );
}

/// 快手：在页面里正则找播放地址。
Future<ResolvedSource> parseKuaishou(String url, HttpFetcher http) async {
  const headers = {'User-Agent': mobileUserAgent, 'Referer': 'https://www.kuaishou.com/'};
  final resolved = await http.finalUrl(url, headers: headers);
  final html = (await http.get(resolved, headers: headers)).text;
  String media = '';
  for (final pattern in [
    r'"photoUrl":\s*"([^"]+)"',
    r'"playUrl":\s*"([^"]+)"',
    r'"videoUrl":\s*"([^"]+)"',
    r'"mp4Url":\s*"([^"]+)"',
    r'''photoUrl["']\s*:\s*["']([^"']+)["']''',
    r'''playUrl["']\s*:\s*["']([^"']+)["']''',
  ]) {
    final m = RegExp(pattern).firstMatch(html);
    if (m == null) continue;
    final candidate = cleanEscapedUrl(m.group(1));
    if (candidate.startsWith('http')) {
      media = candidate;
      break;
    }
  }
  final title = RegExp(r'"caption":\s*"([^"]+)"').firstMatch(html)?.group(1);
  return ResolvedSource(
    platform: VideoPlatform.kuaishou,
    resolvedUrl: resolved,
    mediaUrl: media.isEmpty ? null : media,
    title: title ?? 'kuaishou_video',
    referer: 'https://www.kuaishou.com/',
    userAgent: mobileUserAgent,
    parserSource: 'kuaishou_regex',
  );
}

/// 微博视频：组件接口。
Future<ResolvedSource> parseWeibo(String url, HttpFetcher http) async {
  final resolved = await http.finalUrl(url, headers: const {'User-Agent': desktopUserAgent});
  String? videoId;
  if (resolved.contains('show?fid=')) videoId = Uri.parse(resolved).queryParameters['fid'];
  videoId ??= RegExp(r'\d+:\d+').firstMatch(resolved)?.group(0);
  if (videoId == null) return _only(resolved);
  final response = (await http.postRaw(
    'https://weibo.com/tv/api/component?page=/tv/show/$videoId',
    'data={"Component_Play_Playinfo":{"oid":"$videoId"}}',
    headers: {
      'Content-Type': 'application/x-www-form-urlencoded',
      'Referer': 'https://weibo.com/tv/show/$videoId',
      'User-Agent': desktopUserAgent,
    },
  )).json;
  final playinfo = (safeGet(response, 'data.Component_Play_Playinfo') as Map?) ?? const {};
  final urls = playinfo['urls'];
  String media = '';
  if (urls is Map) {
    for (final v in urls.values) {
      if (v is String && v.startsWith('http')) {
        media = v;
        break;
      }
    }
  }
  return ResolvedSource(
    platform: VideoPlatform.weibo,
    resolvedUrl: resolved,
    mediaUrl: media.isEmpty ? null : media,
    title: _nonEmpty(playinfo['title']) ?? 'weibo_video',
    referer: 'https://weibo.com/',
    userAgent: desktopUserAgent,
    parserSource: 'weibo_component_api',
  );
}

/// 小红书：页面里的 `window.__INITIAL_STATE__`，视频优先 h265，其次 h264；没有视频时按图集处理。
Future<ResolvedSource> parseXhs(String url, HttpFetcher http) async {
  const headers = {'User-Agent': mobileUserAgent, 'Referer': 'https://www.xiaohongshu.com/'};
  // 只请求一次：小红书的风控对每次请求随机拦，先取最终地址、再取页面要连过两次，成功率会低一大截。
  final page = await http.get(url, headers: headers);
  final resolved = page.finalUrl;
  // 被风控拦下时转到 /404/sec_…：不绕过、不接着撞，标出来让下载那边说清楚。
  if ((Uri.tryParse(resolved)?.path ?? '').startsWith('/404') && resolved.contains('sec_')) {
    return ResolvedSource(platform: VideoPlatform.xhs, resolvedUrl: url, parserSource: xhsBlockedSource);
  }
  final html = page.text;
  final m = RegExp(
    r'<script>\s*window\.__INITIAL_STATE__\s*=\s*({[\s\S]*?})<\/script>',
    caseSensitive: false,
  ).firstMatch(html);
  if (m == null) return _only(resolved);
  final Object? decoded;
  try {
    decoded = jsonDecode(m.group(1)!.replaceAll('undefined', 'null'));
  } catch (_) {
    return _only(resolved);
  }
  final note =
      safeGet(decoded, 'noteData.data.noteData') ??
      safeGet(decoded, 'note.data') ??
      safeGet(decoded, 'noteDetail.data') ??
      safeGet(decoded, 'data.noteData');
  if (note is! Map) return _only(resolved);
  final stream = safeGet(note, 'video.media.stream');
  var media = '';
  if (stream is Map) {
    for (final codec in ['h265', 'h264']) {
      final options = stream[codec];
      if (options is List && options.isNotEmpty && options.first is Map) {
        media = '${(options.first as Map)['masterUrl'] ?? ''}';
        if (media.isNotEmpty) break;
      }
    }
  }
  final title = _nonEmpty(note['title']) ?? _nonEmpty(note['desc']) ?? 'xhs_video';
  if (media.isEmpty) {
    final images = note['imageList'] ?? note['images'] ?? note['image_list'];
    final type = note['type'] ?? note['noteType'];
    if (images != null || const ['normal', 'image', 'images'].contains(type)) {
      return ResolvedSource(
        platform: VideoPlatform.xhs,
        resolvedUrl: resolved,
        isAlbum: true,
        images: extractPrimaryImageUrls(images),
        title: title,
        referer: 'https://www.xiaohongshu.com/',
        userAgent: mobileUserAgent,
        parserSource: 'xhs_initial_state',
      );
    }
  }
  return ResolvedSource(
    platform: VideoPlatform.xhs,
    resolvedUrl: resolved,
    mediaUrl: media.isEmpty ? null : media,
    title: title,
    referer: 'https://www.xiaohongshu.com/',
    userAgent: mobileUserAgent,
    parserSource: 'xhs_initial_state',
  );
}

/// 皮皮搞笑。
Future<ResolvedSource> parsePipigx(String url, HttpFetcher http) async {
  final resolved = await http.finalUrl(url, headers: const {'User-Agent': desktopUserAgent});
  final q = Uri.parse(resolved).queryParameters;
  final pid = int.tryParse(q['pid'] ?? ''), mid = int.tryParse(q['mid'] ?? '');
  if (pid == null || mid == null) return _only(resolved);
  final response = (await http.postJson('https://h5.pipigx.com/ppapi/share/fetch_content', {
    'pid': pid,
    'mid': mid,
    'type': 'post',
  })).json;
  final post = (safeGet(response, 'data.post') as Map?) ?? const {};
  final media = _findUrl(post['videos']);
  return ResolvedSource(
    platform: VideoPlatform.pipigx,
    resolvedUrl: resolved,
    mediaUrl: media.isEmpty ? null : media,
    title: _nonEmpty(post['content']) ?? 'pipigx_video',
    referer: 'https://h5.pipix.com/',
    userAgent: mobileUserAgent,
    parserSource: 'pipigx_api',
  );
}

String _findUrl(Object? videos) {
  if (videos is Map) {
    if (videos['url'] is String) return videos['url'] as String;
    for (final v in videos.values) {
      final found = _findUrl(v);
      if (found.isNotEmpty) return found;
    }
  } else if (videos is List) {
    for (final v in videos) {
      final found = _findUrl(v);
      if (found.isNotEmpty) return found;
    }
  }
  return '';
}

/// 皮皮虾。
Future<ResolvedSource> parsePpxia(String url, HttpFetcher http) async {
  final resolved = await http.finalUrl(url, headers: const {'User-Agent': desktopUserAgent});
  final cellId = RegExp(r'item/([^?&]+)').firstMatch(resolved)?.group(1);
  if (cellId == null) return _only(resolved);
  final response = (await http.get(
    'https://h5.pipix.com/bds/cell/cell_h5_comment/',
    query: {'count': 5, 'aid': 1319, 'app_name': 'super', 'cell_id': cellId},
  )).json;
  final item =
      (safeGet(response, 'data.cell_comments.1.comment_info.item') ??
              safeGet(response, 'data.cell_comments.0.comment_info.item') ??
              const {})
          as Map;
  final media = '${safeGet(item, 'video.video_high.url_list.0.url') ?? ''}';
  return ResolvedSource(
    platform: VideoPlatform.ppxia,
    resolvedUrl: resolved,
    mediaUrl: media.isEmpty ? null : media,
    title: _nonEmpty(item['content']) ?? 'ppxia_video',
    referer: 'https://h5.pipix.com/',
    userAgent: mobileUserAgent,
    parserSource: 'ppxia_api',
  );
}

String? _nonEmpty(Object? v) => v == null || '$v'.isEmpty ? null : '$v';
