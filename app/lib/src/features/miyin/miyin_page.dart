import 'package:feijian_core/feijian_core.dart';
import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';

import '../../services/batch_watch.dart';
import '../../services/desktop_paths.dart';
import '../../services/engine_service.dart';
import '../../services/thumbnails.dart';
import '../../theme.dart';
import '../../widgets/asr_model_dialog.dart';
import '../../widgets/fj_widgets.dart';
import '../../widgets/poster_drop_zone.dart';
import '../../widgets/toast.dart';
import 'miyin_controller.dart';
import '../convert/convert_output.dart';
import '../record/record_dialog.dart';
import 'sound_controller.dart';
import 'sound_dialog.dart';

/// 觅音：整张海报就是拖放区，拖入视频或音频后选做什么——提取音频、音量统一、降噪、人声分离。
/// 4.0 还有“格式转换”模式，5.24.0 搬到了转换页（拖入音频就是转格式）。
///
/// 移动端没有拖放，单击海报选择文件。
class MiyinPage extends StatefulWidget {
  const MiyinPage({super.key, required this.engine});

  final EngineService engine;

  @override
  State<MiyinPage> createState() => MiyinPageState();
}

class MiyinPageState extends State<MiyinPage> {
  // 存到哪和转换页共用（5.33.0）：面板底下的胶囊改了，两边都跟着变。
  late final MiyinController _controller = MiyinController(widget.engine, outputBase: ConvertOutput.base)
    ..onBatchFinished = _onBatchFinished;
  late final SoundController _sound = SoundController(widget.engine, outputBase: ConvertOutput.base);
  late final Listenable _all = Listenable.merge([_controller, _sound]);

  /// 集成测试用：桌面拖放无法在测试里模拟，直接把路径交给页面。
  @visibleForTesting
  Future<void> debugHandlePaths(List<String> paths) => _handle(paths);

  @visibleForTesting
  SoundController get debugSound => _sound;

  @override
  void dispose() {
    _controller.dispose();
    _sound.dispose();
    super.dispose();
  }

  Future<void> _handle(List<String> paths) async {
    if (_sound.busy) {
      showToast(context, '上一批还在处理，请稍等');
      return;
    }
    Thumbnails.instance.executor ??= widget.engine.executor;
    // 缩略图和读文件信息同时做（拖进的是文件夹时，读完才知道里面有哪些，再补做）。
    final early = Thumbnails.instance.prepare(context, paths.take(6));
    final drop = await _sound.inspect(paths);
    if (!mounted) return;
    if (drop.notes.isNotEmpty) showToast(context, drop.notes.join('\n'));
    if (drop.items.isEmpty) return;
    await Thumbnails.waitFor(
      Future.wait([early, Thumbnails.instance.prepare(context, drop.items.take(6).map((f) => f.path))]),
    );
    if (!mounted) return;
    final pick = await showSoundDialog(context, drop.items);
    if (pick == null || !mounted) return;
    final action = pick.action;
    if (action == SoundAction.extract) {
      final messages = await _controller.handlePaths([
        for (final f in drop.items)
          if (f.isVideo) f.path,
      ], extractAs: pick.format);
      if (mounted && messages.isNotEmpty) showToast(context, messages.join('\n'));
      return;
    }
    if (action == SoundAction.denoise && (!await ensureDenoiseModel(context) || !mounted)) return;
    if (action == SoundAction.separate && (!await ensureSeparateModel(context) || !mounted)) return;
    final error = await _sound.run(drop.items, action, keep: pick.keep, onDone: _onSoundDone);
    if (error != null && mounted) await showErrorDialog(context, '无法处理', error);
  }

