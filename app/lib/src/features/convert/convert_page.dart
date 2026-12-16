import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../services/batch_watch.dart';
import '../../services/desktop_paths.dart';
import '../../services/engine_service.dart';
import '../../services/thumbnails.dart';
import '../../theme.dart';
import '../../widgets/drop_sheet.dart';
import '../../widgets/fj_widgets.dart';
import '../../widgets/poster_drop_zone.dart';
import '../../widgets/toast.dart';
import '../gaihua/gaihua_controller.dart';
import '../miyin/miyin_controller.dart';
import 'convert_dialogs.dart';
import 'convert_output.dart';
import 'image_controller.dart';
import 'pdf_controller.dart';

/// 转换（5.24.0，由改画升级）：整张海报是拖放区，先拖文件，再按文件类型给选项。
///
/// - 视频：转格式（含 GIF）、改尺寸——改画原来的功能。
/// - 音频：转格式——从觅音搬过来。
/// - 图片：转格式（HEIC、WebP 等转 JPG / PNG）、改尺寸、压缩、合成 PDF。
/// - PDF（5.25.0）：每页转成图片、拆成单页、合并。
///
/// 拖进来后弹出处理面板（5.28.0，见 [showConvertSheet]）：不止一种文件时在面板最上面切换。移动端没有拖放，单击海报选择文件。
class ConvertPage extends StatefulWidget {
  const ConvertPage({super.key, required this.engine});

  final EngineService engine;

  @override
  State<ConvertPage> createState() => ConvertPageState();
}

class ConvertPageState extends State<ConvertPage> {
  late final GaihuaController _video = GaihuaController(widget.engine, outputBase: ConvertOutput.base);
  late final MiyinController _audio = MiyinController(widget.engine, outputBase: ConvertOutput.base)
    ..mode = MiyinMode.convertAudio
    ..onBatchFinished = _onAudioDone;
  late final ImageConvertController _image = ImageConvertController(widget.engine, outputBase: ConvertOutput.base);
  late final PdfConvertController _pdf = PdfConvertController(widget.engine, outputBase: ConvertOutput.base);
  late final Listenable _all = Listenable.merge([_video, _audio, _image, _pdf]);

  /// 视频、音频、图片有在队列里出的（交给队列以后也能停，审查 R12）。
  bool get _encoding => _video.encoding || _audio.encoding || _image.encoding;

  void _stopEncoding() {
    _video.stopEncoding();
    _audio.stopEncoding();
    _image.stopEncoding();
  }

  bool _handling = false;
  bool _collecting = false;

  @visibleForTesting
  GaihuaController get debugVideo => _video;

  @visibleForTesting
  PdfConvertController get debugPdf => _pdf;

  /// 集成测试用：桌面拖放无法在测试里模拟，直接把路径交给页面。
  @visibleForTesting
  Future<void> debugHandlePaths(List<String> paths) => _handle(paths);

  @override
  void dispose() {
    _video.dispose();
    _audio.dispose();
    _image.dispose();
    _pdf.dispose();
    super.dispose();
  }

  Future<void> _handle(List<String> paths) async {
    if (_handling) return;
    setState(() => _handling = true);
    try {
      await _process(paths);
    } finally {
      if (mounted) {
        setState(() {
          _handling = false;
          _collecting = false;
        });
      }
    }
  }

