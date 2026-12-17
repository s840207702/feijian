import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:feijian_engine/feijian_engine.dart' show runWithApp;
import 'package:flutter/services.dart' show rootBundle;
import 'package:path/path.dart' as p;

import '../app_settings.dart';
import '../model_fetch.dart';

export '../model_fetch.dart' show AsrDownloadCancelled, AsrDownloadException;

/// 本地语音识别用的模型：第一次识别前下载，放在设置目录的 `models/asr-v1/` 下，不打进安装包。
///
/// * 识别：Paraformer 中文大模型（阿里达摩院，Apache-2.0），sherpa-onnx 转好的 int8 版，约 232MB；
/// * 标点：CT-Transformer 中英文标点模型（阿里达摩院，Apache-2.0），int8 版约 72MB；
/// * 断句：silero-vad（MIT），630KB，随包带着（assets/asr/）。
///
/// 每个文件下载完都核对 SHA-256，对不上就删掉重下，不会用到坏文件或被替换过的文件。
/// 下载地址按顺序试，魔搭（ModelScope，文件在国内）在前；hf-mirror 会把大文件转到
/// HuggingFace 在国外的服务器（2026-12-16 从代理出去看到的，国内直连没试过）。
/// 魔搭上的是几个网友从 sherpa-onnx 原样搬来的，随时可能删，所以各列两家，后面接着原来的地址。
class AsrModels {
  AsrModels({String? root, HttpClient Function()? httpClient, this.mirrors = const []})
    : root = root ?? p.join(p.dirname(AppSettings.instance.file.path), 'models', 'asr-v1'),
      _http = httpClient ?? HttpClient.new;

  static AsrModels? _instance;
  static AsrModels get instance => _instance ??= AsrModels();
  static set instance(AsrModels value) => _instance = value;

  final String root;
  final HttpClient Function() _http;

  /// 优先试的下载地址（例如以后放在自己网站上）：每个地址下按模型目录的相对路径放文件，
  /// 如 `https://example.com/asr-v1/paraformer/model.int8.onnx`。都下不来再用公开地址。
  final List<String> mirrors;

  String get paraformerModel => p.join(root, 'paraformer', 'model.int8.onnx');
  String get paraformerTokens => p.join(root, 'paraformer', 'tokens.txt');
  String get punctModel => p.join(root, 'punct', 'model.onnx');
  String get punctTokens => p.join(root, 'punct', 'tokens.json');
  String get vadModel => p.join(root, 'vad', 'silero_vad.onnx');

  static const _punctTarBytes = 64717756;

  /// 下载的总大小（给用户看的“约 308MB”）。
  static const downloadBytes = 243371218 + 75756 + 75519198 + 4207480;
  static String get downloadLabel => '约 ${(downloadBytes / 1024 / 1024).round()}MB';

  /// 都下好了（只看文件在、大小对；哈希在下载时核对过）。
  bool get ready => _parts.every((f) => f.matchesSize(p.join(root, f.path))) && File(vadModel).existsSync();

  static const _hfParaformer = 'csukuangfj/sherpa-onnx-paraformer-zh-2023-09-14/resolve/main';
  static const _punctTar =
      'https://github.com/k2-fsa/sherpa-onnx/releases/download/punctuation-models/sherpa-onnx-punct-ct-transformer-zh-en-vocab272727-2024-04-12-int8.tar.bz2';
  static const _punctTarDir = 'sherpa-onnx-punct-ct-transformer-zh-en-vocab272727-2024-04-12-int8';
  static const _msParaformer = [
    'https://modelscope.cn/models/HZZSCIENCE/sherpa-onnx-paraformer-zh-2023-09-14/resolve/master',
    'https://modelscope.cn/models/xnnehang/sherpa-onnx-paraformer-zh-2023-09-14/resolve/master',
  ];
  static const _msPunctInt8 = [
    'https://modelscope.cn/models/xuvisa/sherpa-onnx-punct-ct-transformer-zh-en-vocab272727/resolve/master',
    'https://modelscope.cn/models/ranger810/sherpa-onnx-punct-ct-transformer-zh-en-vocab272727-2024-04-12-int8/resolve/master',
  ];
  static const _msPunct =
      'https://modelscope.cn/models/csukuangfj/sherpa-onnx-punct-ct-transformer-zh-en-vocab272727-2024-04-12/resolve/master';

