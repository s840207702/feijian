import 'dart:async';
import 'dart:io';

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:material_ui/material_ui.dart';

import '../../services/engine_service.dart';
import '../../services/thumbnails.dart';
import '../../theme.dart';
import '../../widgets/drop_gate.dart';
import '../../widgets/poster_drop_zone.dart';
import '../../widgets/toast.dart';
import 'tidy_controller.dart';
import 'tidy_scanner.dart';
import 'tidy_sheet.dart';

/// 整理（5.38.0）：开剪之前，把下载、桌面上乱放的视频、照片、录音理清楚。
///
/// 不用拖：打开这一页就看下载和桌面，最近一次传过来的一批（隔空投送、LocalSend 都落在这）摆在海报下面，
/// 点“整理”先看会怎么理，确认了才挪。文件夹照样能拖进来。页面开着时有新文件到，卡片自己换成新的一批。
class TidyPage extends StatefulWidget {
  const TidyPage({super.key, required this.engine});

  final EngineService engine;

  /// 测试时换成看临时文件夹、用假 AI 的。
  @visibleForTesting
  static TidyController Function(MediaExecutor executor)? debugController;

  @override
  State<TidyPage> createState() => TidyPageState();
}

class TidyPageState extends State<TidyPage> {
  TidyController? _controller;
  final _watches = <StreamSubscription<FileSystemEvent>>[];
  Timer? _debounce;
  bool _active = false;
  bool _sheetOpen = false;

  @visibleForTesting
  TidyController? get controller => _controller;

  TidyController? get _c {
    final exec = widget.engine.executor;
    if (exec == null) return null;
    Thumbnails.instance.executor ??= exec;
    return _controller ??= (TidyPage.debugController?.call(exec) ?? TidyController(TidyScanner(exec)))
      ..addListener(_changed);
  }

  String? _thumbsFor;

  void _changed() {
    if (!mounted) return;
    setState(() {});
    // 卡片上那一批的缩略图先做好、解码好，卡片出来时不是白块。
    final latest = _controller?.batches.firstOrNull;
    if (latest != null && latest.id != _thumbsFor) {
      _thumbsFor = latest.id;
      unawaited(Thumbnails.instance.prepare(context, latest.files.take(4).map((f) => f.path)));
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final active = context.dependOnInheritedWidgetOfExactType<ActivePage>()?.active ?? true;
    if (active == _active) return;
    _active = active;
    if (active) {
      // 测试里不去看真的下载、桌面（除非换成了临时文件夹）。
      if (underTest && TidyPage.debugController == null) return;
      unawaited(_c?.refresh());
      _watch();
    } else {
      _unwatch();
    }
  }

  /// 页面开着时盯着下载、桌面：有文件进来，等 2.5 秒（传完）再看一遍。
  void _watch() {
    final c = _c;
    if (c == null || underTest) return;
    for (final root in c.scanner.roots) {
      if (!Directory(root).existsSync()) continue;
      try {
        _watches.add(
          Directory(root).watch().listen((e) {
            if (tidyIgnored(e.path.split(Platform.pathSeparator).last) && e is! FileSystemMoveEvent) return;
            _debounce?.cancel();
            _debounce = Timer(const Duration(milliseconds: 2500), () {
              if (!_sheetOpen) unawaited(_c?.refresh());
            });
          }, onError: (_) {}),
        );
      } catch (_) {
        // 盯不了就只在打开页面时看。
      }
    }
  }

  void _unwatch() {
    _debounce?.cancel();
    for (final w in _watches) {
      unawaited(w.cancel());
    }
    _watches.clear();
  }

  @override
  void dispose() {
    _unwatch();
    _controller
      ?..removeListener(_changed)
      ..dispose();
    super.dispose();
  }

  Future<void> _sheet(TidyPlan? plan) async {
    final c = _c;
    if (c == null || _sheetOpen) return;
    _sheetOpen = true;
    try {
      final paths = plan?.batch.files.map((f) => f.path) ?? c.batches.expand((b) => b.files.take(4)).map((f) => f.path);
      await Thumbnails.waitFor(Thumbnails.instance.prepare(context, paths.take(12)));
      if (!mounted) return;
      await showTidySheet(context, c, plan: plan);
    } finally {
      _sheetOpen = false;
    }
    unawaited(c.refresh());
  }

  /// 集成测试用：桌面拖放无法在测试里模拟。
  @visibleForTesting
  Future<void> debugHandlePaths(List<String> paths) => _dropped(paths);

  Future<void> _dropped(List<String> paths) async {
    final c = _c;
    if (c == null) return;
    final plan = await c.planDropped(paths);
    if (!mounted) return;
    if (plan == null) {
      showToast(context, '没找到视频、照片、录音');
      return;
    }
    unawaited(c.review(plan));
    await _sheet(plan);
  }

  @override
  Widget build(BuildContext context) {
    final c = _c;
    final batches = c?.batches ?? const <TidyBatch>[];
    final latest = batches.firstOrNull;
    final first = c != null && !c.scannedOnce && c.scanning;
    final String? hint = latest != null || first
        ? null
        : (c?.scanning ?? false)
        ? '正在看下载和桌面…'
        : '下载和桌面都理干净了 · 文件夹也能拖进来';
    return Padding(
      padding: const EdgeInsets.all(5),
      child: PosterDropZone(
        poster: 'assets/posters/tidy_1.webp',
        enabled: widget.engine.isAvailable,
        disabledText: widget.engine.unavailableReason,
        onPaths: (paths) => unawaited(_dropped(paths)),
        hint: hint,
        // 海报上有卡片、“还有 N 批”要点：鼠标移动时海报不跟着歪，拖文件进来照样有动效。
        followMouse: batches.isEmpty,
        overlay: [
          if (batches.length > 1)
            Positioned(
              top: 12,
              right: 12,
              child: _MorePill(count: batches.length - 1, onTap: () => unawaited(_sheet(null))),
            ),
          Positioned(
            left: 12,
            right: 12,
            bottom: 12,
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 320),
              switchInCurve: Curves.easeOutCubic,
              switchOutCurve: Curves.easeInCubic,
              transitionBuilder: (child, a) => FadeTransition(
                opacity: a,
                child: SlideTransition(
                  position: Tween(begin: const Offset(0, 0.25), end: Offset.zero).animate(a),
                  child: child,
                ),
              ),
              child: latest != null
                  ? _NewCard(key: ValueKey(latest.id), batch: latest, onTap: () => unawaited(_sheet(c!.open(latest))))
                  : first
                  ? _Scanning(key: const ValueKey('scanning'), done: c.scanDone, total: c.scanTotal)
                  : const SizedBox(key: ValueKey('none')),
            ),
          ),
        ],
      ),
    );
  }
}

