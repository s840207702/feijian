import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../convert/convert_output.dart';
import '../convert/output_place.dart';
import '../../services/batch_watch.dart';
import '../../services/app_settings.dart';
import '../../services/desktop_paths.dart';
import '../../services/desktop_window.dart';
import '../../services/engine_service.dart';
import '../../theme.dart';
import '../../widgets/fj_widgets.dart';
import '../../widgets/toast.dart';
import 'watermark_controller.dart';
import 'watermark_renderer.dart';
import 'watermark_style_panel.dart';
import '../../shell/app_shell.dart';
import '../../shell/side_panel.dart';
import '../../widgets/drop_gate.dart';
import '../../widgets/drop_square.dart';

/// 水印：布局与 4.0 相同——上方文件列表拖放区，中间“水印文字”，下方“清空列表 / 样式与预览 / 停止处理 / 开始执行”。
/// 颜色、大小、位置、节奏等在“样式与预览”里调（5.14 起）。
class WatermarkPage extends StatefulWidget {
  const WatermarkPage({super.key, required this.engine});

  final EngineService engine;

  @override
  State<WatermarkPage> createState() => WatermarkPageState();
}

class WatermarkPageState extends State<WatermarkPage> {
  static final _renderer = WatermarkRenderer();
  late final WatermarkController _controller = WatermarkController(
    widget.engine,
    overlay: _renderer.overlayFor,
    checkImage: WatermarkRenderer.checkImage,
    settings: AppSettings.instance,
    outputBase: ConvertOutput.base,
  )..onBatchFinished = _onBatchFinished;
  final _text = TextEditingController();

  /// 集成测试用：桌面拖放无法模拟，直接把路径交给页面。
  @visibleForTesting
  WatermarkController get debugController => _controller;

