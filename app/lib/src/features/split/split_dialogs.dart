import 'dart:async';

import 'package:feijian_core/feijian_core.dart';
import 'package:flutter/services.dart' show FilteringTextInputFormatter;
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../services/batch_watch.dart';
import '../../services/app_settings.dart';
import '../../widgets/failure_list.dart';
import '../../widgets/fj_widgets.dart';

/// 分割模块的对话框（5.0 统一样式，见 widgets/fj_dialog.dart）。

/// 设置对话框返回的选择。
class SplitDialogResult {
  const SplitDialogResult({
    this.minSeconds,
    this.maxSeconds,
    required this.randomSpeed,
    this.sensitivity = ShotSensitivity.medium,
  });

  final int? minSeconds;
  final int? maxSeconds;
  final bool randomSpeed;
  final ShotSensitivity sensitivity;
}

/// 设置里记住上次选的镜头检测灵敏度。
const String kShotSensitivityKey = 'split.shotSensitivity';

ShotSensitivity loadShotSensitivity() =>
    ShotSensitivity.values.asNameMap()[AppSettings.instance.getString(kShotSensitivityKey)] ?? ShotSensitivity.medium;

Future<SplitDialogResult?> showSplitDialog(BuildContext context, SplitMode mode) {
  return showFjDialog<SplitDialogResult>(context, builder: (context) => _SplitSettingsDialog(mode: mode));
}

class _SplitSettingsDialog extends StatefulWidget {
  const _SplitSettingsDialog({required this.mode});

  final SplitMode mode;

  @override
  State<_SplitSettingsDialog> createState() => _SplitSettingsDialogState();
}

class _SplitSettingsDialogState extends State<_SplitSettingsDialog> {
  final _min = TextEditingController();
  final _max = TextEditingController();
  bool _randomSpeed = false;
  ShotSensitivity _sensitivity = loadShotSensitivity();
  String? _error;

  bool get _isDuration => widget.mode == SplitMode.duration;

  @override
  void dispose() {
    _min.dispose();
    _max.dispose();
    super.dispose();
  }

  /// 校验规则与 4.0 相同。
  void _submit() {
    int? min;
    int? max;
    if (_isDuration) {
      if (_min.text.isEmpty || _max.text.isEmpty) return setState(() => _error = '请输入最小和最大时长！');
      min = int.tryParse(_min.text);
      max = int.tryParse(_max.text);
      if (min == null || max == null) return setState(() => _error = '时长必须为整数！');
      if (min > max) return setState(() => _error = '最小时长不能大于最大时长！');
      if (min <= 0 || max <= 0) return setState(() => _error = '时长必须大于0！');
    }
    if (!_isDuration) unawaited(AppSettings.instance.setString(kShotSensitivityKey, _sensitivity.name));
    Navigator.pop(
      context,
      SplitDialogResult(minSeconds: min, maxSeconds: max, randomSpeed: _randomSpeed, sensitivity: _sensitivity),
    );
  }

  @override
  Widget build(BuildContext context) {
    return FjDialog(
      width: 460,
      onEnter: _submit,
      children: [
        FjDialogHeader(
          _isDuration ? '按时长分割' : '按镜头分割',
          icon: _isDuration ? Icons.timer_outlined : Icons.movie_filter_outlined,
          subtitle: _isDuration ? '在设定的时长区间内随机切分' : '自动检测镜头切换点进行切分',
        ),
        if (_isDuration) ...[
          const Text('分割时长区间（秒）', style: FjType.label),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: _NumberField(controller: _min, hint: '最短', autofocus: true, onSubmit: _submit),
              ),
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 10),
                child: Text('—', style: TextStyle(fontSize: 16, color: FjInk.caption)),
              ),
              Expanded(
                child: _NumberField(controller: _max, hint: '最长', onSubmit: _submit),
              ),
            ],
          ),
          const SizedBox(height: 16),
        ] else ...[
          const FjNote('快速运动不误切，闪光、叠化转场也能识别'),
          const SizedBox(height: 14),
        ],
        FjOptionGroup(
          children: [
            if (!_isDuration)
              FjOptionRow(
                icon: Icons.tune_rounded,
                title: '灵敏度',
                hint: '越高切得越细',
                trailing: FjSegmented<ShotSensitivity>(
                  values: ShotSensitivity.values,
                  labelOf: (v) => v.label,
                  value: _sensitivity,
                  onChanged: (v) => setState(() => _sensitivity = v),
                ),
              ),
            FjOptionRow(
              icon: Icons.speed_rounded,
              title: '随机变速',
              hint: _isDuration && !_randomSpeed ? '关闭时无损快切，不重新编码' : '速度在 0.95x ~ 1.05x 之间随机',
              trailing: FjToggle(value: _randomSpeed, onChanged: (v) => setState(() => _randomSpeed = v)),
            ),
          ],
        ),
        if (_error != null) ...[
          const SizedBox(height: 12),
          Text(_error!, style: const TextStyle(fontSize: 14, color: FjInk.danger)),
        ],
        FjDialogActions([FjAction.secondary('取消', () => Navigator.pop(context)), FjAction('开始分割', _submit)]),
      ],
    );
  }
}

