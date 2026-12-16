import 'dart:async';
import 'dart:io';

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_online/feijian_online.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/cli_probe.dart';
import '../services/model_settings.dart';
import '../theme.dart';
import 'fj_dialog.dart';
import 'fj_widgets.dart' show showErrorDialog, showInfoDialog;
import 'progress_overlay.dart' show showConfirmDialog;
import 'focus_tap.dart';

/// 用订阅要过的几步：找本机的命令 → 没装去装 → 没登录去登录 → 可以用。
enum _Step { searching, install, login, ready }

/// “AI 模型”设置，只分两种用法：
/// * 用订阅：本机已登录的 Codex（ChatGPT 订阅）、Claude Code（Claude 订阅）或 Gemini（Google 账号），不用 key；
/// * 用 API key：DeepSeek、豆包，或其他兼容 OpenAI 格式的服务，按用量付费。
/// 两种用法的内容区高度固定，切换时对话框不跳。保存后返回新的设置；取消返回 null。
///
/// [testOnOpen] 为 true 时一打开就测一次当前设置（用时出了错、带用户回来查原因）。
Future<ModelConfig?> showModelSettingsDialog(BuildContext context, ModelSettings settings, {bool testOnOpen = false}) =>
    showFjDialog<ModelConfig>(
      context,
      builder: (_) => _ModelSettingsDialog(settings: settings, testOnOpen: testOnOpen),
    );

/// 报错里说了要重新登录（命令行助手没登录、订阅用不了，见 `CliAgentClient.cliProblem`）。
bool aiErrorNeedsLogin(String message) => message.contains('重新登录') || message.contains('账号登录');

/// 用 AI 时出了错：平常就是一个报错框；原因是没登录或订阅用不了时，多一个“去重新登录”，
/// 点了打开 AI 模型设置并马上测一次，结果卡上就有登录按钮。改了设置返回新的设置。
Future<ModelConfig?> showAiErrorDialog(BuildContext context, String title, String message, ModelSettings models) async {
  if (!aiErrorNeedsLogin(message)) {
    await showErrorDialog(context, title, message);
    return null;
  }
  final go = await showConfirmDialog(
    context,
    title: title,
    body: message,
    confirm: '去重新登录',
    cancel: '先不管',
    danger: false,
  );
  if (!go || !context.mounted) return null;
  return showModelSettingsDialog(context, models, testOnOpen: true);
}

enum _Mode { subscription, apiKey }

const _subscriptionProviders = [ModelProvider.codex, ModelProvider.claude, ModelProvider.gemini];
const _keyProviders = [ModelProvider.deepseek, ModelProvider.doubao, ModelProvider.custom];

/// 每家的一句话说明（显示在输入框下面）。
String _providerNote(ModelProvider p) => switch (p) {
  ModelProvider.deepseek => '最省事：充几块钱就能用，校对一次通常只要几分钱。',
  ModelProvider.doubao => '模型填火山方舟里开通的模型 ID，或接入点 ID（ep- 开头）。',
  ModelProvider.custom => '兼容 OpenAI 格式的都行：通义千问、Kimi、智谱、OpenRouter 等。',
  ModelProvider.codex || ModelProvider.claude || ModelProvider.gemini => '',
};

/// 上方选项区和下方说明卡的固定高度：两种用法、三家服务切换时对话框大小完全不变。
const _controlsHeight = 140.0;
const _noteHeight = 60.0;

class _ModelSettingsDialog extends StatefulWidget {
  const _ModelSettingsDialog({required this.settings, this.testOnOpen = false});

  final ModelSettings settings;
  final bool testOnOpen;

  @override
  State<_ModelSettingsDialog> createState() => _ModelSettingsDialogState();
}

class _ModelSettingsDialogState extends State<_ModelSettingsDialog> with WidgetsBindingObserver {
  late final ModelConfig? _saved = widget.settings.load();
  late _Mode _mode = _saved == null || _saved.provider.usesKey ? _Mode.apiKey : _Mode.subscription;
  late ModelProvider _sub = _saved != null && !_saved.provider.usesKey ? _saved.provider : ModelProvider.codex;
  late ModelProvider _keyProvider = _saved != null && _saved.provider.usesKey
      ? _saved.provider
      : ModelProvider.deepseek;