  @override
  void dispose() {
    AppShell.activeModule.removeListener(_closePanelIfStale);
    // 卸载页面时窗口还不能改尺寸（会在锁住的界面树上触发重建），等这一帧结束再收起面板。
    if (_panelOpen) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (SidePanel.content.value is WatermarkStylePanel) SidePanel.close();
      });
    }
    _controller.dispose();
    _text.dispose();
    super.dispose();
  }

  void _toast(String? message) {
    if (message != null && mounted) showToast(context, message);
  }

  /// 拖进来的只有一张图片：当成水印图片（logo），不动视频列表。
  Future<void> _handle(List<String> paths) async {
    if (paths.every((x) => isWatermarkImage(x) && FileSystemEntity.isFileSync(x))) {
      if (paths.length > 1) return _toast('一次只能用一张图片当水印');
      return _toast(await _controller.setImage(paths.single));
    }
    _toast(await _controller.handlePaths(paths));
  }

  Future<void> _pickImage() async {
    final files = await FilePicker.pickFiles(
      dialogTitle: '选一张图片当水印',
      type: FileType.custom,
      allowedExtensions: [for (final e in watermarkImageExtensions) e.substring(1)],
    );
    final path = files.firstOrNull?.path;
    if (path != null) _toast(await _controller.setImage(path));
  }

  Future<void> _start() async => _toast(await _controller.start());

  bool get _panelOpen => SidePanel.content.value is WatermarkStylePanel;

  /// “样式与预览”：窗口向右展开一块，上面是大预览，下面调样式；再点一次收起。
  /// 只要有视频就能打开，水印文字可以开着面板边改边看。
  void _preview() {
    if (_panelOpen) return SidePanel.close();
    if (_controller.files.isEmpty) return _toast('请先拖入视频文件');
    SidePanel.open(WatermarkStylePanel(controller: _controller, onClose: SidePanel.close));
  }

  /// 切到别的页、列表清空时收起面板（不挡别的页，也没有画面可看了）。
  void _closePanelIfStale() {
    if (!_panelOpen) return;
    if (AppShell.activeModule.value != 'watermark' || (_controller.files.isEmpty && !_controller.loading)) {
      SidePanel.close();
    }
  }

  @override
  void initState() {
    super.initState();
    AppShell.activeModule.addListener(_closePanelIfStale);
    _controller.addListener(_closePanelIfStale);
  }

  void _onBatchFinished(WatermarkBatchResult r) {
    if (!mounted) return;
    final ok = r.outputs.length;
    final cpu = r.cpuFallback > 0 ? '\n其中 ${r.cpuFallback} 个硬件编码失败，已改用 CPU 编码' : '';
    // 停了、做完了进度条上都写着；多个的会打开文件夹。只有失败的、只出一个（不开文件夹）的才弹。
    if (r.failed > 0) {
      final parts = [
        if (ok > 0) '$ok 个完成',
        if (r.failed > 0) '${r.failed} 个失败',
        if (r.cancelled > 0) '${r.cancelled} 个已停止',
      ];
      _toast(
        '${ok == 0 && r.cancelled == 0 ? '处理失败' : parts.join('，')}'
        '${r.errors.isNotEmpty ? '\n${batchErrorLines(r.errors)}' : ''}$cpu',
      );
    } else if (r.single && ok == 1) {
      _toast('已保存到${ConvertOutput.placeOf(r.outputs.single)}：${p.basename(r.outputs.single)}$cpu');
    } else if (cpu.isNotEmpty) {
      _toast(cpu.trim());
    }
    // 4.0：多个视频处理完自动打开输出文件夹；单个视频只提示文件名。
    if (!r.single && ok > 0 && !DesktopPaths.suppressAutoReveal) {
      DesktopPaths.openFolder(r.outputFolder);
    }
  }

  @override
  Widget build(BuildContext context) {
    final available = widget.engine.isAvailable;
    return ListenableBuilder(
      listenable: _controller,
      builder: (context, _) {
        final c = _controller;
        final busy = c.processing;
        final ready = available && !busy && !c.loading;
        // 坐标对照 4.0：拖放区 16,12 452×220；水印文字一行 248；按钮 303（相对内容区）。
        // 5.44.0 拖放区矮 30，腾出底下一行“存到哪”。
        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                height: 190,
                child: _FileDropArea(
                  files: c.files,
                  totalSize: c.totalSize,
                  loading: c.loading,
                  enabled: available && !busy,
                  onPaths: _handle,
                ),
              ),
              const SizedBox(height: 8),
              SizedBox(height: 26, child: OutputPlaceRow(note: c.files.length > 1 ? '多个视频新建文件夹装' : '')),
              const SizedBox(height: 12),
              Row(
                children: [
                  SizedBox(
                    width: 90,
                    height: 43,
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        c.image == null ? '水印文字:' : '水印图片:',
                        style: TextStyle(fontSize: pt(9), color: FjColors.text),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: c.image != null
                        ? _ImageChip(
                            path: c.image!,
                            version: c.imageVersion,
                            onClear: busy ? null : () => c.setImage(null),
                          )
                        : TextField(
                            controller: _text,
                            onChanged: c.setText,
                            onSubmitted: (_) => ready ? _start() : null,
                            style: TextStyle(fontSize: pt(9), color: FjColors.text),
                            cursorColor: FjColors.purple,
                            decoration: InputDecoration(
                              hintText: isDesktop ? '输入水印文字，或把 logo 图片拖进上面的框' : '请输入要添加的水印文字',
                              hintStyle: TextStyle(color: FjColors.textFaint, fontSize: pt(9)),
                              isDense: true,
                              contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                              filled: true,
                              fillColor: FjColors.button,
                              hoverColor: FjColors.buttonHover,
                              enabledBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(6),
                                borderSide: BorderSide.none,
                              ),
                              focusedBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(6),
                                borderSide: const BorderSide(color: FjColors.purple, width: 1.5),
                              ),
                            ),
                          ),
                  ),
                  // 用自己的 logo 当水印：桌面上把图片拖进上面的框，手机上点按钮选。
                  if (!isDesktop) const SizedBox(width: 8),
                  if (!isDesktop)
                    Tooltip(
                      message: '用图片当水印（也可以把图片拖进上面的框里）',
                      waitDuration: const Duration(milliseconds: 400),
                      child: FjGreyButton(
                        label: c.image == null ? '图片' : '换图',
                        icon: Icons.image_outlined,
                        width: 84,
                        height: 39,
                        fontSize: pt(9),
                        onPressed: busy ? null : _pickImage,
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  FjGreyButton(
                    label: '清空列表',
                    height: 33,
                    fontSize: pt(9),
                    hoverColor: const Color(0xFFDC3545),
                    onPressed: !busy && (c.files.isNotEmpty || c.loading) ? c.clear : null,
                  ),
                  const SizedBox(width: 12),
                  FjGreyButton(label: '样式与预览', height: 33, fontSize: pt(9), onPressed: available ? _preview : null),
                  const SizedBox(width: 12),
                  FjGreyButton(
                    label: '停止处理',
                    height: 33,
                    fontSize: pt(9),
                    hoverColor: const Color(0xFFDC3545),
                    onPressed: busy ? c.stop : null,
                  ),
                  const SizedBox(width: 12),
                  SizedBox(
                    width: 100,
                    child: FjButton(label: '开始执行', height: 33, fontSize: pt(9), onPressed: ready ? _start : null),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 拖放区，和分割、混剪的拖放方块同一套样子（5.38.0）：浅色底、浅紫灰虚线框，鼠标移上去或拖着文件进来时
/// 淡紫底、紫色虚线、透出一点紫光，图标轻轻浮起；拖入后紫色实线框，显示文件列表。
/// 只接收拖放，点击不弹文件选择框（5.13 起），所以不变手形。
class _FileDropArea extends StatefulWidget {
  const _FileDropArea({
    required this.files,
    required this.totalSize,
    required this.loading,
    required this.enabled,
    required this.onPaths,
  });

  final List<WatermarkFile> files;
  final int totalSize;
  final bool loading;
  final bool enabled;
  final ValueChanged<List<String>> onPaths;

  @override
  State<_FileDropArea> createState() => _FileDropAreaState();
}

class _FileDropAreaState extends State<_FileDropArea> {
  bool _hover = false;
  bool _dragging = false;

  @override
  Widget build(BuildContext context) {
    final canDrop = widget.enabled && canAcceptDrop(context);
    final filled = widget.files.isNotEmpty || widget.loading;
    final active = (_hover && widget.enabled) || _dragging;
    final still = MediaQuery.disableAnimationsOf(context);
    final lift = still ? 0.0 : (_dragging ? 1.0 : (active ? 0.55 : 0.0));
    return DropTarget(
      enable: canDrop,
      onDragEntered: (_) => setState(() => _dragging = true),
      onDragExited: (_) => setState(() => _dragging = false),
      onDragDone: (d) {
        setState(() => _dragging = false);
        final paths = d.files.map((f) => f.path).where((x) => x.isNotEmpty).toList();
        if (paths.isNotEmpty) widget.onPaths(paths);
      },
      child: MouseRegion(
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onPanStart: isDesktop ? (_) => DesktopWindow.startDragging() : null,
          child: CustomPaint(
            foregroundPainter: filled ? null : DashedRRect(color: active ? FjColors.purple : FjColors.dropBorder),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 150),
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: active ? FjColors.dropActive : FjColors.dropIdle,
                borderRadius: BorderRadius.circular(12),
                border: filled ? Border.all(color: active ? FjColors.purple : FjColors.dropBorder, width: 1.5) : null,
                boxShadow: [
                  BoxShadow(
                    color: active ? const Color(0x246200EE) : const Color(0x006200EE),
                    blurRadius: 20,
                    offset: const Offset(0, 6),
                  ),
                ],
              ),
              child: widget.loading
                  ? const Center(
                      child: SizedBox(
                        width: 28,
                        height: 28,
                        child: CircularProgressIndicator(strokeWidth: 3, color: FjColors.purple),
                      ),
                    )
                  : widget.files.isEmpty
                  ? Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        TweenAnimationBuilder<double>(
                          tween: Tween(end: lift),
                          duration: const Duration(milliseconds: 320),
                          curve: const Cubic(0.3, 1.4, 0.5, 1),
                          builder: (context, v, child) => Transform.translate(
                            offset: Offset(0, -7 * v),
                            child: Transform.scale(scale: 1 + 0.08 * v, child: child),
                          ),
                          child: const FjIcon3d('assets/icons/watermark.webp', size: 76),
                        ),
                        const SizedBox(height: 10),
                        Text(
                          '拖入视频文件或文件夹',
                          style: TextStyle(fontSize: 18, color: active ? FjColors.purple : FjColors.text),
                        ),
                        const SizedBox(height: 2),
                        const Text('支持主流视频格式', style: TextStyle(fontSize: 14, color: FjColors.textFaint)),
                      ],
                    )
                  : _FileList(files: widget.files, totalSize: widget.totalSize),
            ),
          ),
        ),
      ),
    );
  }
}