enum ImportKind { folder, video }

/// 点击导入区时选择导入类型（4.0 的 browse_folder）。
Future<ImportKind?> showImportKindDialog(BuildContext context) {
  return showFjDialog<ImportKind>(
    context,
    builder: (context) => FjDialog(
      width: 420,
      children: [
        const FjDialogHeader('选择导入类型', icon: Icons.input_rounded),
        Row(
          children: [
            Expanded(
              child: FjChoiceCard(
                leading: Icons.folder_outlined,
                title: '文件夹',
                lines: const ['分割文件夹里的所有视频'],
                onTap: () => Navigator.pop(context, ImportKind.folder),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: FjChoiceCard(
                leading: Icons.movie_outlined,
                title: '单个视频',
                lines: const ['只分割选中的视频'],
                onTap: () => Navigator.pop(context, ImportKind.video),
              ),
            ),
          ],
        ),
        FjDialogActions([FjAction.secondary('取消', () => Navigator.pop(context))]),
      ],
    ),
  );
}

/// 完成提示（4.0 的“✓ 处理完成”）。返回 true 表示点了“打开文件夹”。
///
/// 标题按结果区分：全部成功“处理完成”；有失败或取消“部分完成”；一个都没成功“分割失败”（不提供打开文件夹）。
/// 编码一行按每段实际用的方式统计：快切失败改为重新编码、硬件编码失败改用 CPU 的都如实列出。
Future<bool> showSplitDoneDialog(
  BuildContext context, {
  required int clips,
  required int failed,
  required String folder,
  required H264Encoder encoder,
  int cancelled = 0,
  int losslessClips = 0,
  int cpuFallbackClips = 0,
  List<String> notes = const [],
  List<BatchError> errors = const [],
}) async {
  final allOk = failed == 0 && cancelled == 0;
  final encoded = clips - losslessClips;
  final normalEncoded = encoded - cpuFallbackClips;
  final encoderText = [
    if (losslessClips > 0) losslessClips >= clips ? '无损快切，画质与原片相同' : '$losslessClips 段无损快切',
    if (normalEncoded > 0)
      losslessClips > 0 || cpuFallbackClips > 0
          ? '$normalEncoded 段用 ${encoder.label}'
          : '${encoder.label}（${encoder.ffmpegName}）',
    if (cpuFallbackClips > 0) '$cpuFallbackClips 段硬件编码失败，改用 CPU',
  ].join('；');
  const maxNotes = 4;
  final ok = await showFjDialog<bool>(
    context,
    builder: (context) => FjDialog(
      width: 420,
      onEnter: () => Navigator.pop(context, clips > 0),
      children: [
        FjDialogHeader(
          clips == 0 ? '分割失败' : (allOk ? '处理完成' : '部分完成'),
          tone: clips == 0 ? FjTone.error : (allOk && notes.isEmpty ? FjTone.success : FjTone.warning),
          subtitle: '共 $clips 个片段',
        ),
        FjOptionGroup(
          children: [
            if (clips > 0) FjInfoRow(icon: Icons.folder_open_outlined, label: '保存位置', value: p.basename(folder)),
            if (clips > 0) FjInfoRow(icon: Icons.memory_rounded, label: '编码', value: encoderText),
            if (failed > 0) FailureList(count: '$failed 个片段', errors: errors),
            if (cancelled > 0) FjInfoRow(icon: Icons.stop_circle_outlined, label: '已取消', value: '$cancelled 个片段'),
            for (final note in notes.take(maxNotes))
              FjInfoRow(icon: Icons.lightbulb_outline_rounded, label: '提示', value: note),
            if (notes.length > maxNotes)
              FjInfoRow(icon: Icons.lightbulb_outline_rounded, label: '', value: '还有 ${notes.length - maxNotes} 条类似提示'),
          ],
        ),
        FjDialogActions([
          if (clips > 0) ...[
            FjAction.secondary('好的', () => Navigator.pop(context)),
            FjAction('打开文件夹', () => Navigator.pop(context, true)),
          ] else
            FjAction('好的', () => Navigator.pop(context)),
        ]),
      ],
    ),
  );
  return ok ?? false;
}

class _NumberField extends StatelessWidget {
  const _NumberField({required this.controller, required this.hint, this.autofocus = false, this.onSubmit});

  final TextEditingController controller;
  final String hint;
  final bool autofocus;
  final VoidCallback? onSubmit;

  @override
  Widget build(BuildContext context) => FjTextBox(
    controller: controller,
    height: 44,
    fontSize: 16,
    hintText: hint,
    autofocus: autofocus,
    textAlign: TextAlign.center,
    keyboardType: TextInputType.number,
    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
    onSubmitted: (_) => onSubmit?.call(),
  );
}
