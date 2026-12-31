import 'dart:io' show Platform;

import 'package:feijian_core/feijian_core.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../services/desktop_paths.dart';
import '../../services/engine_service.dart';
import '../../theme.dart';
import '../../widgets/asr_model_dialog.dart';
import '../../widgets/fj_widgets.dart';
import '../../widgets/poster_drop_zone.dart';
import '../../widgets/model_settings_dialog.dart';
import '../convert/convert_output.dart';
import '../convert/output_place.dart';
import 'proofread_dialog.dart';
import 'subtitle_controller.dart';

/// 字幕：与 4.0 相同——海报拖放区（拖入单个音视频识别），底部“💡小贴士 / ⚡下载 / 📋提取文案”。
class SubtitlePage extends StatefulWidget {
  const SubtitlePage({super.key, required this.engine});

  final EngineService engine;

  @override
  State<SubtitlePage> createState() => SubtitlePageState();
}

class SubtitlePageState extends State<SubtitlePage> {
  late final SubtitleController _controller = SubtitleController(widget.engine);

  /// 集成测试用：剪贴板内容可以直接传入，不读系统剪贴板。
  @visibleForTesting
  SubtitleController get debugController => _controller;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  static const _scriptExtensions = {'.txt', '.md', '.srt'};

  /// 拖入文件（集成测试也走这里）。
  @visibleForTesting
  Future<void> debugDrop(List<String> paths) => _onDrop(paths);

  Future<void> _onDrop(List<String> paths) async {
    // 口播稿（.txt / .md / .srt）可以先拖、也可以和视频一起拖：识别时对着稿子改错字。
    final scripts = [
      for (final f in paths)
        if (_scriptExtensions.contains(p.extension(f).toLowerCase())) f,
    ];
    final media = [
      for (final f in paths)
        if (!scripts.contains(f)) f,
    ];
    if (media.length > 1 || scripts.length > 1) {
      return showInfoDialog(context, '哎那个谁~ ⚡', '字幕只能单个啊\n\n💡 一回就处理一个啊');
    }
    if (scripts.isNotEmpty) {
      final problem = await _controller.loadScript(scripts.single);
      if (!mounted) return;
      if (problem != null) return showErrorDialog(context, '口播稿读不出来', problem);
    }
    if (media.isNotEmpty) await debugRecognize(media.single);
  }

  /// 本地识别（集成测试也走这里）。
  @visibleForTesting
  Future<void> debugRecognize(String path) async {
    if (!isSubtitleSource(path)) return showErrorDialog(context, '格式错误', subtitleFormatHint);
    // 识别、下载、提取文案都存到全软件共用的存放位置（5.44.0 起，不再第一次弹框选）。
    final dir = ConvertOutput.base();
    if (!await ensureAsrModels(context) || !mounted) return;
    try {
      final outcome = await _controller.recognizeFile(path, dir);
      if (!DesktopPaths.suppressAutoReveal) await DesktopPaths.openFolder(outcome.exportDir);
      await _afterNotes(outcome);
    } catch (e) {
      if (!mounted) return;
      await showErrorDialog(context, '识别失败', '处理失败: ${friendlyAsrError(e)}\n\n如果问题持续存在，请尝试使用其他视频文件');
    }
  }

  Future<String?> _clipboardUrl() async {
    final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text?.trim() ?? '';
    if (text.isEmpty) return null;
    // `HTTPS://` 大写也认；Markdown `[视频](https://…)` 这类外面包着的括号去掉。
    var url = extractUrlFromText(text) ?? text;
    url = url.replaceFirst(
      RegExp(r'^https?://', caseSensitive: false),
      url.toLowerCase().startsWith('https') ? 'https://' : 'http://',
    );
    url = url.replaceFirst(RegExp(r'[)\]>»」』）】]+$'), '');
    final uri = Uri.tryParse(url);
    return uri != null && uri.hasScheme && uri.host.isNotEmpty && url.startsWith('http') ? url : null;
  }

