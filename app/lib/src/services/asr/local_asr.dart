import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:feijian_core/feijian_core.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as so;

import 'asr_models.dart';

/// 本地语音识别：声音不出本机，不用联网、不用 key、不限次数。
///
/// 输入是 [asrAudioArgs] 转出来的 16kHz 单声道 PCM。在后台 isolate 里跑：断句模型切出说话的段 →
/// 太长的段在最安静处再切 → Paraformer 逐段识别（带每个字的时间）→ 标点模型加标点。
/// 主 isolate 拿到结果后用 [transcriptFromAsr] 拼回字、转数字、断成字幕长度的句子。
class LocalAsr {
  LocalAsr([AsrModels? models]) : models = models ?? AsrModels.instance;

  final AsrModels models;

  /// 最近几次识别的原始结果（只在内存里）：同一条视频换了口播稿再来，不用重新识别。
  static final _recent = <String, List<AsrSegment>>{};

  /// 识别一个 PCM 文件。[onProgress] 收到 0～1 的进度；[isCancelled] 为 true 时停下并抛出 [AsrCancelled]。
  /// [script] 是口播稿（选填）：对着稿子改识别错字，[onAligned] 收到改了哪些。
  /// [corrections] 是常用词纠正表（错的写法 → 对的），[onCorrected] 收到改了哪些。
  /// [cacheKey] 标识这条声音（例如文件路径 + 大小 + 修改时间），给了就记住识别结果。
  Future<Transcript> transcribe(
    String pcmPath, {
    required double duration,
    void Function(double progress)? onProgress,
    bool Function()? isCancelled,
    String? script,
    void Function(ScriptAlignment alignment)? onAligned,
    Map<String, String> corrections = const {},
    void Function(List<ScriptFix> fixes)? onCorrected,
    String? cacheKey,
  }) async {
    var segments = cacheKey == null ? null : _recent[cacheKey];
    if (segments == null) {
      if (!models.ready) throw const AsrModelsMissing();
      segments = await _run(
        _Job(
          pcm: pcmPath,
          model: models.paraformerModel,
          tokens: models.paraformerTokens,
          punctModel: models.punctModel,
          vad: models.vadModel,
          threads: math.max(1, math.min(4, Platform.numberOfProcessors - 1)),
        ),
        onProgress,
        isCancelled,
      );
      if (cacheKey != null) {
        _recent[cacheKey] = segments;
        while (_recent.length > 4) {
          _recent.remove(_recent.keys.first);
        }
      }
    }
    return transcriptFromAsr(
      segments,
      duration: duration,
      script: script,
      onAligned: onAligned,
      corrections: corrections,
      onCorrected: onCorrected,
    );
  }

  Future<List<AsrSegment>> _run(_Job job, void Function(double)? onProgress, bool Function()? isCancelled) async {
    final port = ReceivePort();
    final done = Completer<List<AsrSegment>>();
    final isolate = await Isolate.spawn(_worker, (job, port.sendPort), onError: port.sendPort, onExit: port.sendPort);
    Timer? watch;
    watch = Timer.periodic(const Duration(milliseconds: 200), (_) {
      if ((isCancelled?.call() ?? false) && !done.isCompleted) {
        isolate.kill(priority: Isolate.immediate);
        done.completeError(const AsrCancelled());
      }
    });
    port.listen((msg) {
      if (done.isCompleted) return;
      switch (msg) {
        case ('progress', final double v):
          onProgress?.call(v);
        case ('done', final List<AsrSegment> segs):
          done.complete(segs);
        case ('error', final String e):
          done.completeError(AsrException(e));
        case [final Object e, _]: // isolate 里没接住的异常
          done.completeError(AsrException('$e'));
        case null: // isolate 退出了但没给结果（比如原生库崩了）
          done.completeError(const AsrException('识别程序意外退出'));
      }
    });
    try {
      return await done.future;
    } finally {
      watch.cancel();
      port.close();
      isolate.kill();
    }
  }
}

