import 'dart:convert';

import 'package:feijian_online/feijian_online.dart';

import 'app_settings.dart';
import 'secret_store.dart';

/// 用户可以选的模型来源：自带 key 的接口，或本机已登录的命令行助手（走自己的订阅）。
enum ModelProvider {
  deepseek(
    'deepseek',
    'DeepSeek',
    short: 'DeepSeek',
    baseUrl: 'https://api.deepseek.com',
    model: 'deepseek-chat',
    keyUrl: 'https://platform.deepseek.com/api_keys',
  ),
  doubao(
    'doubao',
    '豆包（火山方舟）',
    short: '豆包',
    baseUrl: 'https://ark.cn-beijing.volces.com/api/v3',
    model: '',
    keyUrl: 'https://console.volcengine.com/ark',
    modelHint: '方舟里的模型 ID 或接入点 ID（ep-…）',
  ),
  custom('custom', '其他（OpenAI 兼容接口）', short: '其他接口', baseUrl: '', model: ''),
  codex('codex', 'ChatGPT（Codex）', short: 'ChatGPT', cli: CliAgentKind.codex),
  claude('claude', 'Claude（Claude Code）', short: 'Claude', cli: CliAgentKind.claude),
  gemini('gemini', 'Gemini', short: 'Gemini', cli: CliAgentKind.gemini);

  const ModelProvider(
    this.id,
    this.label, {
    required this.short,
    this.baseUrl = '',
    this.model = '',
    this.keyUrl,
    this.modelHint,
    this.cli,
  });

  final String id;
  final String label;

  /// 短名字（窄按钮上用，完整名字放在悬停提示里）。
  final String short;

  /// 默认接口地址和模型名。
  final String baseUrl;
  final String model;

  /// 申请 key 的网页。
  final String? keyUrl;
  final String? modelHint;

  /// 本机命令行助手；为 null 表示走接口、需要 key。
  final CliAgentKind? cli;

  bool get usesKey => cli == null;

  static ModelProvider? byId(String? id) => values.where((p) => p.id == id).firstOrNull;
}

/// 当前选用的模型（key 另存，见 [SecretStore]）。
class ModelConfig {
  const ModelConfig({required this.provider, this.baseUrl = '', this.model = ''});

  final ModelProvider provider;
  final String baseUrl;
  final String model;

  String get effectiveBaseUrl => baseUrl.trim().isEmpty ? provider.baseUrl : baseUrl.trim();
  String get effectiveModel => model.trim().isEmpty ? provider.model : model.trim();

  /// 界面上显示的简短名字。
  String get label =>
      provider.usesKey && effectiveModel.isNotEmpty ? '${provider.label} · $effectiveModel' : provider.label;

  Map<String, String> toJson() => {'provider': provider.id, 'baseUrl': baseUrl, 'model': model};

  static ModelConfig? fromJson(Object? json) {
    if (json is! Map) return null;
    final provider = ModelProvider.byId(json['provider'] as String?);
    if (provider == null) return null;
    return ModelConfig(
      provider: provider,
      baseUrl: json['baseUrl'] as String? ?? '',
      model: json['model'] as String? ?? '',
    );
  }
}

/// 读写模型设置，并按设置创建 [LlmClient]。
class ModelSettings {
  ModelSettings({AppSettings? settings, SecretStore? secrets})
    : _settings = settings ?? AppSettings.instance,
      _secrets = secrets ?? SecretStore.instance;

  final AppSettings _settings;
  final SecretStore _secrets;

  static const _key = 'model';

  ModelConfig? load() {
    final raw = _settings.getString(_key);
    if (raw == null) return null;
    try {
      return ModelConfig.fromJson(jsonDecode(raw));
    } catch (_) {
      return null;
    }
  }

  /// 每家的 key 分开存，切换来源不会丢掉另一家的 key。
  Future<String?> readKey(ModelProvider provider) => _secrets.read(provider.id);

  /// [apiKey] 为 null 时保留原来的 key；空字符串表示删除。
  Future<void> save(ModelConfig config, {String? apiKey}) async {
    if (apiKey != null && config.provider.usesKey) {
      if (apiKey.trim().isEmpty) {
        await _secrets.delete(config.provider.id);
      } else {
        await _secrets.write(config.provider.id, apiKey.trim());
      }
    }
    await _settings.setString(_key, jsonEncode(config.toJson()));
  }

  /// 按设置创建模型；没配置、缺 key、本机找不到命令时抛出 [LlmException]。
  Future<LlmClient> createClient([ModelConfig? config]) async {
    final c = config ?? load();
    if (c == null) throw LlmException('还没有设置 AI 模型');
    return clientFor(c, apiKey: c.provider.usesKey ? await readKey(c.provider) : null);
  }

  /// 保存前检查（不联网）：缺 key、缺模型名、地址不对、本机没装时返回要提示的话；没问题返回 null。
  /// [cliFound] 为本机命令的查找结果（还没查完时传 null，不拦）。
  static String? validate(ModelConfig c, {required bool hasKey, bool? cliFound}) {
    final cli = c.provider.cli;
    if (cli != null) return cliFound == false ? '这台电脑上没找到 ${cli.label}，装好并在终端里登录一次再选它' : null;
    if (!hasKey) return '先填 ${c.provider == ModelProvider.custom ? '' : c.provider.label} 的 API key';
    if (c.effectiveBaseUrl.isEmpty) return '先填接口地址';
    final urlProblem = checkBaseUrl(c.effectiveBaseUrl);
    if (urlProblem != null) return urlProblem;
    if (c.effectiveModel.isEmpty) return c.provider == ModelProvider.doubao ? '先填方舟里的模型 ID' : '先填模型名';
    return null;
  }

  /// 接口地址要是 https（key 和文案不能明文传）；本机的 http://localhost 例外。
  static String? checkBaseUrl(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) return '接口地址不对，应该像 https://api.example.com/v1';
    final local = uri.host == 'localhost' || uri.host == '127.0.0.1' || uri.host == '::1';
    if (uri.scheme == 'https' || (uri.scheme == 'http' && local)) return null;
    return '接口地址要用 https://（http 会把 key 和文案明文传出去）';
  }

  static Future<LlmClient> clientFor(ModelConfig c, {String? apiKey}) async {
    final cli = c.provider.cli;
    if (cli != null) {
      final exe = await CliAgentClient.locate(cli);
      if (exe == null) throw LlmException('这台电脑上没找到 ${cli.label}，请先安装并登录');
      return CliAgentClient(cli, exe);
    }
    if (apiKey == null || apiKey.trim().isEmpty) throw LlmException('还没有填 ${c.provider.label} 的 key');
    if (c.effectiveBaseUrl.isEmpty) throw LlmException('还没有填接口地址');
    if (checkBaseUrl(c.effectiveBaseUrl) case final problem?) throw LlmException(problem);
    if (c.effectiveModel.isEmpty) throw LlmException('还没有填模型名');
    return OpenAiCompatibleClient(
      baseUrl: c.effectiveBaseUrl,
      apiKey: apiKey.trim(),
      model: c.effectiveModel,
      providerName: c.provider == ModelProvider.custom ? '模型接口' : c.provider.label,
    );
  }
}
