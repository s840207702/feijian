/// 发给模型的一条消息。
class LlmMessage {
  const LlmMessage(this.role, this.content);

  /// `system`、`user` 或 `assistant`。
  final String role;
  final String content;
}