class _Job {
  const _Job({
    required this.pcm,
    required this.model,
    required this.tokens,
    required this.punctModel,
    required this.vad,
    required this.threads,
  });

  final String pcm;
  final String model;
  final String tokens;
  final String punctModel;
  final String vad;
  final int threads;
}

const _sampleRate = 16000;

/// 说话的两段之间停顿不超过这么多秒、连起来不超过 [_maxSegmentSeconds] 时，一起识别。
const _groupGap = 0.6;

/// 相邻两段间隔不超过这么多秒、合起来不超过这么多字时，连起来一起加标点。
const _joinGap = 0.6;
const _joinChars = 150;

/// 超过这个长度的段在最安静的地方再切（口播剪过气口后常常一口气几十秒）。
const _maxSegmentSeconds = 12.0;

Future<void> _worker((_Job, SendPort) args) async {
  final (job, out) = args;
  try {
    so.initBindings();
    final rec = so.OfflineRecognizer(
      so.OfflineRecognizerConfig(
        model: so.OfflineModelConfig(
          paraformer: so.OfflineParaformerModelConfig(model: job.model),
          tokens: job.tokens,
          numThreads: job.threads,
          debug: false,
        ),
      ),
    );
    so.OfflinePunctuation? punct;
    try {
      punct = so.OfflinePunctuation(
        config: so.OfflinePunctuationConfig(
          model: so.OfflinePunctuationModelConfig(ctTransformer: job.punctModel, numThreads: job.threads, debug: false),
        ),
      );
    } catch (_) {
      punct = null; // 没有标点也能用：只按停顿断句
    }
    final vad = so.VoiceActivityDetector(
      config: so.VadModelConfig(
        sileroVad: so.SileroVadModelConfig(model: job.vad, minSilenceDuration: 0.15, maxSpeechDuration: 30),
        sampleRate: _sampleRate,
        debug: false,
      ),
      bufferSizeInSeconds: 120,
    );

    final file = File(job.pcm).openSync();
    final totalSamples = file.lengthSync() ~/ 2;

    // 第一步：断句模型只用来找出哪里在说话（很快，占进度的前 10%）。
    final speech = <(int, int)>[];
    void drain() {
      while (!vad.isEmpty()) {
        final seg = vad.front();
        speech.add((seg.start, seg.start + seg.samples.length));
        vad.pop();
      }
    }

    // 30 秒一块读，长视频也不会把整段声音放进内存。
    const window = 512;
    final chunk = Uint8List(_sampleRate * 30 * 2);
    var processed = 0;
    while (true) {
      final n = file.readIntoSync(chunk);
      if (n <= 0) break;
      final samples = _toFloat(chunk, n);
      for (var i = 0; i < samples.length; i += window) {
        vad.acceptWaveform(Float32List.sublistView(samples, i, math.min(i + window, samples.length)));
        if (!vad.isEmpty()) drain();
      }
      processed += samples.length;
      out.send(('progress', totalSamples == 0 ? 0.1 : 0.1 * processed / totalSamples));
    }
    vad.flush();
    drain();

    // 第二步：停顿很短的相邻几段连起来一起识别（连同中间的停顿，从原始声音里取）。
    // 半秒的一小段单独识别很容易错（“大家好”听成别的），带上前后文就准了。
    final groups = <(int, int)>[];
    for (final (a, b) in speech) {
      if (groups.isNotEmpty &&
          a - groups.last.$2 <= _groupGap * _sampleRate &&
          b - groups.last.$1 <= _maxSegmentSeconds * _sampleRate) {
        groups.last = (groups.last.$1, b);
      } else {
        groups.add((a, b));
      }
    }
    final speechSamples = groups.fold(0, (sum, g) => sum + g.$2 - g.$1);
    var decoded = 0;
    final raw = <({double start, double end, String text, List<AsrToken> tokens})>[];
    const pad = _sampleRate ~/ 10;
    for (final (i, (a, b)) in groups.indexed) {
      // 两头各多取 0.1 秒（不超过和邻段间隔的一半），免得第一个字的开头被切掉。
      final from = a - math.min<int>(pad, (a - (i == 0 ? 0 : groups[i - 1].$2)) ~/ 2);
      final to = b + math.min<int>(pad, ((i + 1 < groups.length ? groups[i + 1].$1 : totalSamples) - b) ~/ 2);
      file.setPositionSync(from * 2);
      final bytes = file.readSync((to - from) * 2);
      for (final (s, piece) in _splitLong(from, _toFloat(bytes, bytes.length))) {
        final stream = rec.createStream();
        stream.acceptWaveform(samples: piece, sampleRate: _sampleRate);
        rec.decode(stream);
        final r = rec.getResult(stream);
        stream.free();
        final text = r.text.trim();
        if (text.isEmpty) continue;
        final offset = s / _sampleRate;
        raw.add((
          start: offset,
          end: offset + piece.length / _sampleRate,
          text: text,
          tokens: [
            if (r.timestamps.length == r.tokens.length)
              for (final (i, t) in r.tokens.indexed) AsrToken(t, offset + r.timestamps[i]),
          ],
        ));
      }
      decoded += b - a;
      out.send(('progress', 0.1 + 0.9 * decoded / math.max(1, speechSamples)));
    }
    file.closeSync();

    // 第三步：间隔很短的相邻段连起来一起加标点（标点模型要看到完整的句子才加得准）。
    final segments = <AsrSegment>[];
    var i = 0;
    while (i < raw.length) {
      var j = i + 1;
      var chars = raw[i].text.length;
      while (j < raw.length && raw[j].start - raw[j - 1].end <= _joinGap && chars + raw[j].text.length <= _joinChars) {
        chars += raw[j].text.length;
        j++;
      }
      final group = raw.sublist(i, j);
      final text = group.map((g) => g.text).join(' ');
      segments.add(
        AsrSegment(
          start: group.first.start,
          end: group.last.end,
          tokens: [for (final g in group) ...g.tokens],
          punctuated: punct?.addPunct(text) ?? '',
        ),
      );
      i = j;
    }
    vad.free();
    punct?.free();
    rec.free();
    out.send(('done', segments));
  } catch (e) {
    out.send(('error', '$e'));
  }
}

