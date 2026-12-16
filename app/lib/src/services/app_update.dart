import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:feijian_core/feijian_core.dart' show compareVersions;
import 'package:feijian_online/feijian_online.dart' show HttpFetcher;
import 'package:flutter/foundation.dart';

import 'app_settings.dart';

/// 网站上 `feijian/version.json` 里的一条版本信息（已按本机平台取好）。
///
/// 文件格式：
/// ```json
/// {
///   "format": "feijian-version/0.1",
///   "latest": "5.6.0",
///   "released": "2026-12-20",
///   "minSupported": "5.0.0",
///   "download": "https://feige177.com/feijian/#download",
///   "notes": ["新增……", "修好……"],
///   "platforms": {
///     "windows": {
///       "latest": "5.5.0",
///       "package": { "url": "https://github.com/…/feijian-5.5.0-windows-x64.zip", "size": 164700000, "sha256": "…" },
///       "patch": { "url": "https://download.feige177.com/…", "size": 5100000, "sha256": "…", "from": ["5.4.0"] }
///     }
///   }
/// }
/// ```
/// `platforms` 可选，键见 [AppUpdate.currentPlatform]：某个平台的新版还没出时，单独写它的 latest / download。`package` 是整个安装包，`patch` 是只有改动过的
/// 文件的小包，从 `from` 里那几个版本更新时用它；两样都由 `tools/version_json.py` 生成，都没写时只能去网页下载。
class UpdateInfo {
  const UpdateInfo({
    required this.latest,
    required this.download,
    this.released,
    this.minSupported,
    this.notes = const [],
    this.package,
    this.patch,
  });

  final String latest;
  final String download;
  final String? released;

  /// 低于这个版本就不能正常用了（例如网站接口改了），这时每次启动都提示。
  final String? minSupported;
  final List<String> notes;

  /// 整个安装包。
  final UpdatePackage? package;

  /// 只有改动过的文件的小包；先用它，拼不出新版时再下整个的。
  final UpdatePackage? patch;

  static final _version = RegExp(r'^\d+\.\d+\.\d+$');
  static const maxNotes = 8;
  static const maxNoteLength = 120;

  /// 解析版本文件；格式不对返回 null（当作没查到，不打扰用户）。
  ///
  /// [source] 是版本文件自己的地址：安装包除了非哥网站，也可以和版本文件放在同一个地方。
  static UpdateInfo? parse(Object? json, {required String platform, String source = AppUpdate.versionUrl}) {
    if (json is! Map) return null;
    final format = json['format'];
    if (format is! String || !format.startsWith('feijian-version/')) return null;
    final override = json['platforms'] is Map ? (json['platforms'] as Map)[platform] : null;
    final local = override is Map ? override : const {};
    final latest = local['latest'] ?? json['latest'];
    if (latest is! String || !_version.hasMatch(latest)) return null;
    final min = json['minSupported'];
    final notes = json['notes'] is List ? json['notes'] as List : const [];
    final released = json['released'];
    return UpdateInfo(
      latest: latest,
      download: safeDownloadUrl(local['download'] ?? json['download']),
      released: released is String && released.length <= 20 ? released : null,
      minSupported: min is String && _version.hasMatch(min) ? min : null,
      notes: [
        for (final n in notes.take(maxNotes))
          if (n is String && n.trim().isNotEmpty)
            n.trim().length > maxNoteLength ? '${n.trim().substring(0, maxNoteLength)}…' : n.trim(),
      ],
      package: UpdatePackage.parse(local['package'], source: source),
      patch: UpdatePackage.parse(local['patch'], source: source),
    );
  }

  /// 只打开非哥网站上的 https 地址；别的一律换成落地页的下载区。
  static String safeDownloadUrl(Object? url) {
    if (url is! String) return AppUpdate.downloadPage;
    final uri = Uri.tryParse(url);
    return uri != null && _ours(uri) ? uri.toString() : AppUpdate.downloadPage;
  }

