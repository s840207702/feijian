import 'dart:async';
import 'dart:math' as math;

import 'package:feijian_engine/feijian_engine.dart';
import 'package:material_ui/material_ui.dart';

import '../services/app_progress.dart';
import '../services/engine_service.dart';
import '../theme.dart';

/// 顶部进度条，外观同 4.0：浅灰底、紫色进度、居中百分比。
///
/// 5.0 新增：显示的是“当前这一批”任务的总进度。只用来看，不能点（5.45.0 去掉了点开的任务抽屉）。
///
/// 5.37.0：处理中紫色那一段里有一道光慢慢流过（告诉你还在干活、没卡住），走到 100% 时再扫一遍就停。
/// 系统设置了“减弱动态效果”时没有流光。
class BatchProgressBar extends StatefulWidget {
  const BatchProgressBar({super.key, required this.engine});

  final EngineService engine;

  @override
  State<BatchProgressBar> createState() => _BatchProgressBarState();
}

class _BatchProgressBarState extends State<BatchProgressBar> with SingleTickerProviderStateMixin {
  late final _shine = AnimationController(vsync: this, duration: const Duration(milliseconds: 1700));

  bool _repeating = false;

  /// 按进度决定流光（画完这一帧再改，不在 build 里动动画）：干活时一直流，走到 100% 时扫完这一遍就停。
  void _updateShine(double progress) {
    final working = !underTest && !MediaQuery.disableAnimationsOf(context) && progress > 0 && progress < 1;
    if (working == _repeating) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (working && !_repeating) {
        _repeating = true;
        _shine.repeat();
      } else if (!working && _repeating) {
        _repeating = false;
        // 这一遍扫完就停，不从中间断掉。
        _shine.forward().whenCompleteOrCancel(() {
          if (mounted && !_repeating) _shine.value = 0;
        });
      }
    });
  }

  StreamSubscription<List<JobState>>? _sub;
  final Set<String> _batch = {};
  bool _batchDone = false;
  List<JobState> _jobs = const [];
  DateTime _queueAt = DateTime(0);

  /// 上一次画到哪：往回走（开始新的一批）时直接跳过去，不倒着数。
  double _last = 0;

  @override
  void initState() {
    super.initState();
    _sub = widget.engine.queue?.changes.listen(_onJobs);
    AppProgress.current.addListener(_onAppProgress);
  }

  void _onAppProgress() => setState(() {});

  @override
  void dispose() {
    _shine.dispose();
    _sub?.cancel();
    AppProgress.current.removeListener(_onAppProgress);
    super.dispose();
  }

  void _onJobs(List<JobState> jobs) {
    final active = jobs.where((j) => !j.isFinished);
    final working = active.where((j) => !j.stopping);
    // 上一批结束后又来了新任务：开始新的一批。
    if (_batchDone && working.isNotEmpty) {
      _batch.clear();
      _batchDone = false;
    }
    if (active.isNotEmpty) _queueAt = DateTime.now();
    _batch.addAll(working.map((j) => j.job.id));
    // 停的只是其中一页，别的页还在做：进度只算还在做的，停掉的不占份。
    if (working.isNotEmpty) {
      _batch.removeAll([
        for (final j in jobs)
          if (j.stopping || j.status == JobStatus.cancelled) j.job.id,
      ]);
    }
    if (active.isEmpty && _batch.isNotEmpty && !_batchDone) {
      _batchDone = true;
      _queueAt = DateTime.now(); // 这一批刚结束：“完成 · 几个失败”比之前别的进度新
    }
    setState(() => _jobs = jobs);
  }

  /// 一个任务走了多少：做完的（包括失败的）算满，停掉的不算。
  static double _share(JobState j) => switch (j.status) {
    JobStatus.succeeded || JobStatus.failed => 1,
    JobStatus.cancelled => 0,
    _ => j.progress ?? 0,
  };

  @override
  Widget build(BuildContext context) {
    final batch = _jobs.where((j) => _batch.contains(j.job.id)).toList();
    // 识别、下载等非队列任务更新得更晚时，显示它们的进度。
    final app = AppProgress.current.value;
    final useApp = app != null && app.at.isAfter(_queueAt);
    final double progress = useApp
        ? app.percent / 100
        : batch.isEmpty
        ? 0.0
        : batch.map(_share).reduce((a, b) => a + b) / batch.length;
    int count(JobStatus s) => batch.where((j) => j.status == s).length;
    final failed = count(JobStatus.failed), made = count(JobStatus.succeeded);
    final stopping = batch.any((j) => j.stopping && !j.isFinished);
    final stopped = count(JobStatus.cancelled) > 0;
    final halted = useApp ? app.stopped : _batchDone;
    _updateShine(halted ? 0 : progress);
    final back = progress < _last;
    _last = progress;

    // 数字跟紫色用同一个动画走：素材短、走得快时，数字先跳过去会和紫色对不上（5.47.5）。
    final String Function(int shown) label;
    var color = FjColors.text;
    if (!widget.engine.isAvailable) {
      label = (_) => 'FFmpeg 不可用';
      color = FjColors.error;
    } else if (useApp) {
      // 颜色、百分比、字都用同一个来源：后来的任务（审片、识别…）不被上一批的失败盖住（审查 R09）。
      label = app.labelAt;
    } else if (stopping) {
      label = (_) => '正在停止…';
    } else if (_batchDone && stopped) {
      // 停在哪就是哪，不走满（复审 B11：全停了以前显示 100%）。
      label = (_) => ['已停止', if (made > 0) '做好 $made 个', if (failed > 0) '$failed 个失败'].join(' · ');
      if (failed > 0) color = FjColors.error;
    } else if (_batchDone && failed > 0) {
      label = (_) => '完成 · $failed 个失败';
      color = FjColors.error;
    } else {
      label = (shown) => '$shown%';
    }

    return Tooltip(
      // 只在 FFmpeg 不可用时说原因；进度条本身不能点。
      message: widget.engine.isAvailable ? '' : (widget.engine.unavailableReason ?? ''),
      child: Container(
        height: 25,
        padding: const EdgeInsets.all(2),
        decoration: BoxDecoration(color: FjColors.button, borderRadius: BorderRadius.circular(6)),
        // 紫色进度、数字和白字那一段用同一个动画走，始终对齐。
        child: TweenAnimationBuilder<double>(
          tween: Tween(end: progress.clamp(0.0, 1.0)),
          duration: back ? Duration.zero : const Duration(milliseconds: 200),
          builder: (context, v, _) {
            final text = Center(
              child: Text(
                label((v * 100).round()),
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: color, height: 1),
              ),
            );
            return Stack(
              children: [
                FractionallySizedBox(
                  widthFactor: v,
                  heightFactor: 1,
                  child: DecoratedBox(
                    decoration: BoxDecoration(color: FjColors.purple, borderRadius: BorderRadius.circular(4)),
                  ),
                ),
                // 流光：一道斜斜的白光从左往右流过整条，只露出紫色那一段里的部分。
                Positioned.fill(
                  child: IgnorePointer(
                    child: AnimatedBuilder(
                      animation: _shine,
                      builder: (context, _) => _shine.isAnimating
                          ? CustomPaint(painter: _ShinePainter(_shine.value, v))
                          : const SizedBox.shrink(),
                    ),
                  ),
                ),
                // 进度一点点走时字常常一半压在紫色上：紫色那一段里的字染成白色（5.33.1），哪个百分比都看得清。
                if (color == FjColors.text)
                  Positioned.fill(
                    child: ShaderMask(
                      blendMode: BlendMode.srcIn,
                      shaderCallback: (rect) => LinearGradient(
                        colors: const [Colors.white, Colors.white, FjColors.text, FjColors.text],
                        stops: [0, v, v, 1],
                      ).createShader(rect),
                      child: text,
                    ),
                  )
                else
                  text,
              ],
            );
          },
        ),
      ),
    );
  }
}

/// 进度条里的流光：一条柔和的白光带，按整条的宽度从左流到右（快慢不随进度变），裁到紫色那一段里。
class _ShinePainter extends CustomPainter {
  _ShinePainter(this.t, this.fill);

  final double t;
  final double fill;

  @override
  void paint(Canvas canvas, Size size) {
    final filled = size.width * fill;
    if (filled < 2) return;
    final band = math.max(size.width * 0.22, 40.0);
    final x = -band + (size.width + band * 2) * Curves.easeInOut.transform(t);
    final rect = Rect.fromLTWH(x - band, 0, band * 2, size.height);
    canvas
      ..save()
      ..clipRRect(RRect.fromLTRBR(0, 0, filled, size.height, const Radius.circular(4)))
      ..drawRect(
        rect,
        Paint()
          ..shader = const LinearGradient(
            begin: Alignment(-1, -0.4),
            end: Alignment(1, 0.4),
            colors: [Color(0x00FFFFFF), Color(0x47FFFFFF), Color(0x00FFFFFF)],
          ).createShader(rect),
      )
      ..restore();
  }

  @override
  bool shouldRepaint(_ShinePainter old) => old.t != t || old.fill != fill;
}