Float32List _toFloat(Uint8List bytes, int n) {
  final count = n ~/ 2;
  final view = ByteData.sublistView(bytes, 0, count * 2);
  final f = Float32List(count);
  for (var i = 0; i < count; i++) {
    f[i] = view.getInt16(i * 2, Endian.little) / 32768.0;
  }
  return f;
}

/// 超长的段在中间三分之一范围里最安静的 50 毫秒处切开，递归到都不超长。
List<(int, Float32List)> _splitLong(int start, Float32List s) {
  if (s.length / _sampleRate <= _maxSegmentSeconds) return [(start, s)];
  const frame = _sampleRate ~/ 20;
  final frames = s.length ~/ frame;
  var best = frames ~/ 3;
  var bestRms = double.infinity;
  for (var k = frames ~/ 3; k < 2 * frames ~/ 3; k++) {
    var sum = 0.0;
    for (var j = k * frame; j < (k + 1) * frame; j++) {
      sum += s[j] * s[j];
    }
    if (sum < bestRms) {
      bestRms = sum;
      best = k;
    }
  }
  final cut = best * frame + frame ~/ 2;
  return [
    ..._splitLong(start, Float32List.sublistView(s, 0, cut)),
    ..._splitLong(start + cut, Float32List.sublistView(s, cut)),
  ];
}

class AsrCancelled implements Exception {
  const AsrCancelled();

  @override
  String toString() => '已取消';
}

class AsrModelsMissing implements Exception {
  const AsrModelsMissing();

  @override
  String toString() => '还没有下载识别模型';
}

class AsrException implements Exception {
  const AsrException(this.message);

  final String message;

  @override
  String toString() => '识别失败：$message';
}
