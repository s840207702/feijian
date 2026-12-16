import 'media_executor.dart';

/// 探测可用的 H.264 硬件编码器，移植 4.0 的 `detect_gpu_encoder`：
/// 逐个试编 1 秒空画面，第一个成功的就用它；都不行就用 CPU（libx264）。结果缓存。
///
/// 只返回编码器名（例如 `h264_nvenc`），具体参数由 core 的 `subclipArgs` 决定。
class EncoderProbe {
  EncoderProbe(this.executor);

  final MediaExecutor executor;
  String? _cached;

  /// [candidates] 按优先级排列的编码器名；[testArgs] 生成某个编码器的测试参数。
  Future<String> detect({
    required List<String> candidates,
    required List<String> Function(String encoder) testArgs,
    String fallback = 'libx264',
  }) async {
    final cached = _cached;
    if (cached != null) return cached;
    for (final encoder in candidates) {
      try {
        final result = await executor.run(testArgs(encoder)).timeout(const Duration(seconds: 8));
        if (result.ok) return _cached = encoder;
      } on Exception {
        continue;
      }
    }
    return _cached = fallback;
  }
}
