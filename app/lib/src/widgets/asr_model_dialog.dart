import 'package:material_ui/material_ui.dart';

import '../services/asr/asr_models.dart';
import '../services/sound/sound_models.dart';
import '../theme.dart';
import 'fj_dialog.dart';

/// 识别前确认模型已下载：已下载直接返回 true；没有就弹框说明并下载，下完返回 true，用户取消返回 false。
Future<bool> ensureAsrModels(BuildContext context, {AsrModels? models, String? body}) async {
  final m = models ?? AsrModels.instance;
  if (m.ready) return true;
  return showModelDownloadDialog(
    context,
    title: '下载语音识别模型',
    body: body ?? '字幕在这台电脑上识别，声音不会上传。第一次使用要先下载识别模型，之后不用联网、不限次数。',
    note: '大小${AsrModels.downloadLabel}。用的是阿里达摩院开源的 Paraformer 中文识别和标点模型。',
    totalBytes: AsrModels.downloadBytes,
    download: m.download,
  );
}

/// 降噪前确认模型已下载，规则同 [ensureAsrModels]。
Future<bool> ensureDenoiseModel(BuildContext context, {SoundModels? models}) async {
  final m = models ?? SoundModels.instance;
  if (m.denoiseReady) return true;
  return showModelDownloadDialog(
    context,
    title: '下载降噪模型',
    body: '降噪在这台电脑上做，声音不会上传。第一次使用要先下载降噪模型，之后不用联网、不限次数。',
    note: '大小约 ${(SoundModels.denoiseBytes / 1024 / 1024).round()}MB。用的是 Ceva 开源的 DPDFNet 降噪模型。',
    totalBytes: SoundModels.denoiseBytes,
    download: m.downloadDenoise,
  );
}

/// 人声分离前确认模型已下载，规则同 [ensureAsrModels]。
Future<bool> ensureSeparateModel(BuildContext context, {SoundModels? models}) async {
  final m = models ?? SoundModels.instance;
  if (m.separateReady) return true;
  return showModelDownloadDialog(
    context,
    title: '下载人声分离模型',
    body: '人声分离在这台电脑上做，声音不会上传。第一次使用要先下载模型，之后不用联网、不限次数。',
    note: '大小约 ${(SoundModels.separateBytes / 1024 / 1024).round()}MB。用的是 UVR（Ultimate Vocal Remover）作者训练的人声模型。',
    totalBytes: SoundModels.separateBytes,
    download: m.downloadSeparate,
  );
}

/// 下载一个模型：[download] 收到进度回调和“是否取消”。
typedef ModelDownload = Future<void> Function({
  void Function(int received, int total)? onProgress,
  bool Function()? cancel,
});

/// 说明要下载什么、多大，点“开始下载”后显示进度；下完返回 true，取消返回 false，失败可以重试。
Future<bool> showModelDownloadDialog(
  BuildContext context, {
  required String title,
  required String body,
  required String note,
  required int totalBytes,
  required ModelDownload download,
}) async {
  final ok = await showFjDialog<bool>(
    context,
    dismissible: false,
    builder: (_) => _ModelDialog(title: title, body: body, note: note, totalBytes: totalBytes, download: download),
  );
  return ok ?? false;
}

class _ModelDialog extends StatefulWidget {
  const _ModelDialog({
    required this.title,
    required this.body,
    required this.note,
    required this.totalBytes,
    required this.download,
  });

  final String title;
  final String body;
  final String note;
  final int totalBytes;
  final ModelDownload download;

  @override
  State<_ModelDialog> createState() => _ModelDialogState();
}

enum _Phase { intro, downloading, failed }

class _ModelDialogState extends State<_ModelDialog> {
  _Phase _phase = _Phase.intro;
  int _received = 0;
  late int _total = widget.totalBytes;
  String _error = '';
  bool _cancel = false;

  Future<void> _start() async {
    setState(() {
      _phase = _Phase.downloading;
      _received = 0;
      _cancel = false;
    });
    try {
      await widget.download(
        cancel: () => _cancel,
        onProgress: (got, total) {
          if (!mounted) return;
          setState(() {
            _received = got;
            _total = total;
          });
        },
      );
      if (mounted) Navigator.pop(context, true);
    } on AsrDownloadCancelled {
      if (mounted) Navigator.pop(context, false);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _phase = _Phase.failed;
        // 只留最后试的那个地址的原因（一行），完整的在下载模块的异常里。
        _error = '$e'.trim().split('\n').last;
      });
    }
  }

  static String _mb(int bytes) => '${(bytes / 1024 / 1024).toStringAsFixed(0)}MB';

  @override
  Widget build(BuildContext context) {
    return FjDialog(
      width: 440,
      onEnter: _phase == _Phase.downloading ? null : _start,
      children: [
        FjDialogHeader(widget.title, icon: Icons.graphic_eq_rounded, subtitle: '只需下载一次'),
        FjDialogBody(widget.body),
        const SizedBox(height: 14),
        // 固定高度：说明、进度、出错三种状态切换时对话框不跳。
        SizedBox(
          height: 74,
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 160),
            // 三种状态都撑满宽度（默认会按内容宽度居中）。
            layoutBuilder: (current, previous) => Stack(
              alignment: Alignment.center,
              children: [
                for (final w in [...previous, ?current])
                  Positioned.fill(
                    child: Center(
                      child: SizedBox(width: double.infinity, child: w),
                    ),
                  ),
              ],
            ),
            child: switch (_phase) {
              _Phase.intro => FjNote(key: const ValueKey('intro'), widget.note),
              _Phase.downloading => _Progress(
                key: const ValueKey('progress'),
                value: _total == 0 ? 0 : (_received / _total).clamp(0, 1).toDouble(),
                label: '正在下载 ${_mb(_received)} / ${_mb(_total)}',
              ),
              _Phase.failed => FjNote(key: const ValueKey('failed'), '没下载下来，请检查网络后重试。\n$_error', color: FjInk.danger),
            },
          ),
        ),
        // 换状态时按钮整组重建，焦点回到主按钮上。
        FjDialogActions(key: ValueKey(_phase), switch (_phase) {
          _Phase.intro => [FjAction.secondary('取消', () => Navigator.pop(context, false)), FjAction('开始下载', _start)],
          _Phase.downloading => [FjAction.secondary('取消下载', () => _cancel = true)],
          _Phase.failed => [FjAction.secondary('取消', () => Navigator.pop(context, false)), FjAction('重试', _start)],
        }),
      ],
    );
  }
}

class _Progress extends StatelessWidget {
  const _Progress({super.key, required this.value, required this.label});

  final double value;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: LinearProgressIndicator(
            value: value,
            minHeight: 6,
            color: FjColors.purple,
            backgroundColor: FjColors.button,
          ),
        ),
        const SizedBox(height: 10),
        Text(label, style: FjType.caption),
      ],
    );
  }
}