  Future<void> _process(List<String> paths) async {
    // 文件夹里的文件也算；先按类型分开。
    setState(() => _collecting = true);
    final skippedDirs = <String>[];
    final files = await collectFiles(paths, skipped: skippedDirs);
    if (!mounted) return;
    setState(() => _collecting = false);
    final groups = groupByConvertKind(files);
    if (groups.isEmpty) {
      await showInfoDialog(
        context,
        '格式不支持',
        '没有找到能转换的文件。\n\n'
            '视频：MP4、MOV、MKV、AVI、WMV 等\n'
            '音频：MP3、WAV、M4A、FLAC、AAC 等\n'
            '图片：JPG、PNG、HEIC、WebP、AVIF 等\n'
            '文档：PDF'
            '${skippedDirs.isEmpty ? '' : '\n\n${skippedDirs.length} 个文件夹无法读取，已跳过'}',
        error: true,
      );
      return;
    }
    if (skippedDirs.isNotEmpty) showToast(context, '${skippedDirs.length} 个文件夹无法读取，已跳过');
    Thumbnails.instance.executor ??= widget.engine.executor;
    // 缩略图和读文件信息同时做，面板打开时文件条里就有图。
    final thumbs = Thumbnails.instance.prepare(context, [for (final g in groups.values) ...g.take(6)]);

    // 每种文件先读一遍信息（尺寸、时长、页数），读不了的跳过并提示；都读不了时说明原因。
    final notes = <String>[];
    final failures = <(String, String)>[];
    var videos = <String>[];
    GaihuaDrop? videoDrop;
    if (groups[ConvertKind.video] case final files?) {
      final drop = await _video.inspect(files);
      if (drop.message != null) {
        failures.add((drop.title!, drop.message!));
      } else {
        videoDrop = drop;
        videos = drop.videos;
        notes.addAll(drop.notes);
      }
    }
    var images = <ImageItem>[];
    if (groups[ConvertKind.image] case final files?) {
      final drop = await _image.inspect(files);
      images = drop.images;
      if (images.isEmpty) {
        failures.add(('无法处理', drop.notes.join('\n')));
      } else {
        notes.addAll(drop.notes);
      }
    }
    var pdfs = <PdfItem>[];
    if (groups[ConvertKind.pdf] case final files?) {
      final drop = await _pdf.inspect(files);
      pdfs = drop.pdfs;
      if (pdfs.isEmpty) {
        failures.add(('无法处理', drop.notes.join('\n')));
      } else {
        notes.addAll(drop.notes);
      }
    }
    if (!mounted) return;
    final batch = ConvertBatch(
      videos: [for (final v in videos) _video.infoOf(v) ?? GaihuaVideo(path: v)],
      videoSize: videoDrop?.currentSize,
      videoFormat: videoDrop?.currentFormat,
      audios: groups[ConvertKind.audio] ?? const [],
      images: images,
      pdfs: pdfs,
    );
    if (batch.kinds.isEmpty) {
      final (title, message) = failures.first;
      await showInfoDialog(context, title, message, error: true);
      return;
    }
    await Thumbnails.waitFor(thumbs);
    if (!mounted) return;
    final skipped = [for (final f in failures) f.$2, ...notes];
    if (skipped.isNotEmpty) showToast(context, skipped.join('\n'));

    // “压小一点”大约能压多小：面板打开时在后台估，估好了写在按钮上。
    final estimate = images.isEmpty ? null : _image.estimateCompressed(images);
    final pick = await showConvertSheet(context, batch, compressEstimate: estimate);
    if (pick == null || !mounted) return;
    switch (pick) {
      case VideoPick(:final choice):
        await _doVideo(videos, choice);
      case AudioPick(:final format):
        await _doAudio(batch.audios, format);
      case ImagePick(:final choice):
        await _doImage(images, choice);
      case PdfPick(:final action):
        await _doPdf(pdfs, action);
    }
  }

  // ---------------------------------------------------------------------------
  // 视频
  // ---------------------------------------------------------------------------

  Future<void> _doVideo(List<String> videos, VideoChoice choice) async {
    final String? error;
    if (choice.size != null) {
      error = await _video.resize(videos, choice.size!, onDone: _onVideoDone);
    } else {
      error = await _video.convert(videos, choice.format!, onDone: _onVideoDone);
    }
    if (error != null && mounted) await showErrorDialog(context, '无法处理', error);
  }