  static final _parts = <_ModelFile>[
    _ModelFile(
      'paraformer/model.int8.onnx',
      sizes: {243371218: 'f36a0433bcf096bd6d6f11b80a3ac8bed110bdca632fe0d731df8d1a84475945'},
      urls: [
        for (final m in _msParaformer) '$m/model.int8.onnx',
        'https://hf-mirror.com/$_hfParaformer/model.int8.onnx',
        'https://huggingface.co/$_hfParaformer/model.int8.onnx',
      ],
    ),
    _ModelFile(
      'paraformer/tokens.txt',
      sizes: {75756: '59aba8873a2ed1e122c25fee421e25f283b63290efbde85c1f01a853d83cb6e6'},
      urls: [
        for (final m in _msParaformer) '$m/tokens.txt',
        'https://hf-mirror.com/$_hfParaformer/tokens.txt',
        'https://huggingface.co/$_hfParaformer/tokens.txt',
      ],
    ),
    // 标点模型：先试魔搭上的 int8 版，再试 GitHub 上的（压缩包），最后才是魔搭上的原版（281MB）。
    _ModelFile(
      'punct/model.onnx',
      sizes: {
        75519198: '65a3fb9f5ad7bfb96bf69e0dc4481df97f6ee60513c1d94ce981ba6effd524b1',
        294372519: 'e93593a6dbd69a07f8734ef269dbe861a379755f8d1c8354719432116f2c44bd',
      },
      first: [for (final m in _msPunctInt8) '$m/model.int8.onnx'],
      tar: (url: _punctTar, member: '$_punctTarDir/model.int8.onnx'),
      urls: ['$_msPunct/model.onnx'],
    ),
    _ModelFile(
      'punct/tokens.json',
      sizes: {4207480: 'c960ab87bccea4aa15cf49a59f71973c2c330b46668048cd8da253749ec71ee3'},
      first: [for (final m in _msPunctInt8) '$m/tokens.json'],
      tar: (url: _punctTar, member: '$_punctTarDir/tokens.json'),
      urls: ['$_msPunct/tokens.json'],
    ),
  ];