  /// 整个安装包放在自己的 GitHub 发布页（免费）。
  static bool _ourGithub(Uri uri) =>
      uri.scheme == 'https' &&
      uri.userInfo.isEmpty &&
      uri.host.toLowerCase() == 'github.com' &&
      uri.port == 443 &&
      uri.pathSegments.firstOrNull == 's840207702';

  static bool _ours(Uri uri) {
    final host = uri.host.toLowerCase();
    return uri.scheme == 'https' && uri.userInfo.isEmpty && (host == 'feige177.com' || host.endsWith('.feige177.com'));
  }

  Map<String, Object?> toJson() => {
    'format': 'feijian-version/0.1',
    'latest': latest,
    'download': download,
    'released': ?released,
    'minSupported': ?minSupported,
    'notes': notes,
  };

  /// 存进设置的样子：本机平台的安装包也要带上，下次启动不联网也能点更新。
  Map<String, Object?> toCache(String platform) => {
    ...toJson(),
    if (package != null || patch != null)
      'platforms': {
        platform: {'package': ?package?.toJson(), 'patch': ?patch?.toJson()},
      },
  };
}

/// 一键更新用的安装包或小包：从哪下、多大、内容的 SHA-256（下完核对，对不上就不用）。
class UpdatePackage {
  const UpdatePackage({required this.url, required this.size, required this.sha256, this.from = const []});

  final String url;
  final int size;
  final String sha256;

  /// 小包能从哪几个版本更新；整个安装包不看这个。
  final List<String> from;

  static const maxSize = 1024 * 1024 * 1024;
  static final _sha = RegExp(r'^[0-9a-f]{64}$');

  /// 三样缺一样、或者地址不是自己的，都当没有（退回去网页下载）。
  static UpdatePackage? parse(Object? json, {required String source}) {
    if (json is! Map) return null;
    final url = json['url'], size = json['size'], sha = json['sha256'];
    if (url is! String || size is! int || sha is! String) return null;
    if (size <= 0 || size > maxSize || !_sha.hasMatch(sha)) return null;
    final uri = Uri.tryParse(url), from = Uri.tryParse(source);
    if (uri == null || !uri.hasAuthority) return null;
    final beside =
        from != null &&
        const {'http', 'https'}.contains(uri.scheme) &&
        uri.userInfo.isEmpty &&
        (uri.scheme, uri.host, uri.port) == (from.scheme, from.host, from.port);
    if (!UpdateInfo._ours(uri) && !UpdateInfo._ourGithub(uri) && !beside) return null;
    final base = json['from'];
    return UpdatePackage(
      url: uri.toString(),
      size: size,
      sha256: sha,
      from: base is List ? base.whereType<String>().toList() : const [],
    );
  }

  Map<String, Object?> toJson() => {'url': url, 'size': size, 'sha256': sha256, if (from.isNotEmpty) 'from': from};
}

enum UpdateCheckResult { upToDate, available, failed }

/// 检查更新：启动后在后台读网站上的小版本文件，有新版就在欢迎页亮出“新版本”，点开能一键更新（见 [AppUpdater]）。
///
/// - 一天最多自动查一次；结果存在设置里，下次启动不联网也能先显示上次查到的新版。
/// - 没网、网站没上线、文件格式不对：都当没查到，不弹任何东西。
/// - 请求里只有版本号和平台（User-Agent），不带任何用户信息。
class AppUpdate extends ChangeNotifier {
  AppUpdate({
    required this.currentVersion,
    String? platform,
    HttpFetcher? fetcher,
    AppSettings? settings,
    DateTime Function()? now,
    this.url = versionUrl,
  }) : platform = platform ?? currentPlatform(),
       _fetcher = fetcher ?? HttpFetcher(timeout: const Duration(seconds: 8)),
       _settings = settings ?? AppSettings.instance,
       _now = now ?? DateTime.now;

