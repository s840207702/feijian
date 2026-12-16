import 'dart:io';

import 'package:feijian_core/feijian_core.dart';
import 'package:path/path.dart' as p;

import 'http_fetcher.dart';
import 'parsers.dart';
import 'yt_dlp.dart';

/// 下载结果（4.0 `SmartVideoDownloader.download` 返回的字典）。
class DownloadResult {
  const DownloadResult.success({
    required this.filePath,
    required this.title,
    required this.source,
    this.isAlbum = false,
    this.imageCount = 0,
    this.imageTotal = 0,
  }) : ok = true,
       error = null;

  const DownloadResult.failure(this.error, {this.isAlbum = false, this.title})
    : ok = false,
      filePath = null,
      source = null,
      imageCount = 0,
      imageTotal = 0;

  final bool ok;

  /// 视频文件路径；图集时是保存图片的文件夹。
  final String? filePath;
  final String? title;

  /// `yt-dlp`、`direct-http` 或 `album-images`。
  final String? source;
  final String? error;
  final bool isAlbum;
  final int imageCount;

  /// 图集一共有几张（[imageCount] 是成功保存的张数）。
  final int imageTotal;
}

/// 下载进度：[fraction] 是 0~1（不知道总大小时为 null），[bytes] 是已经下了多少字节（图集按张数算，为 null）。
typedef DownloadProgress = void Function(double? fraction, int? bytes);

/// 多平台下载，流程与 4.0 相同：
///
/// 1. 从文案里取链接并解析平台；图集直接下载图片；
/// 2. 依次用 yt-dlp 下载“解析后的地址”和“原地址”；
/// 3. 都失败时，用解析出的直链直接下载；再不行用 yt-dlp 下载直链。
///
/// 没有 yt-dlp 时跳过第 2 步。
class SmartVideoDownloader {
  SmartVideoDownloader({HttpFetcher? fetcher, this.ytDlp})
    : http = fetcher ?? HttpFetcher(timeout: const Duration(seconds: 30));

  final HttpFetcher http;
  final YtDlp? ytDlp;

  /// 先下载到 [outputDir] 里本次专用的临时文件夹，成功后再以不重名的名字移出来：
  /// yt-dlp 不会把以前下过的同名文件当成这次的结果，直链的 `.part` 也不会和别的下载撞上。
  /// [onProgress] 报下载进度（解析链接那一段不报）。
  Future<DownloadResult> download(String textOrUrl, String outputDir, {DownloadProgress? onProgress}) async {
    await Directory(outputDir).create(recursive: true);
    final staging = await Directory(outputDir).createTemp('.feijian_downloading_');
    try {
      final r = await _download(textOrUrl, staging.path, onProgress);
      final src = r.filePath;
      if (!r.ok || src == null) return r;
      final target = _unique(p.join(outputDir, p.basename(src)));
      if (r.isAlbum) {
        await Directory(src).rename(target);
      } else {
        await File(src).rename(target);
      }
      return DownloadResult.success(
        filePath: target,
        title: r.title,
        source: r.source,
        isAlbum: r.isAlbum,
        imageCount: r.imageCount,
        imageTotal: r.imageTotal,
      );
    } finally {
      try {
        if (await staging.exists()) await staging.delete(recursive: true);
      } on FileSystemException {
        // 临时文件夹删不掉不影响结果。
      }
    }
  }

  Future<DownloadResult> _download(String textOrUrl, String outputDir, DownloadProgress? onProgress) async {
    final extracted = extractUrlFromText(textOrUrl) ?? textOrUrl.trim();
    if (extracted.isEmpty) return const DownloadResult.failure('未找到有效的视频链接');
    final url = ensureScheme(extracted);
    final resolved = await resolveVideoSource(url, http);
    if (resolved.isAlbum) return _downloadAlbum(resolved, outputDir, onProgress);

    // 抖音要人机验证：再试也没用（越试越久），直接说清楚。
    if (resolved.parserSource == douyinCaptchaSource) {
      return const DownloadResult.failure(
        '抖音要求先做人机验证，暂时不给这条视频。多半是这个网络短时间里取了太多条。\n\n'
        '先歇一阵（半小时以上）再试，或者换个网络，比如连手机热点。',
      );
    }
    // 小红书随机拦：不自动接着撞（越撞越容易被限），请用户隔一会儿自己再点一次。
    if (resolved.parserSource == xhsBlockedSource) {
      return const DownloadResult.failure(
        '小红书这次没给这条视频，多半是它随机拦了一下，不是链接坏了。\n\n'
        '隔几秒再点一次，多半就行。连着几次都不行，就歇一阵再来，或者换个网络，比如连手机热点。\n\n'
        '链接要用小红书“分享 → 复制链接”拿到的，从浏览器地址栏抄的可能缺口令。',
      );
    }
    final errors = <String>[];
    final yt = ytDlp;
    final media = resolved.mediaUrl;
    // 抖音：yt-dlp 不带浏览器 cookie 下不了，解析到了直链就先用直链，省掉两次注定失败的尝试。
    var directTried = false;
    if (resolved.platform == VideoPlatform.douyin && media != null && media.startsWith('http')) {
      directTried = true;
      final direct = await _direct(media, outputDir, resolved, onProgress);
      if (direct.ok) return direct;
      errors.add(direct.error ?? '直链下载失败');
    }
    if (yt != null) {
      for (final candidate in {resolved.resolvedUrl, url}) {
        final r = await yt.download(candidate, outputDir, onProgress: onProgress);
        if (r.ok)
          return DownloadResult.success(
            filePath: r.filePath!,
            title: r.title ?? resolved.title ?? '',
            source: 'yt-dlp',
          );
        errors.add(r.error ?? 'yt-dlp失败');
      }
    }

    if (media != null && media.startsWith('http')) {
      if (!directTried) {
        final direct = await _direct(media, outputDir, resolved, onProgress);
        if (direct.ok) return direct;
        errors.add(direct.error ?? '直链下载失败');
      }
      if (yt != null) {
        final r = await yt.download(media, outputDir, onProgress: onProgress);
        if (r.ok)
          return DownloadResult.success(
            filePath: r.filePath!,
            title: r.title ?? resolved.title ?? '',
            source: 'yt-dlp',
          );
        errors.add(r.error ?? '媒体URL下载失败');
      }
    } else if (url.startsWith('http') &&
        downloadMediaExtensions.contains(p.extension(Uri.parse(url).path).toLowerCase())) {
      // 用户直接复制的媒体直链（`https://…/clip.mp4`），平台没解析出来时直接下载它。
      final direct = await _direct(url, outputDir, resolved, onProgress);
      if (direct.ok) return direct;
      errors.add(direct.error ?? '直链下载失败');
    } else if (yt == null) {
      errors.add('未解析到视频直链');
    }
    // 抖音没给出视频地址：多半是短时间里取得太多次被限了，说清楚怎么办，原话放在后面。
    if (resolved.platform == VideoPlatform.douyin && media == null) {
      var raw = errors.toSet().where((e) => e.isNotEmpty).take(1).join();
      if (raw.length > 120) raw = '${raw.substring(0, 120)}…';
      return DownloadResult.failure(
        '抖音这会儿没给出这条视频的地址，多半是短时间里取得太多次。过几分钟再试；一直不行，就是抖音又改了规则，等非剪更新。'
        '${raw.isEmpty ? '' : '\n\n原话：$raw'}',
        title: resolved.title,
      );
    }
    final compact = errors.where((e) => e.isNotEmpty).take(3).join('; ');
    return DownloadResult.failure(compact.isEmpty ? '下载失败' : compact, title: resolved.title);
  }