  /// 把随包的断句模型放到模型目录（模型路径要传给原生库，必须是真实文件）。
  Future<void> installBundled() async {
    final f = File(vadModel);
    if (f.existsSync() && f.lengthSync() > 0) return;
    await f.parent.create(recursive: true);
    final data = await rootBundle.load('assets/asr/silero_vad.onnx');
    await File('${f.path}.part')
        .writeAsBytes(data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes), flush: true);
    await File('${f.path}.part').rename(f.path);
  }

  /// 下载缺的模型文件。[onProgress] 收到已下载字节数和总字节数（估计值）。
  /// [cancel] 为 true 时尽快停下并抛出 [AsrDownloadCancelled]；全部地址都失败时抛出 [AsrDownloadException]。
  Future<void> download({void Function(int received, int total)? onProgress, bool Function()? cancel}) async {
    await installBundled();
    var missing = [
      for (final f in _parts)
        if (!f.matchesSize(p.join(root, f.path))) f,
    ];
    if (missing.isEmpty) return;
    var total = missing.fold(0, (sum, f) => sum + f.sizes.keys.first);
    var done = 0;
    void report(int n) => onProgress?.call(done + n, total);
    // 每个文件试过的地址和失败原因，全失败时一起告诉用户。
    final tried = <_ModelFile, List<String>>{};

    // 1. 优先的地址
    for (final f in missing) {
      final urls = [for (final m in mirrors) '${m.replaceFirst(RegExp(r'/+$'), '')}/${f.path}', ...f.first];
      if (urls.isEmpty) continue;
      final errors = await _tryUrls(f, urls, report, cancel);
      if (errors == null) {
        done += f.sizes.keys.first;
      } else {
        tried[f] = errors;
      }
    }
    missing = [
      for (final f in missing)
        if (!f.matchesSize(p.join(root, f.path))) f,
    ];

    // 2. 同一个压缩包里的文件一起解出来；压缩包下不来（比如国内连不上 GitHub）就改用单个文件的地址。
    final byTar = <String, List<_ModelFile>>{};
    for (final f in missing) {
      if (f.tar != null) (byTar[f.tar!.url] ??= []).add(f);
    }
    for (final entry in byTar.entries) {
      total += _punctTarBytes - entry.value.fold(0, (sum, f) => sum + f.sizes.keys.first);
      final ok = await _fromTar(entry.key, entry.value, report, cancel);
      done += _punctTarBytes;
      if (!ok) {
        for (final f in entry.value) {
          total += f.sizes.keys.last;
          (tried[f] ??= []).add('${Uri.parse(entry.key).host}：下载或解压没成功');
          await _direct(f, f.urls, report, cancel, tried[f]!);
          done += f.sizes.keys.last;
        }
      }
    }

    // 3. 其余文件
    for (final f in missing.where((f) => f.tar == null)) {
      await _direct(f, f.urls, report, cancel, tried[f] ?? []);
      done += f.sizes.keys.first;
    }
    onProgress?.call(total, total);
  }

  Future<void> _direct(
    _ModelFile f,
    List<String> urls,
    void Function(int) report,
    bool Function()? cancel,
    List<String> earlier,
  ) async {
    final errors = await _tryUrls(f, urls, report, cancel);
    if (errors != null) {
      throw AsrDownloadException('识别模型下载失败（${p.basename(f.path)}）\n${[...earlier, ...errors].join('\n')}');
    }
  }

  /// 按顺序试 [urls]，成功返回 null，都失败返回每个地址的原因。
  Future<List<String>?> _tryUrls(
    _ModelFile f,
    List<String> urls,
    void Function(int) report,
    bool Function()? cancel,
  ) async {
    final target = p.join(root, f.path);
    await Directory(p.dirname(target)).create(recursive: true);
    final errors = <String>[];
    for (final url in urls) {
      try {
        final digest = await _fetch(url, '$target.part', report, cancel);
        final size = File('$target.part').lengthSync();
        if (f.sizes[size] != digest) {
          errors.add('${Uri.parse(url).host}：文件校验没通过');
          await _delete('$target.part');
          continue;
        }
        await File('$target.part').rename(target);
        return null;
      } on AsrDownloadCancelled {
        await _delete('$target.part');
        rethrow;
      } catch (e) {
        errors.add('${Uri.parse(url).host}：${_short(e)}');
        await _delete('$target.part');
      }
    }
    return errors;
  }

  /// 下载压缩包、用系统自带的 tar 解开（macOS 和 Windows 10 起都有）。成功返回 true。
  Future<bool> _fromTar(String url, List<_ModelFile> files, void Function(int) report, bool Function()? cancel) async {
    final tmp = await Directory(root).create(recursive: true).then((d) => d.createTemp('download_'));
    try {
      final archive = p.join(tmp.path, 'pack.tar.bz2');
      await _fetch(url, archive, report, cancel);
      final r = await runWithApp('tar', ['-xjf', archive, '-C', tmp.path, for (final f in files) f.tar!.member]);
      if (r.exitCode != 0) return false;
      for (final f in files) {
        final from = File(p.join(tmp.path, f.tar!.member));
        if (!from.existsSync()) return false;
        final size = from.lengthSync();
        final digest = (await sha256.bind(from.openRead()).first).toString();
        if (f.sizes[size] != digest) return false;
        final target = p.join(root, f.path);
        await Directory(p.dirname(target)).create(recursive: true);
        await from.copy('$target.part');
        await File('$target.part').rename(target);
      }
      return true;
    } on AsrDownloadCancelled {
      rethrow;
    } catch (_) {
      return false;
    } finally {
      await tmp.delete(recursive: true).then((_) {}, onError: (_) {});
    }
  }

  /// 下载到 [path]，边下边算 SHA-256。取消时马上停（不等下一块数据到）。
  Future<String> _fetch(String url, String path, void Function(int) report, bool Function()? cancel) =>
      fetchWithSha256(url, path, report: report, cancel: cancel, httpClient: _http);

  static Future<void> _delete(String path) async {
    try {
      await File(path).delete();
    } on FileSystemException {
      // 没有就算了
    }
  }

  static String _short(Object e) => shortDownloadError(e);

  /// 删掉已下载的模型（设置里“重新下载”用）。
  Future<void> remove() async {
    final d = Directory(root);
    if (d.existsSync()) await d.delete(recursive: true);
  }
}

class _ModelFile {
  _ModelFile(this.path, {required this.sizes, this.urls = const [], this.first = const [], this.tar});

  /// 模型目录下的相对路径。
  final String path;

  /// 可接受的“大小 → SHA-256”（标点模型有 int8 和原版两种）。
  final Map<int, String> sizes;
  final List<String> urls;

  /// 有压缩包的文件：比压缩包更先试的单个文件地址；[urls] 是压缩包也不行时用的。
  final List<String> first;
  final ({String url, String member})? tar;

  bool matchesSize(String file) {
    final f = File(file);
    return f.existsSync() && sizes.containsKey(f.lengthSync());
  }
}
