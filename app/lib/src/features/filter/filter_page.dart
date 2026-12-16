import 'package:feijian_core/feijian_core.dart';
import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';

import '../../services/desktop_paths.dart';
import '../../services/engine_service.dart';
import '../../services/thumbnails.dart';
import '../../theme.dart';
import '../../widgets/fj_widgets.dart';
import '../../widgets/poster_drop_zone.dart';
import '../../widgets/toast.dart';
import '../convert/convert_output.dart';
import 'filter_controller.dart';
import 'filter_dialog.dart';

/// 过滤（5.34.0 改成和转换、觅音一样）：整张海报就是拖放区；拖进来先找停顿，
/// 再弹出面板，三个模式上直接写剪完多长，点一下就开始。成品存到和转换、觅音共用的存放位置。
///
/// 移动端没有拖放，单击海报选择文件。
class FilterPage extends StatefulWidget {
  const FilterPage({super.key, required this.engine});

  final EngineService engine;

  @override
  State<FilterPage> createState() => FilterPageState();
}

class FilterPageState extends State<FilterPage> {
  late final FilterController _controller = FilterController(widget.engine, outputBase: ConvertOutput.base);

  @visibleForTesting
  FilterController get debugController => _controller;

  /// 集成测试用：桌面拖放无法在测试里模拟。
  @visibleForTesting
  Future<void> debugHandlePaths(List<String> paths) => _handle(paths);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _handle(List<String> paths) async {
    final c = _controller;
    if (c.busy) {
      showToast(context, '上一批还在处理，请稍等');
      return;
    }
    Thumbnails.instance.executor ??= widget.engine.executor;
    final early = Thumbnails.instance.prepare(context, paths.take(6));
    final skipped = <String>[];
    final files = await FilterController.collect(paths, skipped: skipped);
    if (!mounted) return;
    if (skipped.isNotEmpty) showToast(context, '${skipped.length} 个文件夹无法读取，已跳过');
    if (files.isEmpty) {
      await showInfoDialog(context, '提示', '没找到视频或音频\n\n视频：MP4、MOV、AVI 等\n音频：MP3、WAV、M4A 等', error: true);
      return;
    }
    final FilterScan? scan;
    try {
      scan = await c.scan(files);
    } on FilterException catch (e) {
      if (mounted) await showErrorDialog(context, '无法处理', e.message);
      return;
    }
    if (scan == null || !mounted) return;
    final usable = scan.usable;
    if (usable.isEmpty) {
      final bad = scan.problems;
      await showErrorDialog(
        context,
        bad.length == 1 ? '剪不了' : '都剪不了',
        bad.length == 1 ? bad.single.problem! : bad.map((f) => '${f.label}：${f.problem}').join('\n\n'),
      );
      return;
    }
    // 没有停顿也可能有说错重来的：去口误开着时照样打开面板。
    if (!FilterMode.values.any(scan.worth) && !FilterController.retakesOn) {
      showToast(context, usable.length == 1 ? '几乎没有停顿，不用剪' : '这些文件都几乎没有停顿，不用剪');
      return;
    }
    await Thumbnails.waitFor(Future.wait([early, Thumbnails.instance.prepare(context, files.take(6))]));
    if (!mounted) return;
    final mode = await showFilterDialog(context, scan, controller: c, last: FilterController.lastMode);
    if (mode == null || !mounted) return;
    final FilterOutcome outcome;
    try {
      outcome = await c.run(scan, mode);
    } on FilterException catch (e) {
      if (mounted) await showErrorDialog(context, '无法处理', e.message);
      return;
    }
    if (mounted) await _done(outcome, skipped: scan.problems.length);
  }

  Future<void> _done(FilterOutcome o, {required int skipped}) async {
    if (o.cancelled) return; // 进度条上写着“已停止”
    final ok = o.results.length;
    final extra = [
      if (o.untouched > 0 && o.folder != null) '${o.untouched} 个几乎没有停顿，原样放进去了',
      if (skipped > 0) '$skipped 个剪不了，已跳过',
    ];
    if (o.errors.isNotEmpty) {
      final detail = o.errors.map((e) => '${e.$1}：${e.$2}').join('\n\n');
      await showErrorDialog(context, ok == 0 ? '处理失败' : '$ok 个完成，${o.errors.length} 个失败', detail);
      if (!mounted) return;
    }
    if (ok == 0) {
      if (o.errors.isEmpty && o.untouched > 0) showToast(context, '几乎没有停顿，不用剪');
      return;
    }
    // 做好了会打开所在的文件夹，能剪掉多少选的时候就写着：只说有没有跳过的。
    if (extra.isNotEmpty) showToast(context, extra.join('\n'));
    if (DesktopPaths.suppressAutoReveal) return;
    if (o.folder != null) {
      await DesktopPaths.openFolder(o.folder!);
    } else {
      await DesktopPaths.revealFile(o.results.single.output);
    }
  }

  Future<void> _pickFiles() async {
    final files = await FilePicker.pickFiles(dialogTitle: '选择视频或音频');
    final paths = files.map((f) => f.path).whereType<String>().toList();
    if (paths.isNotEmpty) await _handle(paths);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _controller,
      builder: (context, _) {
        final c = _controller;
        // 听口误时面板开着，进度写在面板上，后面的海报不变。
        final working = c.scanning || c.running;
        return Padding(
          padding: const EdgeInsets.all(5),
          child: PosterDropZone(
            poster: 'assets/posters/filter_1.webp',
            enabled: widget.engine.isAvailable,
            disabledText: widget.engine.unavailableReason,
            busy: working,
            busyText: c.status,
            onPaths: _handle,
            onTap: isDesktop ? null : _pickFiles,
            // 处理时底部是停止按钮，提示先收起来。
            hint: working ? null : (isDesktop ? '拖入视频或音频，去掉说话之间的停顿' : '点击选择视频或音频'),
            overlay: [
              if (working)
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