  final _key = TextEditingController();
  final _model = TextEditingController();
  final _baseUrl = TextEditingController();

  /// 用户没改 key 时为 false，保存时保留原来的 key。
  bool _keyEdited = false;
  bool _hasSavedKey = false;
  bool _showKey = false;

  /// 本机命令的位置；还在找时不在表里，找不到为 null。
  final _cliPaths = <ModelProvider, String?>{};

  /// 找到的命令登录了没有；还在查时不在表里。
  final _logins = <ModelProvider, CliLogin>{};

  /// 已经帮用户打开过登录终端的那几家（说明文字换成“等你登录”）。
  final _loginOpened = <ModelProvider>{};

  /// 点了“保存”但还有一步没做完：把那一步标出来。
  bool _nudge = false;

  /// 上一次测试失败是因为没登录 / 订阅用不了：结果卡上给“重新登录”。
  bool _testNeedsLogin = false;

  /// 有没做完的步骤时，每隔几秒重新看一眼：用户装好、登录好之后不用回来点什么，这里自己往下走。
  Timer? _watch;
  bool _checking = false;

  bool _testing = false;
  String? _testResult;
  bool _testOk = false;
  DateTime? _testStarted;
  Duration? _testTook;
  LlmCancelToken? _testCancel;
  Timer? _ticker;

  /// 第一次打开、没设置过时，本机有 Codex / Claude Code 就默认选“用订阅”。
  bool _autoPickMode = false;

  @override
  void initState() {
    super.initState();
    _autoPickMode = _saved == null;
    _loadKeyProvider(_keyProvider);
    for (final c in [_key, _model, _baseUrl]) {
      c.addListener(_onEdited);
    }
    WidgetsBinding.instance.addObserver(this);
    unawaited(_locateAll());
    _watch = Timer.periodic(const Duration(seconds: 4), (_) {
      if (_mode == _Mode.subscription && _stepOf(_sub) != _Step.ready && !_testing) unawaited(_recheck());
    });
  }