  Future<void> _download() async {
    final url = await _clipboardUrl();
    if (!mounted) return;
    if (url == null) return showInfoDialog(context, '提示', '请先复制视频链接到剪贴板');
    await debugDownload(url);
  }

  @visibleForTesting
  Future<void> debugDownload(String url) async {
    // 识别、下载、提取文案都存到全软件共用的存放位置（5.44.0 起，不再第一次弹框选）。
    final dir = ConvertOutput.base();
    final r = await _controller.downloadLink(url, dir);
    if (!mounted) return;
    if (!r.ok) return showErrorDialog(context, '下载失败', r.error ?? '下载失败');
    // 图集只下到一部分时如实说（以前 10 张成功 1 张也显示“下载完成”）。
    final partial = r.isAlbum && r.imageTotal > r.imageCount;
    await showResultDialog(
      context,
      partial ? '部分下载完成' : '下载完成',
      tone: partial ? FjTone.warning : FjTone.success,
      rows: [
        (Icons.movie_outlined, '标题', r.title?.isNotEmpty == true ? r.title! : '未知文件'),
        if (r.isAlbum) (Icons.image_outlined, '图片', '已保存 ${r.imageCount}/${r.imageTotal} 张'),
        // 标题那一行已经是文件名，这里只写放在哪个文件夹（图集本身就是一个文件夹）。
        (
          Icons.folder_open_outlined,
          '保存位置',
          r.isAlbum || r.filePath == null ? r.filePath ?? '' : p.dirname(r.filePath!),
        ),
      ],
      autoClose: partial ? null : const Duration(seconds: 3),
    );
  }

  Future<void> _extract() async {
    final url = await _clipboardUrl();
    if (!mounted) return;
    if (url == null) return showInfoDialog(context, '提示', '请先复制视频链接到剪贴板');
    await debugExtract(url);
  }

  @visibleForTesting
  Future<void> debugExtract(String url) async {
    // 识别、下载、提取文案都存到全软件共用的存放位置（5.44.0 起，不再第一次弹框选）。
    final dir = ConvertOutput.base();
    if (!await ensureAsrModels(context) || !mounted) return;
    try {
      final o = await _controller.extractLink(url, dir);
      // 4.0：识别出的文案自动复制到剪贴板，并打开文件目录。
      if (o.text.trim().isNotEmpty) await Clipboard.setData(ClipboardData(text: o.text.trim()));
      if (!DesktopPaths.suppressAutoReveal) await DesktopPaths.openFolder(o.exportDir);
      if (!mounted) return;
      await showResultDialog(
        context,
        '文案提取完成',
        subtitle: '文案已复制到剪贴板',
        rows: [(Icons.movie_outlined, '标题', o.title ?? '未知文件'), (Icons.folder_open_outlined, '文件目录', o.exportDir)],
        autoClose: const Duration(seconds: 3),
      );
      await _afterNotes(o);
    } catch (e) {
      if (!mounted) return;
      await showErrorDialog(context, '提取失败', '$e'.replaceFirst('Exception: ', ''));
    }
  }

  Future<void> _proofread() => showProofreadDialog(context, _controller.proofread, _controller.models);

  /// 识别完的补充说明：口播稿没用上、AI 校对没成功。字幕这时都已经导出了。
  Future<void> _afterNotes(SubtitleOutcome outcome) async {
    if (outcome.scriptMismatch && mounted) {
      await showInfoDialog(
        context,
        '口播稿没有用上',
        '这份口播稿和视频里说的对不上，字幕按识别结果原样导出了。\n\n换成这条视频的稿子，再拖一次就行。',
        tone: FjTone.warning,
      );
    }
    if (outcome.aiError != null && mounted) {
      await showAiErrorDialog(
        context,
        'AI 校对没有成功',
        '字幕已经按识别结果导出，只是没有经过 AI 校对。\n\n原因：${outcome.aiError}',
        _controller.models,
      );
    }
  }

