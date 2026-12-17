import 'dart:io';

import 'package:feijian_core/feijian_core.dart';
import 'package:flutter/services.dart' show FilteringTextInputFormatter;
import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../services/desktop_paths.dart';
import '../../services/desktop_window.dart';
import '../../services/engine_service.dart';
import '../../theme.dart';
import '../../widgets/drop_square.dart';
import '../../widgets/failure_list.dart';
import '../../widgets/fj_widgets.dart';
import '../../widgets/toast.dart';
import '../convert/convert_output.dart';
import 'montage_controller.dart';

/// 混剪：布局与 4.0 相同——“素材目录”“导出目录”两个拖放方块，下方填单条时长并显示可合成数量，
/// 底部“合成参数”“开始混剪”两个按钮。
class MontagePage extends StatefulWidget {
  const MontagePage({super.key, required this.engine});

  final EngineService engine;

  @override
  State<MontagePage> createState() => MontagePageState();
}

class MontagePageState extends State<MontagePage> {
  late final MontageController _controller = MontageController(widget.engine, defaultExport: ConvertOutput.base)
    ..onBatchFinished = _onBatchFinished;
  final _target = TextEditingController();

  /// 集成测试用：桌面拖放无法模拟，直接操作控制器。
  @visibleForTesting
  MontageController get debugController => _controller;

  @override
  void dispose() {
    _controller.dispose();
    _target.dispose();
    super.dispose();
  }

  void _toast(String? message) {
    if (message != null && mounted) showToast(context, message);
  }

  Future<void> _setSource(String path) async {
    final problem = await _controller.setSource(path);
    if (problem == null || !mounted) return;
    final lines = problem.split('\n');
    if (lines.length == 1) return _toast(problem);
    // 哪几个视频读不出来、为什么、怎么办，有好几句：轻提示一闪就没了，还会盖住按钮，用对话框。
    await showInfoDialog(context, lines.first, lines.skip(1).join('\n\n'), tone: FjTone.warning);
  }

  Future<void> _pickSource() async {
    final uri = await FilePicker.pickDirectory(dialogTitle: '选择素材目录');
    if (uri != null && uri.isScheme('file')) await _setSource(uri.toFilePath());
  }

  Future<void> _pickExport() async {
    final uri = await FilePicker.pickDirectory(dialogTitle: '选择导出目录');
    if (uri != null && uri.isScheme('file')) await _setExport(uri.toFilePath());
  }

  /// 导出文件夹就是全软件共用的存放位置（5.44.0）：拖进来就换，做完一批也记着；拖桌面等于改回默认。
  Future<void> _setExport(String path) async {
    if (!FileSystemEntity.isDirectorySync(path)) return _toast('请拖入有效的文件夹！');
    await ConvertOutput.choose(path);
  }

  /// 拖放区上显示的导出文件夹：没选过、或选的找不到了时为 null（存桌面）。
  String? get _export => ConvertOutput.missing ? null : ConvertOutput.chosen;

  Future<void> _showParams() async {
    final c = _controller;
    final result = await showFjDialog<_Params>(
      context,
      builder: (context) => _ParamsDialog(
        initial: (mode: c.mode, pace: c.pace, skipWaste: c.skipWaste, fill: c.fill, order: c.order, mute: c.mute),
      ),
    );
    if (result == null) return;
    c
      ..setOrder(result.order)
      ..setMute(result.mute)
      ..setOptions(mode: result.mode, pace: result.pace, skipWaste: result.skipWaste, fill: result.fill);
  }

  Future<void> _start() async {
    final error = await _controller.start();
    if (!mounted) return;
    if (error != null) {
      // 长的说明（画面不够、怎么办）用对话框，一句话的用轻提示。
      if (error.length > 24) return showInfoDialog(context, '没法开始混剪', error, tone: FjTone.warning);
      return _toast(error);
    }
  }