  /// 从浏览器、终端回到非剪：马上重新看一眼装好、登录好了没有。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_recheck());
  }

  Future<void> _probe(ModelProvider p) async {
    final probe = CliProbe.instance;
    final path = await probe.locate(p.cli!);
    final login = path == null ? null : await probe.loginState(p.cli!, path);
    if (!mounted) return;
    if (_cliPaths.containsKey(p) && _cliPaths[p] == path && _logins[p] == login) return;
    setState(() {
      _cliPaths[p] = path;
      if (login == null) {
        _logins.remove(p);
      } else {
        _logins[p] = login;
      }
      // 这一家往前走了一步：之前标出来的提醒不用再挂着。
      if (p == _sub) _nudge = false;
      if (_stepOf(p) == _Step.ready) _loginOpened.remove(p);
    });
  }

  Future<void> _recheck() async {
    if (_checking) return;
    _checking = true;
    try {
      await Future.wait(_subscriptionProviders.map(_probe));
    } finally {
      _checking = false;
    }
  }

  _Step _stepOf(ModelProvider p) {
    if (!_cliPaths.containsKey(p)) return _Step.searching;
    if (_cliPaths[p] == null) return _Step.install;
    return switch (_logins[p]) {
      null => _Step.searching,
      CliLogin.loggedOut => _Step.login,
      CliLogin.loggedIn || CliLogin.unknown => _Step.ready,
    };
  }

  Future<void> _openInstall() async {
    if (!await CliProbe.instance.openInstallGuide(_sub.cli!) && mounted) {
      await showInfoDialog(context, '没能打开浏览器', '请手动打开这个地址：\n${CliSetup.installUrl(_sub.cli!)}', error: true);
    }
  }

  Future<void> _openLogin() async {
    final p = _sub, path = _cliPaths[p];
    if (path == null) return;
    final ok = await CliProbe.instance.openLogin(p.cli!, path);
    if (!mounted) return;
    if (!ok) {
      await showInfoDialog(
        context,
        '没能打开终端',
        '请自己打开“终端”，粘贴下面这一行并回车，按提示登录：\n\n${CliSetup.loginCommandLine(p.cli!, path, windows: Platform.isWindows)}',
        error: true,
      );
      return;
    }
    setState(() {
      _loginOpened.add(p);
      _nudge = false;
      // 登录过了：上一次“没登录”的测试结果不用再挂着。
      _clearTest();
    });
  }

  /// 三家一起找；都找完后（不是谁先回来就用谁）按 ChatGPT → Claude → Gemini 的顺序挑默认的那家：
  /// 先挑已经能用的，没有再挑装了还没登录的。
  Future<void> _locateAll() async {
    await _recheck();
    // 带着问题回来的：选的那家能测就马上测一次，结果（和“重新登录”）直接摆出来。
    if (mounted && widget.testOnOpen && _saved != null && !_testing && _testResult == null) {
      if (_mode == _Mode.apiKey || _stepOf(_sub) == _Step.ready) unawaited(_test());
    }
    if (!mounted || !_autoPickMode) return;
    final found =
        _subscriptionProviders.where((p) => _stepOf(p) == _Step.ready).firstOrNull ??
        _subscriptionProviders.where((p) => _cliPaths[p] != null).firstOrNull;
    setState(() {
      _autoPickMode = false;
      if (found != null) {
        _mode = _Mode.subscription;
        _sub = found;
      }
    });
  }

  /// 改了 key、模型名、接口地址：之前的测试结果不算数了；也不再自动切换用法。
  void _onEdited() {
    if (_loading) return;
    _autoPickMode = false;
    if (_testResult != null || _testing) setState(_clearTest);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _watch?.cancel();
    _ticker?.cancel();
    _testCancel?.cancel();
    _key.dispose();
    _model.dispose();
    _baseUrl.dispose();
    super.dispose();
  }

  ModelProvider get _provider => _mode == _Mode.subscription ? _sub : _keyProvider;

  /// 每家没保存的草稿（key、模型名、地址），切走再切回来还在。
  final _drafts = <ModelProvider, ({String key, String model, String baseUrl, bool keyEdited})>{};
  bool _loading = false;

  Future<void> _loadKeyProvider(ModelProvider provider) async {
    final same = _saved?.provider == provider;
    if (_keyProvider != provider || _drafts.isNotEmpty) {
      _drafts[_keyProvider] = (key: _key.text, model: _model.text, baseUrl: _baseUrl.text, keyEdited: _keyEdited);
    }
    final draft = _drafts[provider];
    _loading = true;
    setState(() {
      _keyProvider = provider;
      _clearTest();
      _keyEdited = draft?.keyEdited ?? false;
      _hasSavedKey = false;
      _key.text = draft?.key ?? '';
      _model.text = draft?.model ?? (same ? _saved!.model : '');
      _baseUrl.text = draft?.baseUrl ?? (same ? _saved!.baseUrl : '');
    });
    _loading = false;
    final key = await widget.settings.readKey(provider);
    if (!mounted || _keyProvider != provider) return;
    setState(() => _hasSavedKey = key != null && key.isNotEmpty);
  }

  ModelConfig get _config => _provider.usesKey
      ? ModelConfig(provider: _provider, baseUrl: _baseUrl.text, model: _model.text)
      : ModelConfig(provider: _provider);

  /// 给用户看的名字，例如“ChatGPT（Codex）”“DeepSeek”。
  String get _providerName => _provider == ModelProvider.custom ? '模型接口' : _provider.label;

  Future<void> _test() async {
    final cancel = _testCancel = LlmCancelToken();
    setState(() {
      _testing = true;
      _testResult = null;
      _testStarted = DateTime.now();
    });
    _ticker = Timer.periodic(const Duration(milliseconds: 200), (_) {
      if (mounted) setState(() {});
    });
    String? result;
    var ok = false;
    var needsLogin = false;
    try {
      final key = _provider.usesKey ? (_keyEdited ? _key.text : await widget.settings.readKey(_provider)) : null;
      final client = await ModelSettings.clientFor(_config, apiKey: key);
      final answer = await client.chat(const [LlmMessage('user', '这是一次连接测试，请只回复两个字：收到')], cancel: cancel);
      ok = true;
      final first = answer.trim().split('\n').first;
      result = first.length > 40 ? '${first.substring(0, 40)}…' : first;
    } on LlmCancelled {
      result = null;
    } on LlmException catch (e) {
      result = e.message;
      needsLogin = e.needsLogin;
    } catch (e) {
      result = '$e';
    }
    // 已经停掉或换了选项（可能又开始了新的测试）：这次的结果不要了。
    if (!mounted || cancel.isCancelled || !identical(cancel, _testCancel)) return;
    _ticker?.cancel();
    _ticker = null;
    setState(() {
      _testing = false;
      _testOk = ok;
      _testNeedsLogin = needsLogin && !_provider.usesKey;
      _testResult = result;
      _testTook = DateTime.now().difference(_testStarted!);
    });
  }

  /// 换了选项：停掉进行中的测试，清掉上一次的结果（在 setState 里调用）。
  void _clearTest() {
    _testCancel?.cancel();
    _ticker?.cancel();
    _ticker = null;
    _testing = false;
    _testResult = null;
  }

  void _stopTest() {
    _testCancel?.cancel();
    _ticker?.cancel();
    _ticker = null;
    setState(() => _testing = false);
  }

  Future<void> _save() async {
    // 订阅还差一步（没装、没登录）：不报错，把那一步标出来。
    if (_mode == _Mode.subscription && (_stepOf(_sub) == _Step.install || _stepOf(_sub) == _Step.login)) {
      setState(() {
        _clearTest();
        _nudge = true;
      });
      return;
    }
    final hasKey = !_provider.usesKey || (_keyEdited ? _key.text.trim().isNotEmpty : _hasSavedKey);
    final problem = ModelSettings.validate(
      _config,
      hasKey: hasKey,
      cliFound: _provider.cli == null || !_cliPaths.containsKey(_provider) ? null : _cliPaths[_provider] != null,
    );
    if (problem != null) {
      setState(() {
        _testOk = false;
        _testResult = problem;
        _testTook = null;
      });
      return;
    }
    try {
      await widget.settings.save(_config, apiKey: _provider.usesKey && _keyEdited ? _key.text : null);
    } catch (e) {
      setState(() {
        _testOk = false;
        _testResult = '保存失败：$e';
      });
      return;
    }
    if (mounted) Navigator.pop(context, _config);
  }

  /// 底部的说明区：平时是当前选项的说明；测试时换成带动画的状态卡（等待 → 成功 / 失败）。
  Widget _note(String text) {
    final Widget child;
    final step = _mode == _Mode.subscription ? _stepOf(_sub) : _Step.ready;
    if (!_testing && _testResult == null && (step == _Step.install || step == _Step.login)) {
      final cli = _sub.cli!;
      final install = step == _Step.install;
      final waiting = !install && _loginOpened.contains(_sub);
      final color = _nudge ? FjInk.warning : FjColors.purple;
      child = _StatusCard(
        key: ValueKey('step-$_sub-$step-$waiting-$_nudge'),
        color: color,
        leading: Container(
          width: 20,
          height: 20,
          alignment: Alignment.center,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          child: Text(
            install ? '1' : '2',
            style: const TextStyle(fontSize: 13, height: 1, fontWeight: FontWeight.w700, color: Colors.white),
          ),
        ),
        title: install
            ? '${_nudge ? '先' : '第 1 步 · '}安装 ${cli.label}'
            : '${_nudge ? '先' : '第 2 步 · '}登录你的 ${CliSetup.accountName(cli)} 账号',
        subtitle: install
            ? '照着说明装好，这里会自动进入下一步'
            : waiting
            ? '等你在浏览器里登录，好了这里自动打勾'
            : '会打开终端和浏览器，登录好这里自动打勾',
        action: install ? '安装说明' : (waiting ? '重新打开' : '去登录'),
        onAction: install ? _openInstall : _openLogin,
      );
    } else if (_testing) {
      final secs = DateTime.now().difference(_testStarted!).inMilliseconds / 1000;
      child = _StatusCard(
        key: const ValueKey('testing'),
        color: FjColors.purple,
        leading: const SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(strokeWidth: 2.2, color: FjColors.purple),
        ),
        title: '正在连接 $_providerName${'.' * (1 + (secs * 2).floor() % 3)}',
        trailing: '${secs.toStringAsFixed(0)} 秒',
        subtitle: _provider.usesKey ? '发一句“收到”，看它能不能回' : '订阅方式要先启动本机程序，一般十几秒',
      );
    } else if (_testResult != null) {
      final took = _testTook == null ? '' : '${(_testTook!.inMilliseconds / 1000).toStringAsFixed(1)} 秒';
      child = _StatusCard(
        key: ValueKey('result-$_testOk-$_testResult'),
        color: _testOk ? FjInk.success : FjInk.danger,
        leading: TweenAnimationBuilder<double>(
          tween: Tween(begin: 0.4, end: 1),
          duration: const Duration(milliseconds: 420),
          curve: Curves.elasticOut,
          builder: (context, v, child) => Transform.scale(scale: v, child: child),
          child: Icon(
            _testOk ? Icons.check_circle_rounded : Icons.error_rounded,
            size: 20,
            color: _testOk ? FjInk.success : FjInk.danger,
          ),
        ),
        title: _testOk ? '连接成功，可以用了' : (_testTook == null ? '还不能保存' : '没连上'),
        onTap: _testOk ? null : () => showInfoDialog(context, '原因', _testResult!, error: true),
        trailing: !_testOk && _testNeedsLogin ? '' : took,
        action: !_testOk && _testNeedsLogin ? '重新登录' : null,
        onAction: !_testOk && _testNeedsLogin ? _openLogin : null,
        subtitle: _testOk ? '它回复：$_testResult' : _testResult!,
      );
    } else {
      child = _StatusCard(
        key: ValueKey('note-$text'),
        color: FjInk.caption,
        quiet: true,
        leading: const Icon(Icons.info_outline_rounded, size: 18, color: FjInk.caption),
        title: '',
        subtitle: text,
      );
    }
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 220),
      switchInCurve: Curves.easeOutCubic,
      transitionBuilder: (child, a) => FadeTransition(
        opacity: a,
        child: SlideTransition(
          position: Tween(begin: const Offset(0, 0.15), end: Offset.zero).animate(a),
          child: child,
        ),
      ),
      layoutBuilder: (current, previous) => Stack(fit: StackFit.expand, children: [...previous, ?current]),
      child: child,
    );
  }

  Widget _subscriptionBody() {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (i, p) in _subscriptionProviders.indexed) ...[
          if (i > 0) const SizedBox(width: 8),
          Expanded(
            child: FjChoiceCard(
              leading: switch (p) {
                ModelProvider.codex => Icons.terminal_rounded,
                ModelProvider.gemini => Icons.diamond_outlined,
                _ => Icons.auto_awesome_outlined,
              },
              // 标题写用户买的订阅，下面写本机用来调用它的工具和它能做什么。
              title: switch (p) {
                ModelProvider.codex => 'ChatGPT',
                ModelProvider.gemini => 'Gemini',
                _ => 'Claude',
              },
              lines: [
                switch (p) {
                  ModelProvider.codex => '用 Codex',
                  ModelProvider.gemini => '用 Gemini CLI',
                  _ => '用 Claude Code',
                },
                '不用填 key',
              ],
              footnote: switch (_stepOf(p)) {
                _Step.searching => '正在查找…',
                _Step.install => '还没安装',
                _Step.login => '还没登录',
                _Step.ready => _logins[p] == CliLogin.loggedIn ? '✓ 可以用' : '✓ 已安装',
              },
              selected: _sub == p,
              onTap: () => setState(() {
                _sub = p;
                _autoPickMode = false;
                _nudge = false;
                _clearTest();
              }),
            ),
          ),
        ],
      ],
    );
  }

  Widget _keyBody() {
    final p = _keyProvider;
    final custom = p == ModelProvider.custom;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            FjSlidingSegmented<ModelProvider>(
              values: _keyProviders,
              segmentWidth: 86,
              height: 34,
              labelOf: (v) => switch (v) {
                ModelProvider.doubao => '豆包',
                ModelProvider.custom => '其他',
                _ => v.label,
              },
              value: p,
              onChanged: _loadKeyProvider,
            ),
            const Spacer(),
            if (p.keyUrl != null)
              MouseRegion(
                cursor: SystemMouseCursors.click,
                child: GestureDetector(
                  onTap: () => launchUrl(Uri.parse(p.keyUrl!)),
                  child: const Text('去申请 key', style: TextStyle(fontSize: 13.5, color: FjColors.purple)),
                ),
              ),
          ],
        ),
        const SizedBox(height: 12),
        DialogTextField(
          controller: _key,
          hint: _hasSavedKey ? 'API key 已保存（不改就留空）' : (Platform.isMacOS ? '粘贴 API key（存进系统钥匙串）' : '粘贴 API key'),
          obscure: !_showKey,
          onChanged: (_) => setState(() {
            _keyEdited = true;
            _clearTest();
          }),
          suffix: IconButton(
            tooltip: _showKey ? '隐藏' : '显示',
            iconSize: 18,
            icon: Icon(_showKey ? Icons.visibility_off_outlined : Icons.visibility_outlined, color: FjInk.caption),
            onPressed: () => setState(() => _showKey = !_showKey),
          ),
        ),
        const SizedBox(height: 10),
        // 地址和模型名放同一行：三家高度一样，切换时不跳。
        Row(
          children: [
            if (custom) ...[
              Expanded(
                flex: 3,
                child: DialogTextField(controller: _baseUrl, hint: '接口地址，例如 https://…/v1'),
              ),
              const SizedBox(width: 8),
            ],
            Expanded(
              flex: 2,
              child: DialogTextField(
                controller: _model,
                hint: p.model.isNotEmpty ? '模型（默认 ${p.model}）' : (custom ? '模型名' : '模型 ID'),
              ),
            ),
          ],
        ),
      ],
    );
  }

  String get _noteText {
    if (_mode == _Mode.apiKey) return _providerNote(_keyProvider);
    if (_stepOf(_sub) == _Step.ready && _logins[_sub] == CliLogin.unknown) {
      return '不用 key，用你账号里的额度。第一次用先点“测试连接”，没登录的话会带你去登录。';
    }
    return '不用 key，用你订阅或账号里的额度；只回答文字、不改文件，一次约 1～3 分钟。';
  }

  @override
  Widget build(BuildContext context) {
    return FjDialog(
      width: 470,
      children: [
        const FjDialogHeader('AI 模型', subtitle: '字幕校对、整理起名要用一个 AI，选一种你手上有的', icon: Icons.auto_awesome_outlined),
        // 两种用法平分整行，白色滑块滑过去；下面的内容淡入并朝切换方向轻移。
        FjSlidingSegmented<_Mode>(
          values: _Mode.values,
          labelOf: (m) => m == _Mode.subscription ? '用我的订阅' : '用 API key',
          iconOf: (m) => m == _Mode.subscription ? Icons.workspace_premium_outlined : Icons.key_rounded,
          value: _mode,
          height: 40,
          onChanged: (m) {
            if (m == _mode) return;
            setState(() {
              _mode = m;
              _autoPickMode = false;
              _clearTest();
            });
          },
        ),
        const SizedBox(height: 16),
        // 选项区固定高度：两种用法切换时对话框大小不变；新内容朝切换方向滑进来。
        SizedBox(
          height: _controlsHeight,
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 260),
            switchInCurve: Curves.easeOutCubic,
            switchOutCurve: Curves.easeInCubic,
            transitionBuilder: (child, animation) {
              final fromRight = child.key == const ValueKey(_Mode.apiKey);
              return FadeTransition(
                opacity: animation,
                child: SlideTransition(
                  position: Tween(begin: Offset(fromRight ? 0.06 : -0.06, 0), end: Offset.zero).animate(animation),
                  child: child,
                ),
              );
            },
            layoutBuilder: (current, previous) => Stack(fit: StackFit.expand, children: [...previous, ?current]),
            child: KeyedSubtree(
              key: ValueKey(_mode),
              child: _mode == _Mode.subscription ? _subscriptionBody() : _keyBody(),
            ),
          ),
        ),
        const SizedBox(height: 12),
        // 说明卡：平时是说明，测试时变成状态，同一个位置、同样大小，紧挨着下面的按钮。
        SizedBox(height: _noteHeight, child: _note(_noteText)),
        FjDialogActions(top: 20, [
          FjAction.secondary(_testing ? '停止测试' : '测试连接', _testing ? _stopTest : _test, enterKey: false),
          FjAction.secondary('取消', () => Navigator.pop(context), enterKey: false),
          FjAction('保存', _testing ? null : _save),
        ]),
      ],
    );
  }
}