  Future<void> _onVideoDone(GaihuaResult r) async {
    if (!mounted) return;
    final ok = r.outputs.length;
    final trimmed = r.trimmed.isEmpty
        ? null
        : '为了小于 10MB，${r.trimmed.map((t) => '${t.$1} 只保留了前 ${t.$2.toStringAsFixed(1)} 秒').join('，')}';
    if (r.errors.isNotEmpty) {
      final detail = r.errors.map((e) => '${e.$1}：${e.$2}').join('\n\n');
      final title = [
        if (ok > 0) '$ok 个完成',
        '${r.errors.length} 个失败',
        if (r.cancelled > 0) '${r.cancelled} 个已取消',
      ].join('，');
      await showErrorDialog(context, ok == 0 && r.cancelled == 0 ? '处理失败' : title, [detail, ?trimmed].join('\n'));
      if (!mounted) return;
    } else if (ok == 1 && r.folder == null) {
      _doneOne(r.outputs.single, copied: r.copiedToClipboard != null, extra: [?trimmed]);
    } else if (trimmed != null) {
      showToast(context, trimmed);
    }
    // 4.0：处理完打开输出目录；只有一个成品、直接放在存放位置时不打开。
    if (r.folder != null && ok > 0 && !DesktopPaths.suppressAutoReveal) await DesktopPaths.openFolder(r.folder!);
  }

  /// 只出了一个成品。存在自己选的文件夹里（一眼看不到）：在访达里选中它，不用再说存哪了；
  /// 存在桌面：不打开文件夹，说一声叫什么、能不能直接粘贴。
  void _doneOne(String path, {String? detail, bool copied = false, List<String> extra = const []}) {
    final away = ConvertOutput.chosen != null && !ConvertOutput.missing;
    final lines = [
      if (!away) '已保存到${ConvertOutput.placeOf(path)}：${p.basename(path)}${detail == null ? '' : '（$detail）'}',
      if (!away && copied) '已复制到剪贴板，可以直接粘贴',
      ...extra,
    ];
    if (lines.isNotEmpty) showToast(context, lines.join('\n'));
    if (away && !DesktopPaths.suppressAutoReveal) DesktopPaths.revealFile(path);
  }

  // ---------------------------------------------------------------------------
  // 音频
  // ---------------------------------------------------------------------------

  Future<void> _doAudio(List<String> files, AudioFormat format) async {
    final messages = await _audio.handlePaths(files, chooseFormat: (_) async => format);
    if (mounted && messages.isNotEmpty) showToast(context, messages.join('\n'));
  }

  void _onAudioDone(MiyinBatchResult result) {
    if (!mounted) return;
    final ok = result.outputs.length;
    final failed = result.failed, cancelled = result.cancelled;
    // 做好了会打开所在的文件夹，停了进度条上写着：只说失败的。
    if (failed > 0) {
      final parts = [if (ok > 0) '$ok 个完成', if (failed > 0) '$failed 个失败', if (cancelled > 0) '$cancelled 个已取消'];
      final title = ok == 0 && cancelled == 0 ? '处理失败' : parts.join('，');
      showToast(context, result.errors.isNotEmpty ? '$title\n${batchErrorLines(result.errors)}' : title);
    }
    if (DesktopPaths.suppressAutoReveal || ok == 0) return;
    if (result.single) {
      DesktopPaths.revealFile(result.outputs.single);
    } else {
      DesktopPaths.openFolder(result.outputFolder);
    }
  }

  // ---------------------------------------------------------------------------
  // 图片
  // ---------------------------------------------------------------------------

  Future<void> _doImage(List<ImageItem> images, ImageChoice choice) async {
    final error = choice.action == ImageAction.pdf
        ? await _pdf.fromImages(images, onDone: _onPdfDone)
        : await _image.run(images, choice, onDone: _onImageDone);
    if (error != null && mounted) await showErrorDialog(context, '无法处理', error);
  }