  /// 试更新流程时用 `--dart-define=FEIJIAN_UPDATE_URL=…` 打一个连本机的包；正式包不带，只认网站。
  static const versionUrl = String.fromEnvironment(
    'FEIJIAN_UPDATE_URL',
    defaultValue: 'https://feige177.com/feijian/version.json',
  );
  static const downloadPage = 'https://feige177.com/feijian/#download';

  /// 自动检查的间隔。
  static const interval = Duration(hours: 20);
  static const maxBytes = 64 * 1024;

  static const _kCache = 'update.cache';
  static const _kCheckedAt = 'update.checkedAt';

  /// 构建时拿到了真实版本号才有（单元测试、没传版本号的调试运行里为 null，这时不检查）。
  static AppUpdate? instance;

  final String currentVersion;
  final String platform;
  final String url;
  final HttpFetcher _fetcher;
  final AppSettings _settings;
  final DateTime Function() _now;

  UpdateInfo? _info;
  bool _checking = false;
  Future<UpdateCheckResult>? _pending;

  UpdateInfo? get info => _info;
  bool get checking => _checking;

  /// 网站上的版本比本机新。
  bool get hasUpdate => _info != null && compareVersions(_info!.latest, currentVersion) > 0;

  /// 本机版本已经低于网站说的最低可用版本。
  bool get mustUpdate {
    final min = _info?.minSupported;
    return min != null && compareVersions(currentVersion, min) < 0;
  }

  String get downloadUrl => _info?.download ?? downloadPage;

  /// Mac 的两种芯片是两个安装包：`macos` 是 Apple 芯片（5.50 起就这么叫，不能改），`macos-intel` 是 Intel。
  static String currentPlatform() => Platform.isMacOS
      ? macPlatform(Abi.current())
      : Platform.isWindows
      ? 'windows'
      : Platform.isLinux
      ? 'linux'
      : Platform.operatingSystem;

  static String macPlatform(Abi abi) => abi == Abi.macosX64 ? 'macos-intel' : 'macos';

  /// 启动时调用：先显示上次查到的结果，离上次检查超过 [interval] 再联网查一次。
  Future<void> checkOnLaunch() async {
    _loadCache();
    final last = DateTime.tryParse(_settings.getString(_kCheckedAt) ?? '');
    final now = _now();
    // 时间往回调过（last 在未来）也重新查。
    if (last != null && !last.isAfter(now) && now.difference(last) < interval) return;
    await check();
  }

  /// 立即检查（用户点“检查更新”也走这里）。同时只发一个请求。
  Future<UpdateCheckResult> check() => _pending ??= _check().whenComplete(() => _pending = null);

  Future<UpdateCheckResult> _check() async {
    _checking = true;
    notifyListeners();
    try {
      final res = await _fetcher.get(
        url,
        headers: {'user-agent': 'feijian/$currentVersion ($platform)', 'cache-control': 'no-cache'},
      );
      if (res.statusCode != 200 || res.bytes.length > maxBytes) return UpdateCheckResult.failed;
      final info = UpdateInfo.parse(jsonDecode(utf8.decode(res.bytes)), platform: platform, source: url);
      if (info == null) return UpdateCheckResult.failed;
      _info = info;
      try {
        await _settings.setString(_kCache, jsonEncode(info.toCache(platform)));
        await _settings.setString(_kCheckedAt, _now().toIso8601String());
      } catch (_) {
        // 设置写不进去不影响这次显示。
      }
      return hasUpdate ? UpdateCheckResult.available : UpdateCheckResult.upToDate;
    } catch (_) {
      // 没网、超时、网站返回了网页而不是 JSON：都当没查到。
      return UpdateCheckResult.failed;
    } finally {
      _checking = false;
      notifyListeners();
    }
  }

  void _loadCache() {
    if (_info != null) return;
    final raw = _settings.getString(_kCache);
    if (raw == null) return;
    try {
      _info = UpdateInfo.parse(jsonDecode(raw), platform: platform, source: url);
    } catch (_) {
      return;
    }
    if (_info != null) notifyListeners();
  }
}
