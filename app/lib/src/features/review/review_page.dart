import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';

import '../../services/engine_service.dart';
import '../../services/thumbnails.dart';
import '../../theme.dart';
import '../../widgets/fj_widgets.dart';
import '../../widgets/poster_drop_zone.dart';
import '../../widgets/toast.dart';
import '../convert/convert_output.dart';
import 'review_controller.dart';
import 'review_sheet.dart';

/// 审片（5.36.0）：要发的视频拖进来，发之前查一遍。整张海报就是拖放区；拖进来马上弹出面板开审，
/// 审完在面板里勾选、一键修好。修好的另存到和转换、觅音、过滤共用的存放位置，原视频不动。
///
/// 移动端没有拖放，单击海报选择文件。
class ReviewPage extends StatefulWidget {
  const ReviewPage({super.key, required this.engine});

  final EngineService engine;

  @override
  State<ReviewPage> createState() => ReviewPageState();
}

class ReviewPageState extends State<ReviewPage> {
  late final ReviewController _controller = ReviewController(widget.engine, outputBase: ConvertOutput.base);

  @visibleForTesting
  ReviewController get debugController => _controller;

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
      showToast(context, '上一批还在审，请稍等');
      return;
    }
    Thumbnails.instance.executor ??= widget.engine.executor;
    final early = Thumbnails.instance.prepare(context, paths.take(8));
    final skipped = <String>[];
    final files = await ReviewController.collect(paths, skipped: skipped);
    if (!mounted) return;
    if (skipped.isNotEmpty) showToast(context, '${skipped.length} 个文件夹无法读取，已跳过');
    if (files.isEmpty) {
      await showInfoDialog(context, '提示', '没找到视频\n\n视频：MP4、MOV、AVI 等，也能审音频', error: true);
      return;
    }
    // 缩略图先等一小会儿（做好的面板里直接有图），剩下的边审边出来。
    await Thumbnails.waitFor(Future.wait([early, Thumbnails.instance.prepare(context, files.take(8))]));
    if (!mounted) return;
    final reviewing = c.review(files);
    await showReviewSheet(context, c);
    // 面板关了：还在审、在修就停下。
    if (c.busy) c.cancel();
    await reviewing;
  }

  Future<void> _pickFiles() async {
    final files = await FilePicker.pickFiles(dialogTitle: '选择要审的视频');
    final paths = files.map((f) => f.path).whereType<String>().toList();
    if (paths.isNotEmpty) await _handle(paths);
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(5),
      child: PosterDropZone(
        poster: 'assets/posters/review_1.webp',
        enabled: widget.engine.isAvailable,
        disabledText: widget.engine.unavailableReason,
        onPaths: (paths) => unawaited(_handle(paths)),
        onTap: isDesktop ? null : _pickFiles,
        hint: isDesktop ? '拖入要发的视频，发之前替你查一遍' : '点击选择要发的视频',
      ),
    );
  }
}