  Future<void> _onImageDone(ImageResult r) async {
    if (!mounted) return;
    final ok = r.outputs.length;
    final saved = r.action == ImageAction.compress && ok > 0 && r.bytesBefore > 0
        ? '${sheetBytes(r.bytesBefore)} → ${sheetBytes(r.bytesAfter)}'
        : null;
    final extra = [if (r.skipped > 0) '${r.skipped} 张不用处理，已跳过', if (r.notSmaller > 0) '${r.notSmaller} 张已经很小，没有再压'];
    if (r.errors.isNotEmpty) {
      final detail = r.errors.map((e) => '${e.$1}：${e.$2}').join('\n\n');
      await showErrorDialog(
        context,
        ok == 0 ? '处理失败' : '$ok 张完成，${r.errors.length} 张失败',
        [detail, ...extra].join('\n\n'),
      );
      if (!mounted) return;
    } else if (ok == 0) {
      final why = r.notSmaller > 0 ? '图片已经压得很小了，没有再压' : extra.join('\n');
      if (why.isNotEmpty) showToast(context, why);
    } else if (r.folder == null) {
      _doneOne(r.outputs.single, detail: saved, copied: r.copiedToClipboard, extra: extra);
    } else if (extra.isNotEmpty) {
      showToast(context, extra.join('\n'));
    }
    if (r.folder != null && ok > 0 && !DesktopPaths.suppressAutoReveal) await DesktopPaths.openFolder(r.folder!);
  }

  // ---------------------------------------------------------------------------
  // PDF
  // ---------------------------------------------------------------------------

  Future<void> _doPdf(List<PdfItem> pdfs, PdfAction action) async {
    final error = await _pdf.run(pdfs, action, onDone: _onPdfDone);
    if (error != null && mounted) await showErrorDialog(context, '无法处理', error);
  }

  Future<void> _onPdfDone(PdfResult r) async {
    if (!mounted) return;
    final ok = r.outputs.length;
    final unit = r.kind == PdfJobKind.toImage ? '张' : '个';
    final extra = [if (r.skipped > 0) '${r.skipped} 个只有一页，不用拆，已跳过'];
    if (r.errors.isNotEmpty) {
      final detail = r.errors.map((e) => '${e.$1}：${e.$2}').join('\n\n');
      await showErrorDialog(
        context,
        ok == 0 ? '处理失败' : '$ok $unit完成，${r.errors.length} 处失败',
        [detail, ...extra].join('\n\n'),
      );
      if (!mounted) return;
    } else if (ok == 1 && r.folder == null) {
      _doneOne(
        r.outputs.single,
        detail: r.pages > 1 ? '共 ${r.pages} 页' : null,
        copied: r.copiedToClipboard,
        extra: extra,
      );
    } else if (extra.isNotEmpty) {
      showToast(context, extra.join('\n'));
    }
    if (r.folder != null && ok > 0 && !DesktopPaths.suppressAutoReveal) await DesktopPaths.openFolder(r.folder!);
  }

  Future<void> _pickFiles() async {
    final files = await FilePicker.pickFiles(dialogTitle: '选择要转换的文件');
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
            poster: 'assets/posters/gaihua_2.webp',
            enabled: widget.engine.isAvailable,
            disabledText: widget.engine.unavailableReason,
            busy:
                _collecting ||
                _video.gifBusy ||
                _video.inspecting ||
                _audio.preparing ||
                _image.inspecting ||
                _pdf.inspecting ||
                _pdf.busy,
            busyText: _video.gifBusy
                ? '正在生成 GIF…'
                : _pdf.busy
                ? _pdf.busyText
                : null,
            onPaths: _handle,
            onTap: isDesktop ? null : _pickFiles,
            hint: isDesktop ? '拖入视频、音频、图片或 PDF，转格式、改尺寸、压缩' : '点击选择视频、音频、图片或 PDF',
            overlay: [
              if (_video.gifBusy || _pdf.busy || _encoding)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 24,
                  child: Center(
                    child: GlassPill(
                      child: TextButton(
                        onPressed: _video.gifBusy
                            ? _video.cancelGif
                            : _pdf.busy
                            ? _pdf.cancel
                            : _stopEncoding,
                        child: Text(
                          _video.gifBusy ? '停止生成' : '停止',
                          style: TextStyle(color: FjColors.purple, fontSize: 14),
                        ),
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
