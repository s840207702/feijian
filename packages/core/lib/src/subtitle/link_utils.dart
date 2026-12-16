/// 分享链接处理：从文案里抠出链接、识别平台、清理文件名、在解析出的 JSON 里找图片。
/// 逐个移植 4.0 `multi_platform_downloader.py` 里不需要联网的部分。

const String desktopUserAgent =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36';
const String mobileUserAgent =
    'Mozilla/5.0 (iPhone; CPU iPhone OS 16_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) '
    'Version/16.6 Mobile/15E148 Safari/604.1';

const String _stop = r'\s　 ，。！？、；：【】（）《》“”‘’';
final RegExp _httpUrl = RegExp('(https?://[^$_stop]+)');
final RegExp _bareUrl = RegExp('(?:^|\\s)((?:[a-zA-Z0-9-]+\\.)+[a-zA-Z]{2,}/[^$_stop]+)');
const String _trailingPunct = '，。！？、；：.,!?;';

String _stripTrailingPunct(String url) {
  var end = url.length;
  while (end > 0 && _trailingPunct.contains(url[end - 1])) {
    end--;
  }
  return url.substring(0, end);
}

/// 补上 `https://`。
String ensureScheme(String url) =>
    url.isEmpty || RegExp(r'^https?://', caseSensitive: false).hasMatch(url) ? url : 'https://$url';

/// 从分享文案里取出第一个链接；没有 http 前缀的裸链接补上 https。
String? extractUrlFromText(String? text) {
  if (text == null || text.isEmpty) return null;
  final http = _httpUrl.firstMatch(text);
  if (http != null) return _stripTrailingPunct(http.group(1)!);
  final bare = _bareUrl.firstMatch(text);
  if (bare != null) return _stripTrailingPunct(ensureScheme(bare.group(1)!));
  final stripped = text.trim();
  if (stripped.startsWith('http://') || stripped.startsWith('https://')) return _stripTrailingPunct(stripped);
  return null;
}

/// 下载文件名：非法字符换空格、合并空白、最多 [maxLen] 字。
String sanitizeFilename(String? name, {String defaultName = 'video', int maxLen = 100}) {
  var base = (name ?? '').trim();
  if (base.isEmpty) base = defaultName;
  base = base.replaceAll(RegExp(r'[\\/:*?"<>|#]+'), ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
  if (base.isEmpty) base = defaultName;
  return base.length > maxLen ? base.substring(0, maxLen) : base;
}

enum VideoPlatform { douyin, bilibili, kuaishou, weibo, xhs, pipigx, ppxia, qsmusic, unknown }

/// 按域名识别平台（顺序与 4.0 相同）。
VideoPlatform detectPlatform(String url) {
  final String host;
  try {
    host = Uri.parse(ensureScheme(url)).host.toLowerCase();
  } catch (_) {
    return VideoPlatform.unknown;
  }
  if (host.contains('music.douyin.com') || host.contains('qishui.douyin.com')) return VideoPlatform.qsmusic;
  if (host.contains('b23.tv') || host.contains('bilibili.com')) return VideoPlatform.bilibili;
  if (host.contains('kuaishou.com') || host.contains('kwai')) return VideoPlatform.kuaishou;
  if (host.contains('weibo.com')) return VideoPlatform.weibo;
  if (host.contains('xhslink.com') || host.contains('xiaohongshu.com')) return VideoPlatform.xhs;
  if (host.contains('pipigx.com') || host.contains('ippzone.com')) return VideoPlatform.pipigx;
  if (host.contains('pipix.com')) return VideoPlatform.ppxia;
  if (host.contains('douyin.com') || host.contains('iesdouyin.com') || host.contains('snssdk.com')) {
    return VideoPlatform.douyin;
  }
  return VideoPlatform.unknown;
}

/// 按 `a.b.0.c` 路径取值，路径里的数字用于列表下标。
Object? safeGet(Object? obj, String path) {
  Object? current = obj;
  for (final key in path.split('.')) {
    if (current is List) {
      final index = int.tryParse(key);
      if (index == null || index < 0 || index >= current.length) return null;
      current = current[index];
    } else if (current is Map) {
      if (!current.containsKey(key)) return null;
      current = current[key];
    } else {
      return null;
    }
  }
  return current;
}

/// 把页面里转义过的链接还原：`/`、`\/`。
String cleanEscapedUrl(String? value) =>
    (value ?? '').replaceAll(r'/', '/').replaceAll(r'\/', '/').replaceAll(r'\', '');

/// 在任意嵌套的 JSON 里收集图片链接（4.0 的 `_extract_image_urls`）。
List<String> extractImageUrls(Object? value) {
  final urls = <String>[];
  void add(Object? candidate) {
    if (candidate is! String) return;
    final cleaned = cleanEscapedUrl(candidate);
    if (cleaned.startsWith('http') && !urls.contains(cleaned)) urls.add(cleaned);
  }

  void visit(Object? node) {
    if (node is String) return add(node);
    if (node is List) {
      for (final item in node) {
        visit(item);
      }
      return;
    }
    if (node is! Map) return;
    for (final key in ['url', 'uri', 'src', 'image_url', 'imageUrl', 'displayImage', 'urlDefault', 'traceId']) {
      add(node[key]);
    }
    for (final key in ['url_list', 'urlList', 'urls', 'images', 'imageList', 'image_list']) {
      visit(node[key]);
    }
    for (final nested in node.values) {
      if (nested is Map || nested is List) visit(nested);
    }
  }

  visit(value);
  return urls;
}

/// 图集里每张图只取第一个链接（4.0 的 `_extract_primary_image_urls`）。
List<String> extractPrimaryImageUrls(Object? value) {
  if (value is! List) return extractImageUrls(value);
  final urls = <String>[];
  for (final item in value) {
    final itemUrls = extractImageUrls(item);
    if (itemUrls.isNotEmpty && !urls.contains(itemUrls.first)) urls.add(itemUrls.first);
  }
  return urls;
}

/// 从抖音链接里取作品 ID。
String? extractDouyinId(String url) {
  for (final pattern in [r'/video/(\d+)', r'/note/(\d+)', r'/share/note/(\d+)', r'/share/video/(\d+)', r'(\d{10,})']) {
    final m = RegExp(pattern).firstMatch(url);
    if (m != null) return m.group(1);
  }
  return null;
}

/// 下载时按 Content-Type 定扩展名。
const Map<String, String> contentTypeExtensions = {
  'video/mp4': '.mp4',
  'video/webm': '.webm',
  'video/quicktime': '.mov',
  'video/x-flv': '.flv',
  'audio/mpeg': '.mp3',
  'audio/mp3': '.mp3',
  'audio/aac': '.aac',
  'audio/x-m4a': '.m4a',
  'audio/mp4': '.m4a',
  'audio/ogg': '.ogg',
  'audio/wav': '.wav',
  'audio/x-wav': '.wav',
  'image/jpeg': '.jpg',
  'image/jpg': '.jpg',
  'image/png': '.png',
  'image/webp': '.webp',
  'image/gif': '.gif',
};

const Set<String> downloadMediaExtensions = {
  '.mp4', '.flv', '.webm', '.mkv', '.avi', '.mov', '.m4v', '.3gp', //
  '.mp3', '.m4a', '.aac', '.wav', '.ogg',
};

const Set<String> downloadImageExtensions = {'.jpg', '.jpeg', '.png', '.webp', '.gif', '.bmp'};