/// 测试连接的状态卡：浅色底 + 左侧图标 + 标题、用时、说明。
class _StatusCard extends StatelessWidget {
  const _StatusCard({
    super.key,
    required this.color,
    required this.leading,
    required this.title,
    required this.subtitle,
    this.trailing = '',
    this.quiet = false,
    this.onTap,
    this.action,
    this.onAction,
  });

  /// 右边的小按钮（这一步要做的事，例如“去登录”）。
  final String? action;
  final VoidCallback? onAction;

  /// 失败时点开看完整原因（卡片里最多两行）。
  final VoidCallback? onTap;

  final Color color;
  final Widget leading;
  final String title;
  final String subtitle;
  final String trailing;

  /// 平时的说明：灰底、没有标题。
  final bool quiet;

  @override
  Widget build(BuildContext context) {
    final card = Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
      decoration: BoxDecoration(
        color: quiet ? FjInk.fill : color.withValues(alpha: 0.07),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: quiet ? FjInk.line : color.withValues(alpha: 0.25)),
      ),
      child: Row(
        children: [
          leading,
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (title.isNotEmpty || trailing.isNotEmpty) ...[
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: color),
                        ),
                      ),
                      if (trailing.isNotEmpty)
                        Text(
                          trailing,
                          style: FjType.caption.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                        ),
                    ],
                  ),
                  const SizedBox(height: 2),
                ],
                Text(
                  subtitle,
                  maxLines: action == null ? 2 : 1,
                  overflow: TextOverflow.ellipsis,
                  style: FjType.caption.copyWith(color: quiet ? FjInk.body : null, height: 1.45),
                ),
              ],
            ),
          ),
          if (action != null) ...[
            const SizedBox(width: 10),
            FocusTap(
              onTap: onAction ?? () {},
              label: action,
              builder: (context, hover, focused) => AnimatedContainer(
                duration: const Duration(milliseconds: 120),
                height: 32,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: hover ? FjColors.purple.withValues(alpha: 0.88) : FjColors.purple,
                  borderRadius: BorderRadius.circular(8),
                  border: focused ? Border.all(color: Colors.white, width: 1.5) : null,
                ),
                child: Text(
                  action!,
                  style: const TextStyle(fontSize: 13.5, height: 1, fontWeight: FontWeight.w600, color: Colors.white),
                ),
              ),
            ),
          ],
        ],
      ),
    );
    if (onTap == null) return card;
    return Tooltip(
      message: '点开看完整原因，可以复制',
      child: FocusTap(onTap: onTap, label: '查看完整原因', builder: (context, hover, focused) => card),
    );
  }
}

/// 对话框里的输入框（单行或多行）。
class DialogTextField extends StatelessWidget {
  const DialogTextField({
    super.key,
    required this.controller,
    this.hint,
    this.obscure = false,
    this.onChanged,
    this.suffix,
    this.maxLines = 1,
  });

  final TextEditingController controller;
  final String? hint;
  final bool obscure;
  final ValueChanged<String>? onChanged;
  final Widget? suffix;
  final int maxLines;

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: controller,
      obscureText: obscure,
      onChanged: onChanged,
      maxLines: maxLines,
      minLines: maxLines > 1 ? 3 : 1,
      style: const TextStyle(fontSize: 14.5, color: FjInk.title, height: 1.5),
      cursorColor: FjColors.purple,
      decoration: InputDecoration(
        isDense: true,
        hintText: hint,
        hintStyle: const TextStyle(fontSize: 14, color: FjInk.caption),
        filled: true,
        fillColor: FjInk.fill,
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        suffixIcon: suffix,
        suffixIconConstraints: const BoxConstraints(minHeight: 32, minWidth: 36),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: FjInk.line),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: FjColors.purple, width: 1.2),
        ),
      ),
    );
  }
}
