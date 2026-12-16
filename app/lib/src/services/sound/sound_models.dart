import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../app_settings.dart';
import '../model_fetch.dart';

/// 觅音用的模型：第一次用到时下载，放在设置目录的 `models/sound-v1/` 下，不打进安装包。
///
/// * 降噪：DPDFNet 48kHz 版（Ceva，Apache-2.0），约 10MB。原版和 sherpa-onnx 转好的版本都能用，大小不同。
/// * 人声分离：UVR 的 MDX-Net 人声模型 Voc_FT，约 64MB。模型许可证官方没有注明，所以不随安装包分发，见开发记录。
///
/// 下载完核对 SHA-256，对不上就删掉换下一个地址。地址按顺序试，国内能连的镜像在前。
class SoundModels {
  SoundModels({
    String? root,
    HttpClient Function()? httpClient,
    this.mirrors = const [],
    SoundModelFile? denoiseFile,
    SoundModelFile? separateFile,
  }) : root = root ?? p.join(p.dirname(AppSettings.instance.file.path), 'models', 'sound-v1'),
       _http = httpClient ?? HttpClient.new,
       _denoise = denoiseFile ?? _dpdfnet,
       _separate = separateFile ?? vocFt;

  static SoundModels? _instance;
  static SoundModels get instance => _instance ??= SoundModels();
  static set instance(SoundModels value) => _instance = value;

  final String root;
  final HttpClient Function() _http;

  /// 优先试的下载地址（例如以后放在自己网站上）：每个地址下按模型目录的相对路径放文件。
  final List<String> mirrors;

  /// 降噪用哪个文件；测试里换成小的假文件。
  final SoundModelFile _denoise;

  static const _dpdfnet = SoundModelFile(
    'denoise/dpdfnet2_48khz_hr.onnx',
    sizes: {
      10493337: '7f0575a5cec0ba4ffd8f8bd657e06d007e4ccdd955d76faab922b9d3291dc14b',
      10596848: '0b399f8a58dc4d70d8cd97541f5c39869406145193b957d00a03b66070944928',
    },
    urls: [
      'https://hf-mirror.com/Ceva-IP/DPDFNet/resolve/main/onnx/dpdfnet2_48khz_hr.onnx',
      'https://huggingface.co/Ceva-IP/DPDFNet/resolve/main/onnx/dpdfnet2_48khz_hr.onnx',
      'https://github.com/k2-fsa/sherpa-onnx/releases/download/speech-enhancement-models/dpdfnet2_48khz_hr.onnx',
    ],
  );

  /// 降噪模型的路径。
  String get denoiseModel => p.join(root, _denoise.path);

  bool get denoiseReady => _denoise.matchesSize(denoiseModel);

  static int get denoiseBytes => _dpdfnet.sizes.keys.first;

  /// 下载降噪模型。[onProgress] 收到已下载字节数和总字节数。
  /// [cancel] 为 true 时尽快停下并抛出 [AsrDownloadCancelled]；全部地址都失败时抛出 [AsrDownloadException]。
  Future<void> downloadDenoise({void Function(int received, int total)? onProgress, bool Function()? cancel}) =>
      _download(_denoise, '降噪模型', onProgress, cancel);

  /// 人声分离用哪个文件；测试里换成小的假文件。
  final SoundModelFile _separate;

  /// sherpa-onnx 用的 Voc_FT 就是 UVR 官方发布的原文件，末尾多了 305 个字节的说明信息（采样率、窗长这些；
  /// 2026-12-12 逐字节比对过）。sherpa-onnx 转好的版本在魔搭和 GitHub 上有，GitHub 国内常常下不动；原版在 HuggingFace
  /// 的镜像上有人放了。所以两种都收：下到原版就自己把说明信息补上，补完的文件和转好的版本一模一样（校验值相同）。
  @visibleForTesting
  static const vocFt = SoundModelFile(
    'separate/UVR-MDX-NET-Voc_FT.onnx',
    sizes: {66762795: 'e411182ce2c53541fefdcc99a8f46f2fe03978eb22038b9497c1d9d95a00fad4'},
    bare: (
      size: 66762490,
      sha256: '534b2070fcc7df514b13ef660dc8cbb328679c2374d04354a5c42bb14ecce111',
      metadata: [
        ('model_type', 'UVR'),
        ('model_name', 'UVR-MDX-NET-Voc_FT'),
        ('sample_rate', '44100'),
        ('comment', 'This model is downloaded from https://github.com/TRvlvr/model_repo/releases'),
        ('n_fft', '6144'),
        ('center', '1'),
        ('window_type', 'hann'),
        ('win_length', '6144'),
        ('hop_length', '1024'),
        ('dim_t', '256'),
        ('dim_f', '3072'),
        ('dim_c', '4'),
        ('stems', '2'),
      ],
    ),
    urls: [
      // sherpa-onnx 团队自己在魔搭上放的，文件在国内；降噪那个魔搭上没有。
      'https://modelscope.cn/models/k2-fsa/sherpa-onnx-models/resolve/master/source-separation-models/UVR-MDX-NET-Voc_FT.onnx',
      'https://hf-mirror.com/Politrees/UVR_resources/resolve/main/models/MDXNet/UVR-MDX-NET-Voc_FT.onnx',
      'https://hf-mirror.com/masszhou/mdxnet/resolve/main/UVR-MDX-NET-Voc_FT.onnx',
      'https://huggingface.co/Politrees/UVR_resources/resolve/main/models/MDXNet/UVR-MDX-NET-Voc_FT.onnx',
      'https://github.com/k2-fsa/sherpa-onnx/releases/download/source-separation-models/UVR-MDX-NET-Voc_FT.onnx',
      'https://github.com/TRvlvr/model_repo/releases/download/all_public_uvr_models/UVR-MDX-NET-Voc_FT.onnx',
    ],
  );