  Future<void> _onBatchFinished(MontageBatchResult r) async {
    if (!mounted) return;
    // 中途停了、一条都没做成的，多半要改改再来：拖进来的、填的时长都留着（复审 B11）。
    if (r.cancelled == 0 && r.outputs.isNotEmpty && _controller.resetAfter(r)) _target.clear();
    if (r.outputs.isEmpty && r.failed == 0) return; // 进度条上写着“已停止”
    await showFjDialog<void>(context, builder: (context) => _DoneDialog(result: r));
    // 4.0：关闭完成提示后自动打开输出文件夹。
    if (r.outputs.isNotEmpty && !DesktopPaths.suppressAutoReveal) await DesktopPaths.openFolder(r.outputFolder);
  }

  @override
  Widget build(BuildContext context) {
    final available = widget.engine.isAvailable;
    return ListenableBuilder(
      listenable: Listenable.merge([_controller, ConvertOutput.changes]),
      builder: (context, _) {
        final c = _controller;
        final total = c.totalSeconds;
        final busy = c.starting;

        final (String? sourceHint, TextStyle? sourceHintStyle) = switch (c.source) {
          null => (null, null),
          _ when c.scanning => ('计算中...', const TextStyle(fontSize: 14, color: FjColors.textMuted)),
          _ => (
            '总时长：${total?.floor() ?? 0}秒',
            const TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: FjColors.purple),
          ),
        };

        return GestureDetector(
          onPanStart: isDesktop ? (_) => DesktopWindow.startDragging() : null,
          behavior: HitTestBehavior.translucent,
          child: Padding(
            // 坐标对照 4.0：方块顶边 12、间隔 41；时长一行 223；按钮 300（相对内容区）。
            padding: const EdgeInsets.only(top: 12),
            child: Column(
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    DropSquare(
                      icon: 'assets/icons/folder_media.webp',
                      title: c.source == null ? (isDesktop ? '拖入素材目录' : '素材目录') : p.basename(c.source!),
                      hint: sourceHint,
                      hintStyle: sourceHintStyle,
                      filled: c.source != null && !c.scanning,
                      onPath: _setSource,
                      onTap: isDesktop ? null : _pickSource,
                      enabled: available && !busy,
                      titleSize: 15,
                    ),
                    const SizedBox(width: 41),
                    DropSquare(
                      icon: 'assets/icons/folder_export.webp',
                      title: _export == null ? (isDesktop ? '拖入导出目录' : '导出目录') : p.basename(_export!),
                      hint: _export == null ? (ConvertOutput.missing ? '原文件夹找不到了，先存桌面' : '不拖就存桌面') : '导出目录，会记住',
                      hintStyle: const TextStyle(fontSize: 14, color: FjColors.textMuted),
                      filled: _export != null,
                      onPath: _setExport,
                      onTap: isDesktop ? null : _pickExport,
                      enabled: available && !busy,
                      titleSize: 15,
                    ),
                  ],
                ),
                // 左右两半各对着上面的方块（宽 180、间隔 41）：标签和输入框刚好撑满左边方块的宽度，数量在右边方块下面居中。
                const SizedBox(height: 31),
                SizedBox(
                  height: 45,
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      SizedBox(
                        width: 180,
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                '单个视频时长',
                                maxLines: 1,
                                softWrap: false,
                                overflow: TextOverflow.visible,
                                style: TextStyle(fontSize: pt(9), color: FjColors.text),
                              ),
                            ),
                            SizedBox(
                              width: 64,
                              child: FjTextBox(
                                controller: _target,
                                height: 40,
                                fontSize: pt(9),
                                textAlign: TextAlign.center,
                                sidePadding: 5, // 放得下“120.5”
                                hintText: '秒',
                                onChanged: c.setTarget,
                                onSubmitted: (_) => _start(),
                                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                                // 只允许数字和一个小数点。
                                inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'^\d*\.?\d*'))],
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 41),
                      SizedBox(
                        width: 180,
                        child: Text(
                          // 穿插要先分析镜头、去掉废片段，实际条数可能少一两条。
                          c.analyzing
                              ? '分析镜头 ${((c.progress ?? 0) * 100).floor()}%'
                              : '可合成数量：${c.mode == MontageMode.smart && c.count > 0 ? '约 ' : ''}${c.count}',
                          maxLines: 1,
                          softWrap: false,
                          overflow: TextOverflow.visible,
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: pt(9), color: FjColors.text),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 32),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    SizedBox(
                      width: 140,
                      child: FjButton(
                        label: '合成参数',
                        icon: Icons.tune_rounded,
                        fontSize: pt(9),
                        onPressed: available && !busy ? _showParams : null,
                      ),
                    ),
                    const SizedBox(width: 20),
                    SizedBox(
                      width: 140,
                      child: c.analyzing
                          ? FjButton(
                              label: '停止分析',
                              icon: Icons.stop_rounded,
                              fontSize: pt(9),
                              secondary: true,
                              onPressed: c.cancelAnalysis,
                            )
                          : c.encoding
                          ? FjButton(
                              key: const ValueKey('montage-stop'),
                              label: '停止混剪',
                              icon: Icons.stop_rounded,
                              fontSize: pt(9),
                              secondary: true,
                              onPressed: c.stopEncoding,
                            )
                          : FjButton(
                              label: '开始混剪',
                              icon: Icons.play_arrow_rounded,
                              fontSize: pt(9),
                              onPressed: available && !busy ? _start : null,
                            ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

typedef _Params = ({
  MontageMode mode,
  MontagePace pace,
  bool skipWaste,
  MontageFill fill,
  MontageOrder order,
  bool mute,
});

/// 合成参数：混剪方式（穿插 / 首尾相接）和各自的选项、画面填充、静音导出。
///
/// 两种方式的选项行数一样（各两行），切换时对话框高度不变。
class _ParamsDialog extends StatefulWidget {
  const _ParamsDialog({required this.initial});

  final _Params initial;

  @override
  State<_ParamsDialog> createState() => _ParamsDialogState();
}

class _ParamsDialogState extends State<_ParamsDialog> {
  late MontageMode _mode = widget.initial.mode;
  late MontagePace _pace = widget.initial.pace;
  late bool _skipWaste = widget.initial.skipWaste;
  late MontageFill _fill = widget.initial.fill;
  late MontageOrder _order = widget.initial.order;
  late bool _mute = widget.initial.mute;

  void _ok() => Navigator.pop<_Params>(context, (
    mode: _mode,
    pace: _pace,
    skipWaste: _skipWaste,
    fill: _fill,
    order: _order,
    mute: _mute,
  ));

  @override
  Widget build(BuildContext context) {
    final smart = _mode == MontageMode.smart;
    return FjDialog(
      width: 420,
      onEnter: _ok,
      children: [
        const FjDialogHeader('合成参数', icon: Icons.tune_rounded),
        FjOptionGroup(
          children: [
            FjOptionRow(
              icon: Icons.auto_awesome_motion_outlined,
              title: '混剪方式',
              hint: smart ? '按镜头取段，各素材交替出现，画面不重复' : '素材一个接一个，按时长切开',
              trailing: FjSegmented<MontageMode>(
                values: MontageMode.values,
                labelOf: (m) => m.label,
                value: _mode,
                onChanged: (m) => setState(() => _mode = m),
              ),
            ),
            if (smart) ...[
              FjOptionRow(
                icon: Icons.speed_rounded,
                title: '节奏',
                hint: '每段 ${_seconds(_pace.minSeconds)}～${_seconds(_pace.maxSeconds)} 秒',
                trailing: FjSegmented<MontagePace>(
                  values: MontagePace.values,
                  labelOf: (x) => x.label,
                  value: _pace,
                  onChanged: (x) => setState(() => _pace = x),
                ),
              ),
              FjOptionRow(
                icon: Icons.cleaning_services_outlined,
                title: '跳过废片段',
                hint: '黑场和定格不动的画面不用',
                trailing: FjToggle(value: _skipWaste, onChanged: (v) => setState(() => _skipWaste = v)),
              ),
            ] else ...[
              FjOptionRow(
                icon: Icons.shuffle_rounded,
                title: '合成顺序',
                // 一行写完：和“穿插”的那两行一样高，切换时对话框高度不跳。
                hint: '乱序会先打乱素材的先后',
                trailing: FjSegmented<MontageOrder>(
                  values: const [MontageOrder.sequence, MontageOrder.random],
                  labelOf: (o) => o.label,
                  value: _order,
                  onChanged: (o) => setState(() => _order = o),
                ),
              ),
              // 占一行，和“穿插”的两行对齐，切换时对话框高度不跳。
              const FjOptionRow(
                icon: Icons.content_cut_rounded,
                title: '取段方式',
                hint: '不看镜头，素材里的每一秒都会用上',
                trailing: SizedBox.shrink(),
              ),
            ],
            FjOptionRow(
              icon: Icons.blur_on_rounded,
              title: '画面填充',
              hint: '横竖屏素材混在一起时，空出来的地方怎么填',
              trailing: FjSegmented<MontageFill>(
                values: MontageFill.values,
                labelOf: (x) => x.label,
                value: _fill,
                onChanged: (x) => setState(() => _fill = x),
              ),
            ),
            FjOptionRow(
              icon: Icons.volume_off_outlined,
              title: '静音导出',
              hint: '去掉素材原声，方便后期配音',
              trailing: FjToggle(value: _mute, onChanged: (v) => setState(() => _mute = v)),
            ),
          ],
        ),
        FjDialogActions([FjAction.secondary('取消', () => Navigator.pop(context)), FjAction('确定', _ok)]),
      ],
    );
  }

  static String _seconds(double v) => v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(1);
}

/// 4.0 的“✓ 混剪完成”。标题按结果区分：全部成功“混剪完成”；有失败或取消“部分完成”；一条都没成“混剪失败”。
class _DoneDialog extends StatelessWidget {
  const _DoneDialog({required this.result});

  final MontageBatchResult result;

  @override
  Widget build(BuildContext context) {
    final r = result;
    final n = r.outputs.length;
    final allOk = r.failed == 0 && r.cancelled == 0;
    final normal = n - r.cpuFallback;
    final encoderText = [
      if (normal > 0)
        r.cpuFallback > 0 ? '$normal 条用 ${r.encoder.label}' : '${r.encoder.label}（${r.encoder.ffmpegName}）',
      if (r.cpuFallback > 0) '${r.cpuFallback} 条硬件编码失败，改用 CPU',
    ].join('；');
    return FjDialog(
      width: 420,
      onEnter: () => Navigator.pop(context),
      children: [
        FjDialogHeader(
          n == 0 ? '混剪失败' : (allOk ? '混剪完成' : '部分完成'),
          tone: n == 0 ? FjTone.error : (allOk ? FjTone.success : FjTone.warning),
          subtitle: '共 $n 条成片',
        ),
        FjOptionGroup(
          children: [
            if (n > 0) FjInfoRow(icon: Icons.folder_open_outlined, label: '保存位置', value: p.basename(r.outputFolder)),
            if (n > 0 && r.mode == MontageMode.smart)
              FjInfoRow(icon: Icons.auto_awesome_motion_outlined, label: '方式', value: '穿插，用到 ${r.sourceCount} 个素材'),
            if (n > 0 && r.skippedSeconds >= 1)
              FjInfoRow(
                icon: Icons.cleaning_services_outlined,
                label: '已跳过',
                value: '黑场和定格画面 ${r.skippedSeconds.round()} 秒',
              ),
            if (n > 0) FjInfoRow(icon: Icons.memory_rounded, label: '编码', value: encoderText),
            if (r.failed > 0) FailureList(count: '${r.failed} 条', errors: r.errors),
            if (r.cancelled > 0) FjInfoRow(icon: Icons.stop_circle_outlined, label: '已取消', value: '${r.cancelled} 条'),
          ],
        ),
        FjDialogActions([FjAction('好的', () => Navigator.pop(context))]),
      ],
    );
  }
}
