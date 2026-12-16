import 'package:feijian_core/feijian_core.dart';

import 'app_settings.dart';

/// 校对设置（字幕页、剪辑页共用）：常用词纠正表、识别完要不要让 AI 再校对一遍。
class ProofreadSettings {
  ProofreadSettings([this._settings]);

  final AppSettings? _settings;
  AppSettings get _s => _settings ?? AppSettings.instance;

  static const _aiKey = 'proofread.ai';
  static const _wordsKey = 'proofread.words';

  /// 识别完自动 AI 校对（字幕页）。要先设置好 AI 模型。
  bool get aiEnabled => _s.getString(_aiKey) == '1';
  Future<void> setAiEnabled(bool on) => _s.setString(_aiKey, on ? '1' : '0');

  /// 用户填的常用词纠正表原文（格式见 [parseWordTable]）。
  String get wordsText => _s.getString(_wordsKey) ?? '';
  Future<void> setWordsText(String text) => _s.setString(_wordsKey, text.trim());

  WordTable get table => parseWordTable(wordsText);
}