  void _tips() => showResultDialog(
    context,
    '小贴士',
    tone: FjTone.info,
    subtitle: '先复制链接，再点“下载 / 提取文案”',
    rows: [
      const (Icons.input_rounded, '拖入文件', '本地视频/音频，自动识别并导出 SRT + TXT'),
      if (Platform.isMacOS) const (Icons.movie_edit, 'Final Cut', '打开开关，多出一份 .fcpxml，导进去就能改字、改样式'),
      const (Icons.fact_check_outlined, '对稿', '把口播稿（txt / md）和视频一起拖进来，按稿子改识别错字'),
      const (Icons.spellcheck_rounded, '校对', '记下总是识别错的词；也可以让 AI 再找一遍错字'),
      const (Icons.notes_rounded, '提取文案', '识别剪贴板里的链接并提取文案，自动复制'),
      const (Icons.download_rounded, '下载', '识别剪贴板里的链接，下载到保存位置'),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final available = widget.engine.isAvailable;
    return ListenableBuilder(
      listenable: _controller,
      builder: (context, _) {
        final c = _controller;
        // 坐标对照 4.0：海报 17,11 450×278；按钮 314 高 36（相对内容区）。5.44.0 海报矮 28，腾出“存到哪”一行。
        return Padding(
          padding: const EdgeInsets.only(top: 11),
          child: Column(
            children: [
              SizedBox(
                width: 450,
                height: 250,
                child: PosterDropZone(
                  aspect: 450 / 250,
                  shadow: false,
                  poster: 'assets/posters/subtitle_bg.webp',
                  enabled: available,
                  disabledText: widget.engine.unavailableReason,
                  busy: c.transcribing,
                  busyText: c.extracting ? '正在提取链接里的文案…' : '正在识别…',
                  onPaths: _onDrop,
                  onTap: isDesktop ? null : _pickLocal,
                  // 顶上有口播稿的标签（能点掉）时海报不跟着鼠标歪。
                  followMouse: c.script == null,
                  hint: c.script != null
                      ? '已放入口播稿，拖入音视频开始识别'
                      : isDesktop
                      ? '拖入音视频识别字幕，链接用下方按钮'
                      : '点击选择音视频识别字幕，链接用下方按钮',
                  overlay: [
                    if (c.script case final script? when !c.transcribing)
                      Positioned(
                        top: 12,
                        left: 0,
                        right: 0,
                        child: Center(
                          child: _ScriptChip(name: script.name, onRemove: c.clearScript),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              SizedBox(
                width: 450,
                height: 26,
                child: Row(
                  children: [
                    const Expanded(child: OutputPlaceRow(note: '成品都存这里')),
                    // Final Cut 只有 Mac 有，Windows 上不放这个开关。
                    if (Platform.isMacOS) ...[
                      const Text(
                        'Final Cut 字幕',
                        style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: FjInk.body),
                      ),
                      const SizedBox(width: 8),
                      FjToggle(value: c.finalCut, onChanged: c.setFinalCut),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 18),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  _SubtitleButton(label: '小贴士', icon: Icons.lightbulb_outline_rounded, width: 98, onPressed: _tips),
                  const SizedBox(width: 8),
                  _SubtitleButton(label: '校对', icon: Icons.spellcheck_rounded, width: 86, onPressed: _proofread),
                  const SizedBox(width: 8),
                  _SubtitleButton(
                    label: c.downloading ? '下载中' : '下载',
                    icon: c.downloading ? Icons.hourglass_top_rounded : Icons.download_rounded,
                    width: 86,
                    // 下载不需要 FFmpeg（直链、图集都能下），只有识别要用。
                    onPressed: !c.downloading ? _download : null,
                  ),
                  const SizedBox(width: 8),
                  _SubtitleButton(
                    label: c.extracting ? '处理中' : '提取文案',
                    icon: c.extracting ? Icons.hourglass_top_rounded : Icons.notes_rounded,
                    width: 112,
                    primary: true,
                    onPressed: available && !c.transcribing ? _extract : null,
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _pickLocal() async {
    final files = await FilePicker.pickFiles(
      dialogTitle: '选择音视频',
      type: FileType.custom,
      allowedExtensions: [
        for (final e in {...videoExtensions, ...audioExtensions}) e.substring(1),
      ],
    );
    final path = files.firstOrNull?.path;
    if (path != null) await debugRecognize(path);
  }
}

/// 海报顶部的口播稿标签：文件名 + 去掉。
class _ScriptChip extends StatelessWidget {
  const _ScriptChip({required this.name, required this.onRemove});

  final String name;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 30,
      constraints: const BoxConstraints(maxWidth: 320),
      padding: const EdgeInsets.only(left: 12, right: 4),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(15),
        border: Border.all(color: const Color(0x335A00DB)),
        boxShadow: const [BoxShadow(color: Color(0x14000000), blurRadius: 8, offset: Offset(0, 2))],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.description_outlined, size: 16, color: FjColors.purple),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              '口播稿：$name',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: Color(0xFF2F2F2F)),
            ),
          ),
          const SizedBox(width: 2),
          Semantics(
            button: true,
            label: '去掉口播稿',
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(
                onTap: onRemove,
                // 按住标签拖动不移动窗口。
                onPanStart: (_) {},
                child: const Padding(
                  padding: EdgeInsets.all(5),
                  child: Icon(Icons.close_rounded, size: 14, color: Color(0xFF8A8F9C)),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 4.0 字幕页按钮：白底细边，“提取文案”为紫色渐变。
class _SubtitleButton extends StatefulWidget {
  const _SubtitleButton({
    required this.label,
    required this.icon,
    required this.width,
    required this.onPressed,
    this.primary = false,
  });

  final String label;
  final IconData icon;
  final double width;
  final VoidCallback? onPressed;
  final bool primary;

  @override
  State<_SubtitleButton> createState() => _SubtitleButtonState();
}

class _SubtitleButtonState extends State<_SubtitleButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onPressed != null;
    final BoxDecoration deco;
    final Color fg;
    if (!enabled) {
      deco = BoxDecoration(
        color: const Color(0xFFBDBDBD),
        borderRadius: BorderRadius.circular(7),
        border: Border.all(color: const Color(0xFFBDBDBD)),
      );
      fg = const Color(0xFF757575);
    } else if (widget.primary) {
      deco = BoxDecoration(
        borderRadius: BorderRadius.circular(7),
        border: Border.all(color: const Color(0xFF5A00DB)),
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: _hover ? const [Color(0xFF7B32FF), Color(0xFF6D12F8)] : const [Color(0xFF6E1CFF), FjColors.purple],
        ),
      );
      fg = Colors.white;
    } else {
      deco = BoxDecoration(
        color: _hover ? const Color(0xFFF7F8FC) : Colors.white,
        borderRadius: BorderRadius.circular(7),
        border: Border.all(color: _hover ? const Color(0xFFB8C1D4) : const Color(0xFFCBD2E1)),
      );
      fg = const Color(0xFF2F2F2F);
    }
    return Semantics(
      button: true,
      label: widget.label,
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          // 4.0：按钮自己接收鼠标，按住按钮拖动不会移动窗口。
          onPanStart: isDesktop ? (_) {} : null,
          onTap: widget.onPressed,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            width: widget.width,
            height: 36,
            alignment: Alignment.center,
            decoration: deco,
            child: FjLabel(
              widget.label,
              icon: widget.icon,
              style: TextStyle(fontSize: pt(8.4), fontWeight: FontWeight.bold, color: fg),
            ),
          ),
        ),
      ),
    );
  }
}