/// 海报下面那张卡片：刚到的一批。
class _NewCard extends StatelessWidget {
  const _NewCard({super.key, required this.batch, required this.onTap});

  final TidyBatch batch;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final fresh = DateTime.now().difference(batch.end) < const Duration(hours: 12);
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFEEE9FA)),
        boxShadow: const [BoxShadow(color: Color(0x24301A8C), blurRadius: 22, offset: Offset(0, 6))],
      ),
      child: Row(
        children: [
          TidyStack([for (final f in batch.files) f.path], size: 42, step: 17),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    if (fresh) ...[
                      Container(
                        width: 7,
                        height: 7,
                        decoration: const BoxDecoration(
                          color: FjColors.purple,
                          shape: BoxShape.circle,
                          boxShadow: [BoxShadow(color: Color(0x406200EE), spreadRadius: 3)],
                        ),
                      ),
                      const SizedBox(width: 7),
                    ],
                    Flexible(
                      child: Text(
                        '${tidyRootLabel(batch.root)}里${fresh ? '刚到' : '有一批'} ${batch.files.length} 个',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: FjColors.textStrong),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  '${tidyWhen(batch.start)} · ${tidyCountsText(batch.counts)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13.5, color: Color(0xFF8A8799)),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          FilledButton(
            key: const ValueKey('tidy-open'),
            onPressed: onTap,
            style: FilledButton.styleFrom(
              backgroundColor: FjColors.purple,
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 11),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(11)),
              elevation: 2,
              shadowColor: const Color(0x666200EE),
            ),
            child: const Text('整理', style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    );
  }
}

class _Scanning extends StatelessWidget {
  const _Scanning({super.key, required this.done, required this.total});

  final int done;
  final int total;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
    decoration: BoxDecoration(
      color: Colors.white.withValues(alpha: 0.9),
      borderRadius: BorderRadius.circular(14),
      border: Border.all(color: const Color(0xFFEEE9FA)),
    ),
    child: Row(
      children: [
        const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: FjColors.purple)),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            total > 0 ? '第一次打开，正在看下载和桌面… $done / $total' : '正在看下载和桌面…',
            style: const TextStyle(fontSize: 13.5, color: Color(0xFF6E6A80)),
          ),
        ),
      ],
    ),
  );
}

class _MorePill extends StatelessWidget {
  const _MorePill({required this.count, required this.onTap});

  final int count;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Material(
    color: const Color(0xFFF3EEFF),
    borderRadius: BorderRadius.circular(12),
    child: InkWell(
      key: const ValueKey('tidy-more'),
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 3, 6, 3),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '还有 $count 批没理',
              style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: FjColors.purple),
            ),
            const Icon(Icons.chevron_right_rounded, size: 17, color: FjColors.purple),
          ],
        ),
      ),
    ),
  );
}