  /// 做好了会打开所在的文件夹，停了进度条上写着：只说哪些没做、为什么。
  Future<void> _onSoundDone(SoundResult r) async {
    if (!mounted) return;
    final ok = r.outputs.length;
    final extra = [
      if (r.silent > 0) r.silent == 1 && ok == 0 ? '这个文件没有声音，调不了' : '${r.silent} 个没有声音，已跳过',
      if (r.untouched > 0 && r.folder != null) '${r.untouched} 个本来就是标准音量，原样放进去了',
    ];
    if (r.errors.isNotEmpty) {
      final detail = r.errors.map((e) => '${e.$1}：${e.$2}').join('\n\n');
      await showErrorDialog(
        context,
        ok == 0 ? '处理失败' : '$ok 个完成，${r.errors.length} 个失败',
        [detail, ...extra].join('\n\n'),
      );
      if (!mounted) return;
    } else if (ok == 0 && !r.cancelled && r.untouched > 0) {
      showToast(context, '这个文件已经是标准音量，不用调');
    } else if (extra.isNotEmpty) {
      showToast(context, extra.join('\n'));
    }
    if (DesktopPaths.suppressAutoReveal || ok == 0) return;
    if (r.folder != null) {
      await DesktopPaths.openFolder(r.folder!);
    } else {
      await DesktopPaths.revealFile(r.outputs.first);
    }
  }

  void _onBatchFinished(MiyinBatchResult result) {
    if (!mounted) return;
    final ok = result.outputs.length;
    final failed = result.failed, cancelled = result.cancelled;
    if (failed > 0) {
      final parts = [if (ok > 0) '$ok 个完成', if (failed > 0) '$failed 个失败', if (cancelled > 0) '$cancelled 个已取消'];
      final title = ok == 0 && cancelled == 0 ? '处理失败' : parts.join('，');
      showToast(context, result.errors.isNotEmpty ? '$title\n${batchErrorLines(result.errors)}' : title);
    }
    // 4.0 处理完会自动打开输出位置；单个文件改成在访达/资源管理器中选中它。
    if (DesktopPaths.suppressAutoReveal || ok == 0) return;
    if (result.single) {
      DesktopPaths.revealFile(result.outputs.single);
    } else {
      DesktopPaths.openFolder(result.outputFolder);
    }
  }

  /// 录一段：录好存到共用的存放位置，在访达里选中它。
  Future<void> _record() async {
    final made = await showRecordDialog(context, engine: widget.engine);
    if (made == null || DesktopPaths.suppressAutoReveal) return;
    await DesktopPaths.revealFile(made.path);
  }

  Future<void> _pickFiles() async {
    final files = await FilePicker.pickFiles(dialogTitle: '选择视频或音频');
    final paths = files.map((f) => f.path).whereType<String>().toList();
    if (paths.isNotEmpty) await _handle(paths);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _all,
      builder: (context, _) {
        // 4.0：海报铺满内容区，四周留 5。
        return Padding(
          padding: const EdgeInsets.all(5),
          child: PosterDropZone(
            poster: 'assets/posters/miyin_1.webp',
            enabled: widget.engine.isAvailable,
            disabledText: widget.engine.unavailableReason,
            busy: _controller.preparing || _sound.inspecting || _sound.busy,
            busyText: _sound.busy ? _sound.busyText : null,
            onPaths: _handle,
            onTap: isDesktop ? null : _pickFiles,
            // 处理时底部是停止按钮，提示先收起来。
            hint: _sound.busy || _controller.encoding ? null : (isDesktop ? '拖入视频或音频，提取音频、统一音量、降噪、分离人声' : '点击选择视频或音频'),
            // 海报上有要点的按钮，鼠标挪过去时海报不跟着歪。
            followMouse: false,
            overlay: [
              if (!_sound.busy && !_sound.inspecting && !_controller.encoding && !_controller.preparing && isDesktop)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 52,
                  child: Center(child: RecordEntry(onTap: widget.engine.isAvailable ? _record : null)),
                ),
              if (_sound.busy || _controller.encoding)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 24,
                  child: Center(
                    child: GlassPill(
                      child: TextButton(
                        onPressed: _sound.busy ? _sound.cancel : _controller.stopEncoding,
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