  /// 人声分离模型的路径。
  String get separateModel => p.join(root, _separate.path);

  bool get separateReady => _separate.matchesSize(separateModel);

  static int get separateBytes => vocFt.sizes.keys.first;

  /// 下载人声分离模型，规则同 [downloadDenoise]。
  Future<void> downloadSeparate({void Function(int received, int total)? onProgress, bool Function()? cancel}) =>
      _download(_separate, '人声分离模型', onProgress, cancel);

  Future<void> _download(
    SoundModelFile f,
    String what,
    void Function(int, int)? onProgress,
    bool Function()? cancel,
  ) async {
    final total = f.sizes.keys.first;
    if (!f.matchesSize(p.join(root, f.path))) {
      final errors = <String>[];
      if (!await _tryUrls(f, (n) => onProgress?.call(n < total ? n : total, total), cancel, errors)) {
        throw AsrDownloadException('$what下载失败\n${errors.toSet().join('\n')}');
      }
    }
    onProgress?.call(total, total);
  }

  /// 按顺序试镜像和 [f] 的地址，成功返回 true；失败的原因记进 [errors]。
  Future<bool> _tryUrls(
    SoundModelFile f,
    void Function(int) report,
    bool Function()? cancel,
    List<String> errors,
  ) async {
    final target = p.join(root, f.path);
    await Directory(p.dirname(target)).create(recursive: true);
    final urls = [for (final m in mirrors) '${m.replaceFirst(RegExp(r'/+$'), '')}/${f.path}', ...f.urls];
    for (final url in urls) {
      final part = '$target.part';
      try {
        var digest = await fetchWithSha256(url, part, report: report, cancel: cancel, httpClient: _http);
        final bare = f.bare;
        if (bare != null && File(part).lengthSync() == bare.size && digest == bare.sha256) {
          // 下到的是原版：补上说明信息，再整个核对一遍。
          await File(part).writeAsBytes(onnxMetadata(bare.metadata), mode: FileMode.append, flush: true);
          digest = (await sha256.bind(File(part).openRead()).first).toString();
        }
        if (f.sizes[File(part).lengthSync()] != digest) {
          errors.add('${Uri.parse(url).host}：文件校验没通过');
          await _delete(part);
          continue;
        }
        await File(part).rename(target);
        return true;
      } on AsrDownloadCancelled {
        await _delete(part);
        rethrow;
      } catch (e) {
        errors.add('${Uri.parse(url).host}：${shortDownloadError(e)}');
        await _delete(part);
      }
    }
    return false;
  }

  static Future<void> _delete(String path) async {
    try {
      await File(path).delete();
    } on FileSystemException {
      // 没有就算了
    }
  }
}

/// 一个模型文件：模型目录下的相对路径、可接受的“大小 → SHA-256”、下载地址。
///
/// [bare] 是没带说明信息的原版：下到它时在末尾补上 [onnxMetadata] 就成了 [sizes] 里的成品。
class SoundModelFile {
  const SoundModelFile(this.path, {required this.sizes, required this.urls, this.bare});

  final String path;
  final Map<int, String> sizes;
  final List<String> urls;
  final ({int size, String sha256, List<(String, String)> metadata})? bare;

  bool matchesSize(String file) {
    final f = File(file);
    return f.existsSync() && sizes.containsKey(f.lengthSync());
  }
}

/// ONNX 文件里“说明信息”（metadata_props）的字节：每一项是“字段 14、长度、键、值”，可以直接接在文件末尾
/// （protobuf 允许同一个字段分开写多次）。键、值和整项都要短于 128 个字节。
List<int> onnxMetadata(List<(String, String)> entries) {
  final out = <int>[];
  for (final (key, value) in entries) {
    final k = utf8.encode(key), v = utf8.encode(value);
    final body = [0x0a, k.length, ...k, 0x12, v.length, ...v];
    if (k.length > 127 || v.length > 127 || body.length > 127) throw ArgumentError('说明信息太长：$key');
    out
      ..add(0x72)
      ..add(body.length)
      ..addAll(body);
  }
  return out;
}
