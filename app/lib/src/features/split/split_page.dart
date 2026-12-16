import 'dart:io';

import 'package:feijian_core/feijian_core.dart';
import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../services/desktop_paths.dart';
import '../../services/desktop_window.dart';
import '../../services/engine_service.dart';
import '../../theme.dart';
import '../../widgets/drop_square.dart';
import '../../widgets/fj_widgets.dart';
import '../../widgets/toast.dart';
import '../convert/convert_output.dart';
import 'split_controller.dart';
import 'split_dialogs.dart';

/// 分割：布局与 4.0 相同——左“导入”、右“导出”两个 180×180 拖放方块，下方提示和两个模式按钮。
class SplitPage extends StatefulWidget {
  const SplitPage({super.key, required this.engine});

  final EngineService engine;

  @override
  State<SplitPage> createState() => SplitPageState();
}

class SplitPageState extends State<SplitPage> {
  late final SplitController _controller = SplitController(widget.engine, defaultExport: ConvertOutput.base)
    ..onBatchFinished = _onBatchFinished;

  /// 集成测试用：桌面拖放无法模拟，直接设置导入/导出并开始。
  @visibleForTesting
  SplitController get debugController => _controller;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _toast(String? message) {
    if (message != null && mounted) showToast(context, message);
  }

  Future<void> _pickInput() async {
    final kind = await showImportKindDialog(context);
    if (kind == null) return;
    String? path;
    if (kind == ImportKind.folder) {
      final uri = await FilePicker.pickDirectory(dialogTitle: '选择视频文件夹');
      if (uri != null && uri.isScheme('file')) path = uri.toFilePath();
    } else {
      final files = await FilePicker.pickFiles(
        dialogTitle: '选择视频',
        type: FileType.custom,
        allowedExtensions: [for (final e in splitVideoExtensions) e.substring(1)],
      );
      path = files.firstOrNull?.path;
    }
    if (path != null) _toast(_controller.setInput(path));
  }

  Future<void> _pickExport() async {
    final uri = await FilePicker.pickDirectory(dialogTitle: '选择导出文件夹');
    if (uri != null && uri.isScheme('file')) await _setExport(uri.toFilePath());
  }

  /// 导出文件夹就是全软件共用的存放位置（5.44.0）：拖进来就换，做完一批也记着；拖桌面等于改回默认。
  Future<void> _setExport(String path) async {
    if (!FileSystemEntity.isDirectorySync(path)) return _toast('请拖入有效的文件夹！');
    await ConvertOutput.choose(path);
  }

  /// 拖放区上显示的导出文件夹：没选过、或选的找不到了时为 null（存桌面）。
  String? get _export => ConvertOutput.missing ? null : ConvertOutput.chosen;

  Future<void> _startMode(SplitMode mode) async {
    if (_controller.input == null) {
      _toast('请先拖入视频或视频文件夹');
      return;
    }
    final choice = await showSplitDialog(context, mode);
    if (choice == null || !mounted) return;
    final options = mode == SplitMode.duration
        ? SplitOptions.duration(
            minSeconds: choice.minSeconds!,
            maxSeconds: choice.maxSeconds!,
            randomSpeed: choice.randomSpeed,
          )
        : SplitOptions.shot(randomSpeed: choice.randomSpeed, sensitivity: choice.sensitivity);
    await debugStart(options);
  }

  /// 开始分割（集成测试也走这里，跳过对话框）。
  @visibleForTesting
  Future<void> debugStart(SplitOptions options) async => _toast(await _controller.start(options));

  Future<void> _onBatchFinished(SplitBatchResult r) async {
    if (!mounted) return;
    // 中途停了、一个都没做成的，多半要改改再来：拖进来的留着（复审 B11）。
    if (r.cancelled == 0 && r.outputs.isNotEmpty) _controller.resetAfter(r);
    if (r.outputs.isEmpty && r.failed == 0) return; // 进度条上写着“已停止”
    final open = await showSplitDoneDialog(
      context,
      clips: r.outputs.length,
      failed: r.failed,
      errors: r.errors,
      cancelled: r.cancelled,
      folder: r.outputFolder,
      encoder: r.encoder,
      losslessClips: r.losslessClips,
      cpuFallbackClips: r.cpuFallbackClips,
      notes: r.notes,
    );
    if (open && !DesktopPaths.suppressAutoReveal) await DesktopPaths.openFolder(r.outputFolder);
  }