  Future<DownloadResult> _direct(
    String mediaUrl,
    String outputDir,
    ResolvedSource r,
    DownloadProgress? onProgress,
  ) async {
    final title = sanitizeFilename(r.title ?? 'direct_media');
    final temp = File(p.join(outputDir, '.$title.part'));
    try {
      final resp = await http.download(
        mediaUrl,
        temp,
        headers: {'User-Agent': r.userAgent ?? mobileUserAgent, if (r.referer != null) 'Referer': r.referer!},
        onProgress: onProgress == null ? null : (got, total) => onProgress(total > 0 ? got / total : null, got),
      );
      var ext = contentTypeExtensions[resp.contentType];
      if (ext == null) {
        final pathExt = p.extension(Uri.parse(resp.finalUrl).path).toLowerCase();
        ext = downloadMediaExtensions.contains(pathExt) ? pathExt : '.mp4';
      }
      final target = _unique(p.join(outputDir, '$title$ext'));
      await temp.rename(target);
      return DownloadResult.success(filePath: target, title: title, source: 'direct-http');
    } catch (e) {
      if (await temp.exists()) await temp.delete();
      return DownloadResult.failure('直链下载失败: $e');
    }
  }

  Future<DownloadResult> _downloadAlbum(ResolvedSource r, String outputDir, DownloadProgress? onProgress) async {
    if (r.images.isEmpty) {
      return DownloadResult.failure('检测到这是图集/图文作品，但未解析到可下载图片。', isAlbum: true, title: r.title);
    }
    final title = sanitizeFilename(r.title ?? '图集作品', defaultName: '图集作品');
    final dir = _unique(p.join(outputDir, title));
    await Directory(dir).create(recursive: true);
    var saved = 0;
    final errors = <String>[];
    for (final (i, url) in r.images.indexed) {
      onProgress?.call(i / r.images.length, null);
      if (!url.startsWith('http')) continue;
      var ext = p.extension(Uri.parse(url).path).toLowerCase();
      if (!downloadImageExtensions.contains(ext)) ext = '.jpg';
      final file = File(p.join(dir, '${(i + 1).toString().padLeft(3, '0')}$ext'));
      try {
        await http.download(
          url,
          file,
          headers: {'User-Agent': r.userAgent ?? mobileUserAgent, if (r.referer != null) 'Referer': r.referer!},
        );
        saved++;
      } catch (e) {
        if (await file.exists()) await file.delete();
        errors.add('$e');
      }
    }
    if (saved == 0) {
      return DownloadResult.failure(
        '图集图片下载失败: ${errors.isEmpty ? '没有保存任何图片' : errors.take(2).join('; ')}',
        isAlbum: true,
        title: title,
      );
    }
    return DownloadResult.success(
      filePath: dir,
      title: title,
      source: 'album-images',
      isAlbum: true,
      imageCount: saved,
      imageTotal: r.images.where((u) => u.startsWith('http')).length,
    );
  }

  /// 已存在时追加 `_1`、`_2`（4.0 的 `_unique_existing_path`）。
  static String _unique(String path) {
    if (!File(path).existsSync() && !Directory(path).existsSync()) return path;
    final dir = p.dirname(path), stem = p.basenameWithoutExtension(path), ext = p.extension(path);
    for (var i = 1; ; i++) {
      final c = p.join(dir, '${stem}_$i$ext');
      if (!File(c).existsSync() && !Directory(c).existsSync()) return c;
    }
  }
}
