import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../services/desktop_paths.dart';
import '../../services/engine_service.dart';
import '../../theme.dart';
import '../../widgets/fj_widgets.dart';
import '../../widgets/poster_drop_zone.dart';
import '../../widgets/toast.dart';
import '../convert/convert_output.dart';
import 'tongbu_controller.dart';
import 'tongbu_sheet.dart';

/// 机位（5.46.0 叫同步，5.46.1 改名；剪那排第 4 格，替换画质）：几台手机、相机、无线麦同时录同一场，各自开停。
/// 一起拖进来（或拖一个文件夹），按现场声音自动对到同一条时间线上；面板里看每台设备一行、每段放在哪，
/// 拿不准的试听挑一处；每台设备出一条对齐好的文件，拖进剪辑软件都放在 0 秒就是齐的。不用 AI。
class TongbuPage extends StatefulWidget {
  const TongbuPage({super.key, required this.engine});

  final EngineService engine;

  @override
  State<TongbuPage> createState() => TongbuPageState();
}

class TongbuPageState extends State<TongbuPage> {
  late final TongbuController _controller = TongbuController(widget.engine, outputBase: ConvertOutput.base);

  @visibleForTesting
  TongbuController get debugController => _controller;

  /// 集成测试用：桌面拖放无法在测试里模拟。[sheet] 代替面板（返回 true 就出文件）。
  @visibleForTesting
  Future<void> debugHandlePaths(List<String> paths, {Future<bool?> Function()? sheet}) => _handle(paths, sheet: sheet);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _handle(List<String> paths, {Future<bool?> Function()? sheet}) async {
    final c = _controller;
    if (c.busy) {
      showToast(context, '上一批还在处理，请稍等');
      return;
    }
    final skipped = <String>[];
    final files = await TongbuController.collect(paths, skipped: skipped);
    if (!mounted) return;
    if (skipped.isNotEmpty) showToast(context, '${skipped.length} 个文件夹无法读取，已跳过');
    if (files.length < 2) {
      await showInfoDialog(
        context,
        '提示',
        files.isEmpty ? '没找到视频或音频\n\n把同一场的几台机位、录音一起拖进来，或者拖装着它们的文件夹' : '只有一个文件，没有可以对齐的\n\n把同一场的几台机位、录音一起拖进来',
        error: true,
      );
      return;
    }
    final TongbuScan? scan;
    try {
      scan = await c.analyze(files);
    } on TongbuException catch (e) {
      if (mounted) await showErrorDialog(context, '无法处理', e.message);
      return;
    }
    if (scan == null || !mounted) return;
    if (scan.usable.length < 2) {
      final bad = scan.problems.map((f) => '${p.basename(f.label)}：${f.problem}').join('\n');
      await showErrorDialog(context, '对不了', '有声音的文件不到两个，没法按声音对齐。\n\n$bad');
      return;
    }
    if (scan.placedCount < 2) {
      await showErrorDialog(context, '都对不上', '这些文件的声音找不到共同的部分：可能不是同一场录的，或者重叠不到 3 秒、声音太小。');
      return;
    }
    final go = await (sheet ?? () => showTongbuSheet(context, c))();
    if (go != true || !mounted) return;
    final TongbuOutcome o;
    try {
      o = await c.run(c.scan!);
    } on TongbuException catch (e) {
      if (mounted) await showErrorDialog(context, '无法处理', e.message);
      return;
    }
    if (!mounted) return;
    if (o.cancelled) return; // 进度条上写着“已停止”
    if (o.errors.isNotEmpty) {
      final detail = o.errors.map((e) => '${e.$1}：${e.$2}').join('\n\n');
      await showErrorDialog(context, o.files.isEmpty ? '处理失败' : '有 ${o.errors.length} 个没出来', detail);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _controller,
      builder: (context, _) {
        final c = _controller;
        final done = c.busy ? null : c.outcome;
        return Padding(
          padding: const EdgeInsets.all(5),
          child: PosterDropZone(
            poster: 'assets/posters/tongbu_1.webp',
            enabled: widget.engine.isAvailable,
            disabledText: widget.engine.unavailableReason,
            busy: c.busy,
            busyText: c.status,
            followMouse: done == null,
            onPaths: _handle,
            hint: c.busy || done != null ? null : '拖入同一场的几台机位和录音',
            overlay: [
              if (done != null)
                Positioned.fill(
                  child: TongbuDoneCard(controller: c, outcome: done),
                ),
              // 读声音、比对、出文件时都能停（审查 R14）。
              if (c.busy)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 24,
                  child: Center(
                    child: GlassPill(
                      child: TextButton(
                        onPressed: c.cancel,
                        child: Text('停止', style: TextStyle(color: FjColors.purple, fontSize: 14)),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

/// 做完后叠在海报上：拼屏里的一帧（点一下放对齐检查），下面是出了哪些文件、存在哪，两个按钮。
/// 再拖文件进来照样能处理（卡片被换掉）。
class TongbuDoneCard extends StatelessWidget {
  const TongbuDoneCard({super.key, required this.controller, required this.outcome});

  final TongbuController controller;
  final TongbuOutcome outcome;

  @override
  Widget build(BuildContext context) {
    final o = outcome;
    final check = o.check;
    final where = o.folder == null ? '' : p.basename(o.folder!);
    return ColoredBox(
      color: const Color(0xF7FAF9FE),
      child: Stack(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(26, 24, 26, 18),
            child: Column(
              children: [
                Expanded(
                  child: Center(
                    child: o.poster == null
                        ? const Icon(Icons.check_circle_rounded, size: 56, color: FjColors.success)
                        : _Poster(image: o.poster!, onTap: check == null ? null : () => DesktopPaths.openFile(check)),
                  ),
                ),
                const SizedBox(height: 12),
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 6,
                  runSpacing: 6,
                  children: [for (final f in o.files) _Chip(p.basename(f))],
                ),
                const SizedBox(height: 8),
                Text(
                  '存进「$where」',
                  maxLines: 1,
                  textAlign: TextAlign.center,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13.5, height: 1.4, color: FjColors.posterHint),
                ),
                const Text(
                  '拖进剪辑软件，都放在 0 秒就是齐的',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 13.5, height: 1.4, color: FjColors.posterHint),
                ),
                const SizedBox(height: 12),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    if (check != null) ...[
                      _Action(
                        key: const ValueKey('tongbu-play'),
                        icon: Icons.play_arrow_rounded,
                        label: '看对齐效果',
                        primary: true,
                        onTap: () => DesktopPaths.openFile(check),
                      ),
                      const SizedBox(width: 8),
                    ],
                    _Action(
                      key: const ValueKey('tongbu-reveal'),
                      icon: Icons.folder_open_outlined,
                      label: Platform.isMacOS ? '在访达中显示' : '打开所在文件夹',
                      onTap: () => DesktopPaths.openFolder(o.folder!),
                    ),
                  ],
                ),
              ],
            ),
          ),
          Positioned(
            top: 6,
            right: 6,
            child: IconButton(
              key: const ValueKey('tongbu-close'),
              tooltip: '关掉',
              onPressed: controller.closeOutcome,
              icon: const Icon(Icons.close_rounded, size: 20, color: FjColors.textFaint),
            ),
          ),
        ],
      ),
    );
  }
}

class _Poster extends StatelessWidget {
  const _Poster({required this.image, this.onTap});

  final String image;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: onTap == null ? MouseCursor.defer : SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            boxShadow: const [BoxShadow(color: Color(0x29280070), blurRadius: 24, offset: Offset(0, 8))],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: Stack(
              alignment: Alignment.center,
              children: [
                Image.file(File(image), fit: BoxFit.contain, filterQuality: FilterQuality.medium),
                if (onTap != null)
                  Container(
                    width: 48,
                    height: 48,
                    decoration: const BoxDecoration(
                      color: Color(0xEB6200EE),
                      shape: BoxShape.circle,
                      boxShadow: [BoxShadow(color: Color(0x736200EE), blurRadius: 18, offset: Offset(0, 6))],
                    ),
                    child: const Icon(Icons.play_arrow_rounded, size: 30, color: Colors.white),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Chip extends StatelessWidget {
  const _Chip(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0xFFE3DFF0)),
      ),
      child: Text(
        text,
        style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: FjColors.text),
      ),
    );
  }
}

class _Action extends StatelessWidget {
  const _Action({super.key, required this.icon, required this.label, required this.onTap, this.primary = false});

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool primary;

  @override
  Widget build(BuildContext context) {
    final style = primary
        ? FilledButton.styleFrom(backgroundColor: FjColors.purple, foregroundColor: Colors.white)
        : FilledButton.styleFrom(backgroundColor: FjColors.dropActive, foregroundColor: FjColors.purple);
    return FilledButton.icon(
      onPressed: onTap,
      style: style.copyWith(
        padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 14, vertical: 10)),
        textStyle: const WidgetStatePropertyAll(TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
      ),
      icon: Icon(icon, size: 18),
      label: Text(label),
    );
  }
}
