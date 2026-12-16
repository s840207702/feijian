import 'package:feijian_core/feijian_core.dart';

import 'llm_client.dart';

/// AI 校对：把逐字稿分批交给模型，收回改动清单，逐条检查后用上（见 core 的 `ai_proofread.dart`）。
///
/// 只发送文字。模型某一批没按格式回答时重问一次，还不行就跳过那一批（其余照常）；
/// 联网失败、取消等异常原样抛出，由调用方决定怎么告诉用户——识别结果本身不受影响。
Future<ProofreadOutcome> aiProofread(
  LlmClient client,
  Transcript transcript, {
  String? script,
  List<String> terms = const [],
  LlmCancelToken? cancel,
  void Function(int done, int total)? onProgress,
}) async {
  final lines = transcript.lines;
  final fixes = <ProofreadFix>[];
  final total = lines.isEmpty ? 0 : (lines.length / kProofreadBatchLines).ceil();
  for (var b = 0; b < total; b++) {
    cancel?.throwIfCancelled();
    onProgress?.call(b, total);
    final from = b * kProofreadBatchLines;
    final batch = lines.sublist(
      from,
      from + kProofreadBatchLines > lines.length ? lines.length : from + kProofreadBatchLines,
    );
    final messages = proofreadMessages(batch, script: script, terms: terms);
    for (var attempt = 0; attempt < 2; attempt++) {
      final answer = await client.chat(messages, jsonOutput: true, cancel: cancel);
      try {
        fixes.addAll(parseProofread(answer));
        break;
      } on FormatException {
        // 重问一次；还不对就放过这一批
      }
    }
  }
  onProgress?.call(total, total);
  return applyProofread(transcript, fixes, script: script);
}
