import 'package:material_ui/material_ui.dart';

import '../../services/model_settings.dart';
import '../../services/proofread_settings.dart';
import '../../theme.dart';
import '../../widgets/fj_widgets.dart';
import '../../widgets/model_settings_dialog.dart';

/// 校对设置：常用词纠正表 + 识别完要不要 AI 校对。点“保存”才生效。
Future<void> showProofreadDialog(BuildContext context, ProofreadSettings settings, ModelSettings models) =>
    showFjDialog<void>(
      context,
      builder: (_) => _ProofreadDialog(settings: settings, models: models),
    );

class _ProofreadDialog extends StatefulWidget {
  const _ProofreadDialog({required this.settings, required this.models});

  final ProofreadSettings settings;
  final ModelSettings models;

  @override
  State<_ProofreadDialog> createState() => _ProofreadDialogState();
}

class _ProofreadDialogState extends State<_ProofreadDialog> {
  late final _words = TextEditingController(text: widget.settings.wordsText);
  final _wordsFocus = FocusNode();
  late bool _ai = widget.settings.aiEnabled;
  late ModelConfig? _model = widget.models.load();

  @override
  void initState() {
    super.initState();
    _wordsFocus.addListener(() => setState(() {}));
    // 模型后来被清掉了：开关跟着关上。
    if (_model == null) _ai = false;
  }

  @override
  void dispose() {
    _words.dispose();
    _wordsFocus.dispose();
    super.dispose();
  }

  Future<void> _pickModel() async {
    final config = await showModelSettingsDialog(context, widget.models);
    if (config != null && mounted) setState(() => _model = config);
  }

  Future<void> _toggleAi(bool on) async {
    // 还没有模型：先去设置，设置好了才打开。
    if (on && _model == null) {
      await _pickModel();
      if (_model == null || !mounted) return;
    }
    setState(() => _ai = on);
  }

  Future<void> _save() async {
    await widget.settings.setWordsText(_words.text);
    await widget.settings.setAiEnabled(_ai && _model != null);
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final focused = _wordsFocus.hasFocus;
    return FjDialog(
      width: 440,
      children: [
        const FjDialogHeader('校对', subtitle: '识别完自动改错字，改了哪些会列在“校对记录”里', icon: Icons.spellcheck_rounded),
        const Text('常用词纠正', style: FjType.label),
        const SizedBox(height: 3),
        const Text('总是识别错的词记在这里，一行一条：识别错的写法=对的写法', style: FjType.caption),
        const SizedBox(height: 8),
        GestureDetector(
          onTap: _wordsFocus.requestFocus,
          child: Container(
            height: 108,
            padding: const EdgeInsets.fromLTRB(12, 9, 6, 9),
            decoration: BoxDecoration(
              color: focused ? Colors.white : FjInk.fill,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: focused ? FjColors.purple : FjInk.line),
            ),
            child: TextField(
              key: const ValueKey('proofread-words'),
              controller: _words,
              focusNode: _wordsFocus,
              maxLines: null,
              expands: true,
              textAlignVertical: TextAlignVertical.top,
              style: const TextStyle(fontSize: 14.5, height: 1.5, color: FjInk.title),
              cursorColor: FjColors.purple,
              decoration: const InputDecoration.collapsed(
                hintText: '分剪、飞剪=非剪\n辉哥=非哥',
                hintStyle: TextStyle(fontSize: 14.5, height: 1.5, color: Color(0xFFB4B9C2)),
              ),
            ),
          ),
        ),
        const SizedBox(height: 16),
        FjOptionGroup(
          children: [
            FjOptionRow(
              icon: Icons.auto_awesome_outlined,
              title: 'AI 校对',
              hint: '只发送字幕文字，不发送声音和画面',
              trailing: FjToggle(value: _ai, onChanged: _toggleAi),
            ),
            FjOptionRow(
              icon: Icons.memory_rounded,
              title: 'AI 模型',
              hint: _model?.label ?? '还没有设置',
              trailing: _LinkButton(label: _model == null ? '去设置' : '更换', onTap: _pickModel),
            ),
          ],
        ),
        FjDialogActions([
          FjAction.secondary('取消', () => Navigator.pop(context), enterKey: false),
          FjAction('保存', _save),
        ]),
      ],
    );
  }
}

/// 选项行右边的小按钮（白底细边）。
class _LinkButton extends StatelessWidget {
  const _LinkButton({required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: onTap,
          onPanStart: (_) {},
          child: Container(
            height: 30,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: FjInk.line),
            ),
            child: Text(
              label,
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: FjInk.title),
            ),
          ),
        ),
      ),
    );
  }
}