class _FileList extends StatelessWidget {
  const _FileList({required this.files, required this.totalSize});

  final List<WatermarkFile> files;
  final int totalSize;

  @override
  Widget build(BuildContext context) {
    const rowStyle = TextStyle(fontSize: 14, color: FjColors.textMuted);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 4, 4, 6),
          child: _IconText(
            Icons.folder_outlined,
            '已选择 ${files.length} 个文件  总大小：${formatFileSize(totalSize)}',
            const TextStyle(fontSize: 15, color: FjColors.purple),
          ),
        ),
        Expanded(
          child: ListView.builder(
            itemCount: files.length,
            itemExtent: 30,
            itemBuilder: (context, i) {
              final f = files[i];
              return Row(
                children: [
                  Expanded(
                    // 4.0：文件名太长被截断时，悬停显示完整名字。
                    child: Tooltip(
                      message: f.name,
                      waitDuration: const Duration(milliseconds: 400),
                      child: _IconText(
                        Icons.movie_outlined,
                        f.name,
                        const TextStyle(fontSize: 15, color: FjColors.text),
                      ),
                    ),
                  ),
                  SizedBox(width: 118, child: _IconText(Icons.sd_storage_outlined, formatFileSize(f.size), rowStyle)),
                  SizedBox(
                    width: 84,
                    child: f.duration == null
                        ? null
                        : _IconText(Icons.schedule_rounded, '${f.duration!.floor()}秒', rowStyle),
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }
}

/// 文件列表里的“小图标 + 文字”（5.1 起代替 emoji）。
class _IconText extends StatelessWidget {
  const _IconText(this.icon, this.text, this.style);

  final IconData icon;
  final String text;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(icon, size: 16, color: style.color?.withValues(alpha: 0.7)),
        const SizedBox(width: 5),
        Expanded(
          child: Text(text, maxLines: 1, overflow: TextOverflow.ellipsis, style: style),
        ),
      ],
    );
  }
}

/// 选了图片当水印时，代替文字输入框的那一格：缩略图 + 文件名，右边的叉改回文字。
class _ImageChip extends StatelessWidget {
  const _ImageChip({required this.path, required this.version, required this.onClear});

  final String path;

  /// 每换一次图加 1：同一个路径换了内容，缩略图也要重读。
  final int version;
  final VoidCallback? onClear;

  @override
  Widget build(BuildContext context) {
    return Container(
      // 和文字输入框一样高，切换时这一格不变样。
      height: 39,
      padding: const EdgeInsets.only(left: 8, right: 2),
      decoration: BoxDecoration(color: FjColors.button, borderRadius: BorderRadius.circular(6)),
      child: Row(
        children: [
          // 透明底的 logo 垫一块浅灰，白色的图也看得见。
          Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(color: const Color(0xFFD5D8DD), borderRadius: BorderRadius.circular(4)),
            clipBehavior: Clip.antiAlias,
            child: Image(
              key: ValueKey(version),
              image: ResizeImage(_FreshFile(File(path), version), width: 120),
              fit: BoxFit.contain,
              errorBuilder: (_, _, _) => const Icon(Icons.broken_image_outlined, size: 18, color: FjColors.textMuted),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Tooltip(
              message: p.basename(path),
              waitDuration: const Duration(milliseconds: 400),
              child: Text(
                p.basename(path),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: pt(9), color: FjColors.text),
              ),
            ),
          ),
          IconButton(
            tooltip: '不用图片，改回文字',
            iconSize: 18,
            visualDensity: VisualDensity.compact,
            color: FjColors.textMuted,
            disabledColor: FjColors.textFaint,
            icon: const Icon(Icons.close_rounded),
            onPressed: onClear,
          ),
        ],
      ),
    );
  }
}

/// 按“文件 + 第几次选的”认图片：Flutter 的图片缓存只认路径，同一个路径换了内容会一直显示旧图。
class _FreshFile extends FileImage {
  const _FreshFile(super.file, this.version);

  final int version;

  @override
  bool operator ==(Object other) => other is _FreshFile && other.file.path == file.path && other.version == version;

  @override
  int get hashCode => Object.hash(file.path, version);
}