  @override
  Widget build(BuildContext context) {
    final available = widget.engine.isAvailable;
    return ListenableBuilder(
      listenable: Listenable.merge([_controller, ConvertOutput.changes]),
      builder: (context, _) {
        final c = _controller;
        return Stack(
          children: [
            GestureDetector(
              // 4.0：按住空白处可以拖动窗口。
              onPanStart: isDesktop ? (_) => DesktopWindow.startDragging() : null,
              behavior: HitTestBehavior.translucent,
              // 坐标对照 4.0：方块顶边 17、间隔 36；提示 235；按钮 295（相对内容区）。
              child: Padding(
                padding: const EdgeInsets.only(top: 17),
                child: Column(
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        DropSquare(
                          icon: 'assets/icons/video.webp',
                          title: c.input == null ? '拖入视频/文件夹' : p.basename(c.input!),
                          hint: c.input == null ? '单个文件或文件夹' : (c.inputIsDir ? '视频文件夹' : '视频文件'),
                          filled: c.input != null,
                          onPath: (path) => _toast(_controller.setInput(path)),
                          onTap: isDesktop ? null : _pickInput,
                          enabled: available && !c.preparing,
                        ),
                        const SizedBox(width: 36),
                        DropSquare(
                          icon: 'assets/icons/folder_export.webp',
                          title: _export == null ? '拖入导出文件夹' : p.basename(_export!),
                          hint: _export == null ? (ConvertOutput.missing ? '原文件夹找不到了，先存桌面' : '不拖就存桌面') : '导出文件夹，会记住',
                          filled: _export != null,
                          onPath: _setExport,
                          onTap: isDesktop ? null : _pickExport,
                          enabled: available && !c.preparing,
                        ),
                      ],
                    ),
                    const SizedBox(height: 30),
                    SizedBox(height: 32, child: Center(child: FjTip('提示：支持单个视频或包含多个视频的文件夹'))),
                    const SizedBox(height: 36),
                    if (c.encoding)
                      // 片段交给队列以后也能停（审查 R12）：做好的留着，没做完的取消。
                      Center(
                        child: SizedBox(
                          width: 180,
                          child: FjButton(
                            key: const ValueKey('split-stop'),
                            height: 44,
                            fontSize: pt(9),
                            label: '停止分割',
                            icon: Icons.stop_rounded,
                            secondary: true,
                            onPressed: c.stopEncoding,
                          ),
                        ),
                      )
                    else
                      Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          SizedBox(
                            width: 180,
                            child: FjButton(
                              height: 44,
                              fontSize: pt(9),
                              label: '按时长分割',
                              icon: Icons.timer_outlined,
                              hoverColor: const Color(0xFF3700B3),
                              onPressed: available && !c.preparing ? () => _startMode(SplitMode.duration) : null,
                            ),
                          ),
                          const SizedBox(width: 20),
                          SizedBox(
                            width: 180,
                            child: FjButton(
                              height: 44,
                              fontSize: pt(9),
                              label: '按镜头分割',
                              icon: Icons.movie_filter_outlined,
                              hoverColor: const Color(0xFF3700B3),
                              onPressed: available && !c.preparing ? () => _startMode(SplitMode.shot) : null,
                            ),
                          ),
                        ],
                      ),
                  ],
                ),
              ),
            ),
            if (c.preparing)
              Positioned.fill(
                child: _PreparingVeil(
                  status: c.status ?? '正在准备…',
                  progress: c.statusProgress,
                  onCancel: c.cancelPreparing,
                ),
              ),
          ],
        );
      },
    );
  }
}

class _PreparingVeil extends StatelessWidget {
  const _PreparingVeil({required this.status, required this.progress, required this.onCancel});

  final String status;
  final double? progress;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(color: const Color(0xF2FFFFFF), borderRadius: BorderRadius.circular(8)),
      alignment: Alignment.center,
      padding: const EdgeInsets.symmetric(horizontal: 40),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const FjIcon3d('assets/icons/video.webp', size: 64),
          const SizedBox(height: 12),
          Text(
            status,
            textAlign: TextAlign.center,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 14, color: FjColors.text),
          ),
          const SizedBox(height: 14),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: progress,
              minHeight: 6,
              color: FjColors.purple,
              backgroundColor: FjColors.button,
            ),
          ),
          const SizedBox(height: 16),
          SizedBox(
            width: 100,
            child: FjButton(label: '取消', secondary: true, height: 34, onPressed: onCancel),
          ),
        ],
      ),
    );
  }
}
