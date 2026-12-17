import 'dart:io';

import 'package:feijian_core/feijian_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../services/desktop_paths.dart';
import '../../services/model_settings.dart';
import '../../services/thumbnails.dart';
import '../../theme.dart';
import '../../widgets/drop_sheet.dart';
import '../../widgets/fj_dialog.dart';
import '../../widgets/model_settings_dialog.dart';
import '../../widgets/toast.dart';
import 'tidy_controller.dart';

/// 整理的面板（5.38.0，你看过设计图后定的）：
///
/// * 一批：先给你看会怎么理——放进哪个文件夹（AI 起的名，能改）、每个文件的新名字、很像的点一下留哪个、
///   一模一样的进待删；确认了才挪文件。
/// * 还没理的所有批：一批一行，点一行看那一批；也能一次全理。
/// * 理好了：写清楚放哪了、待删多大；能撤销，“清空待删”才进废纸篓。
Future<void> showTidySheet(BuildContext context, TidyController controller, {TidyPlan? plan}) => showFjDialog<void>(
  context,
  builder: (context) => TidySheet(controller: controller, plan: plan),
);

abstract final class _Tone {
  static const card = Color(0xFFFAF9FE);
  static const cardLine = Color(0xFFF0EDF8);
  static const look = Color(0xFFC25400);
  static const lookBg = Color(0xFFFFF6EC);
  static const aiBg = Color(0xFFFFEBD8);
  static const destBg = Color(0xFFF7F4FF);
  static const destLine = Color(0xFFE7DEFC);
  static const danger = Color(0xFFD33030);
  static const dangerBg = Color(0xFFFFECEC);
}

/// 每种类型的小标签颜色（文字、底色）。
(Color, Color) tidyKindColors(TidyKind k) => switch (k) {
  TidyKind.talk => (FjColors.purple, const Color(0xFFEFE7FE)),
  TidyKind.finished => (const Color(0xFFC25400), const Color(0xFFFFF0E3)),
  TidyKind.screenRec => (const Color(0xFF0A6CD8), const Color(0xFFE6F1FF)),
  TidyKind.screenshot => (const Color(0xFF1E8DB5), const Color(0xFFE8F7FC)),
  TidyKind.footage || TidyKind.photo => (const Color(0xFF2E7D32), const Color(0xFFE7F6EC)),
  TidyKind.image => (const Color(0xFF9A3FC4), const Color(0xFFF6ECFB)),
  TidyKind.clip => (const Color(0xFF7A6F55), const Color(0xFFF3F0E8)),
  TidyKind.audio => (const Color(0xFFD13B6A), const Color(0xFFFDEBF1)),
};

/// “下载”“桌面”或文件夹名。
String tidyRootLabel(String root) {
  final n = p.basename(root);
  return switch (n) {
    'Downloads' || '下载' => '下载',
    'Desktop' || '桌面' => '桌面',
    _ => n,
  };
}

/// “今天晚上”“昨天下午”“12-04 上午”。
String tidyWhen(DateTime t, {DateTime? now}) {
  final today = now ?? DateTime.now();
  final d0 = DateTime(today.year, today.month, today.day), d = DateTime(t.year, t.month, t.day);
  final days = d0.difference(d).inDays;
  final day = switch (days) {
    0 => '今天',
    1 => '昨天',
    _ => '${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')} ',
  };
  return '$day${tidyDayPart(t)}';
}

/// “口播 1 · 截图 2 · 录屏 1”。
String tidyCountsText(Map<TidyKind, int> counts) =>
    [for (final e in counts.entries) '${e.key.label} ${e.value}'].join(' · ');

String _size(int bytes) => bytes >= 1e9
    ? '${(bytes / 1e9).toStringAsFixed(2)} GB'
    : bytes >= 1e6
    ? '${(bytes / 1e6).round()} MB'
    : '${(bytes / 1e3).ceil()} KB';

String _clock(double s) {
  final r = s.round();
  return '${r ~/ 60}:${(r % 60).toString().padLeft(2, '0')}';
}

class TidySheet extends StatefulWidget {
  const TidySheet({super.key, required this.controller, this.plan});

  final TidyController controller;

  /// 直接打开这一批（从“刚到的一批”卡片、拖进来的）；为 null 时先列出所有没理的。
  final TidyPlan? plan;

  @override
  State<TidySheet> createState() => _TidySheetState();
}

class _TidySheetState extends State<TidySheet> {
  TidyController get c => widget.controller;

  late TidyPlan? _plan = widget.plan;
  TidyResult? _done;
  bool _forward = true;

  /// 从列表点进来的（能返回列表）。
  late final bool _fromList = widget.plan == null;

  int get _step => _done != null ? 2 : (_plan != null ? 1 : 0);

  void _open(TidyBatch b) => setState(() {
    _forward = true;
    _plan = c.open(b);
  });

  void _back() => setState(() {
    _forward = false;
    _plan = null;
    c.close();
  });

  @override
  void dispose() {
    // 关掉面板：这批的读内容、问 AI 停下。
    c.close();
    super.dispose();
  }

  Future<void> _run() async {
    final plan = _plan;
    if (plan == null || c.moving) return;
    final r = await c.run(plan);
    if (mounted) setState(() => _done = r);
  }

  Future<void> _runAll() async {
    if (c.moving) return;
    final r = await c.runAll();
    if (mounted) setState(() => _done = r);
  }

  /// 没挪成的再试一次（关掉占着文件的软件以后）。
  Future<void> _retry() async {
    if (c.moving) return;
    final r = await c.retryFailed();
    if (!mounted || r == null) return;
    setState(() => _done = r);
    if (r.failed.isNotEmpty) showToast(context, '还有 ${r.failed.length} 个没挪成');
  }

  double _height(BuildContext context) => (MediaQuery.sizeOf(context).height - 36 - 30).clamp(300.0, 560.0);

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: c,
      builder: (context, _) => PopScope(
        canPop: !c.moving,
        child: FjDialog(
          width: 490,
          padding: const EdgeInsets.fromLTRB(20, 14, 20, 16),
          children: [
            Stack(
              clipBehavior: Clip.none,
              children: [
                SizedBox(
                  height: _height(context),
                  child: SheetSteps(
                    id: 'tidy',
                    step: _step,
                    forward: _forward,
                    children: [
                      _ListView(controller: c, onOpen: _open, onRunAll: _runAll),
                      if (_plan case final plan? when _done == null)
                        _PlanView(controller: c, plan: plan, onBack: _fromList ? _back : null, onRun: _run)
                      else
                        const SizedBox(),
                      if (_done case final r?)
                        _DoneView(controller: c, result: r, onRetry: _retry)
                      else
                        const SizedBox(),
                    ],
                  ),
                ),
                const Positioned(top: 0, right: -8, child: _CloseButton()),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

// ───────────────────────── 公用的小件 ─────────────────────────

class _CloseButton extends StatelessWidget {
  const _CloseButton();

  @override
  Widget build(BuildContext context) => Tooltip(
    message: '关闭（Esc）',
    child: Material(
      color: const Color(0xFFF2F0F7),
      shape: const CircleBorder(),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: () => Navigator.maybePop(context),
        child: const SizedBox(width: 26, height: 26, child: Icon(Icons.close_rounded, size: 16, color: FjInk.caption)),
      ),
    ),
  );
}

class _Header extends StatelessWidget {
  const _Header({required this.title, required this.sub, this.onBack});

  final String title;
  final String sub;
  final VoidCallback? onBack;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: 26,
    child: Row(
      children: [
        if (onBack != null) ...[
          InkWell(
            onTap: onBack,
            borderRadius: BorderRadius.circular(13),
            child: const SizedBox(
              width: 26,
              height: 26,
              child: Icon(Icons.chevron_left_rounded, size: 24, color: FjColors.purple),
            ),
          ),
          const SizedBox(width: 2),
        ],
        Text(title, style: FjType.label.copyWith(fontSize: 16.5, fontWeight: FontWeight.w700)),
        const SizedBox(width: 10),
        Expanded(
          child: Text(sub, maxLines: 1, overflow: TextOverflow.ellipsis, style: FjType.caption),
        ),
        const SizedBox(width: 26),
      ],
    ),
  );
}

class TidyThumb extends StatelessWidget {
  const TidyThumb(this.path, {super.key, required this.size, this.radius = 8, this.border = true});

  final String path;
  final double size;
  final double radius;
  final bool border;

  @override
  Widget build(BuildContext context) {
    final media = tidyMediaOf(path);
    final icon = Center(
      child: Icon(
        media == TidyMedia.audio ? Icons.graphic_eq_rounded : Icons.movie_outlined,
        size: size * 0.45,
        color: FjColors.purple.withValues(alpha: 0.5),
      ),
    );
    return Container(
      width: size,
      height: size,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(radius),
        border: border ? Border.all(color: const Color(0xFFE9E7F0)) : null,
      ),
      child: media == TidyMedia.audio
          ? icon
          : FutureBuilder<File?>(
              future: Thumbnails.instance.of(path),
              initialData: Thumbnails.instance.ready(path),
              builder: (context, snap) {
                final f = snap.data;
                if (f == null) return icon;
                return Image.file(f, fit: BoxFit.cover, gaplessPlayback: true, errorBuilder: (_, _, _) => icon);
              },
            ),
    );
  }
}

/// 几张缩略图叠在一起（一批的样子）。
class TidyStack extends StatelessWidget {
  const TidyStack(this.paths, {super.key, required this.size, this.step});

  final List<String> paths;
  final double size;
  final double? step;

  @override
  Widget build(BuildContext context) {
    final shown = paths.take(4).toList();
    final s = step ?? size * 0.42;
    return SizedBox(
      width: size + s * (shown.length - 1),
      height: size,
      child: Stack(
        children: [
          for (final (i, path) in shown.indexed.toList().reversed)
            Positioned(
              left: s * i,
              child: Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(9),
                  border: Border.all(color: Colors.white, width: 2),
                  boxShadow: const [BoxShadow(color: Color(0x1F000000), blurRadius: 5, offset: Offset(0, 2))],
                ),
                child: TidyThumb(path, size: size - 4, radius: 7, border: false),
              ),
            ),
        ],
      ),
    );
  }
}

class _KindChip extends StatelessWidget {
  const _KindChip(this.kind, this.count);

  final TidyKind kind;
  final int count;

  @override
  Widget build(BuildContext context) {
    final (fg, bg) = tidyKindColors(kind);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(6)),
      child: Text(
        '${kind.label} $count',
        style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: fg, height: 1.35),
      ),
    );
  }
}

class _AiTag extends StatelessWidget {
  const _AiTag(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
    decoration: BoxDecoration(color: _Tone.aiBg, borderRadius: BorderRadius.circular(5)),
    child: Text(
      text,
      style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: _Tone.look, height: 1.35),
    ),
  );
}

/// 方案底下的 AI 入口：没接时写“接上 AI，按内容起名”，接了写用的哪家。点了打开“AI 模型”设置。
class _AiEntry extends StatelessWidget {
  const _AiEntry({required this.config, required this.problem, required this.onTap});

  final ModelConfig? config;

  /// 设了 AI 却连不上的原因。
  final String? problem;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final on = config != null && problem == null;
    final label = switch (config) {
      null => '接上 AI，按内容起名',
      final c when problem != null => '${c.provider.short} 没连上',
      final c => 'AI 起名 · ${c.provider.short}',
    };
    return Tooltip(
      message: switch (config) {
        null => '截图、录屏、口播按内容起名；只把本机读出来的字发给 AI，原文件不上传',
        _ when problem != null => '$problem。点这里看看设置',
        final c => '口播开头听到的、截图录屏上的字会发给 ${c.provider.short} 起名（长串数字遮掉，原文件不上传）。点这里换一个',
      },
      child: Material(
        key: const ValueKey('tidy-ai'),
        color: on ? const Color(0xFFF4F4F6) : _Tone.aiBg,
        borderRadius: BorderRadius.circular(8),
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.auto_awesome_rounded, size: 15, color: on ? const Color(0xFF9B8FC6) : _Tone.look),
                const SizedBox(width: 5),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13.5,
                      color: on ? FjInk.body : _Tone.look,
                      fontWeight: on ? FontWeight.w400 : FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _AiNote extends StatelessWidget {
  const _AiNote(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Container(
    margin: const EdgeInsets.only(top: 6),
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
    decoration: BoxDecoration(color: _Tone.lookBg, borderRadius: BorderRadius.circular(10)),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Padding(padding: EdgeInsets.only(top: 1), child: _AiTag('AI')),
        const SizedBox(width: 8),
        Expanded(
          child: Text(text, style: const TextStyle(fontSize: 13.5, color: Color(0xFF7A4A12), height: 1.45)),
        ),
      ],
    ),
  );
}

class _Section extends StatelessWidget {
  const _Section(this.text, {this.color = _Tone.look});

  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(2, 12, 0, 6),
    child: Text(
      text,
      style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: color),
    ),
  );
}

class _Row extends StatelessWidget {
  const _Row({required this.path, required this.title, required this.sub, this.trailing});

  final String path;
  final String title;
  final String sub;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 6),
    child: Material(
      color: _Tone.card,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: const BorderSide(color: _Tone.cardLine),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: null,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: Row(
            children: [
              TidyThumb(path, size: 38),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: FjInk.title),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      sub,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 13.5, color: Color(0xFF9A98A6)),
                    ),
                  ],
                ),
              ),
              if (trailing != null) ...[const SizedBox(width: 8), trailing!],
            ],
          ),
        ),
      ),
    ),
  );
}

/// 内容放不下时中间滚动，底下淡出。
class _Scroll extends StatelessWidget {
  const _Scroll({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) => ShaderMask(
    shaderCallback: (r) => const LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      stops: [0, 0.93, 1],
      colors: [Colors.white, Colors.white, Color(0x00FFFFFF)],
    ).createShader(r),
    blendMode: BlendMode.dstIn,
    child: ListView(padding: const EdgeInsets.only(bottom: 18), children: children),
  );
}

class _Primary extends StatelessWidget {
  const _Primary(this.text, {super.key, required this.onTap});

  final String text;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => FilledButton(
    onPressed: onTap,
    style: FilledButton.styleFrom(
      backgroundColor: FjColors.purple,
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(11)),
      elevation: 3,
      shadowColor: const Color(0x666200EE),
    ),
    child: Text(text, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
  );
}

class _Secondary extends StatelessWidget {
  const _Secondary(this.text, {super.key, required this.onTap, this.compact = false});

  final String text;
  final VoidCallback? onTap;
  final bool compact;

  @override
  Widget build(BuildContext context) => TextButton(
    onPressed: onTap,
    style: TextButton.styleFrom(
      backgroundColor: onTap == null ? const Color(0xFFF4F4F6) : const Color(0xFFF3EEFF),
      foregroundColor: FjColors.purple,
      padding: EdgeInsets.symmetric(horizontal: compact ? 12 : 16, vertical: compact ? 8 : 11),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(11)),
    ),
    child: Text(
      text,
      style: TextStyle(fontSize: compact ? 13.5 : 14.5, fontWeight: FontWeight.w700),
    ),
  );
}

/// 底下一行：左边写放在哪（点了在访达里打开），右边按钮。
class _Footer extends StatelessWidget {
  const _Footer({required this.left, required this.right});

  final Widget left;
  final Widget right;

  @override
  Widget build(BuildContext context) => Column(
    children: [
      const SizedBox(height: 10),
      const Divider(height: 1, thickness: 1, color: FjInk.line),
      const SizedBox(height: 10),
      SizedBox(
        height: 40,
        child: Row(
          children: [
            Expanded(
              child: Align(alignment: Alignment.centerLeft, child: left),
            ),
            const SizedBox(width: 10),
            AnimatedSwitcher(duration: const Duration(milliseconds: 180), child: right),
          ],
        ),
      ),
    ],
  );
}

class _Place extends StatelessWidget {
  const _Place(this.path);

  final String path;

  @override
  Widget build(BuildContext context) {
    final label = '${tidyRootLabel(p.dirname(path))} / ${p.basename(path)}';
    return Tooltip(
      message: '在${DesktopPaths.fileManagerName}中打开',
      child: Material(
        color: const Color(0xFFF4F4F6),
        borderRadius: BorderRadius.circular(8),
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: () async {
            final d = Directory(path);
            await DesktopPaths.openFolder(d.existsSync() ? path : p.dirname(path));
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.folder_rounded, size: 15, color: Color(0xFF9B8FC6)),
                const SizedBox(width: 5),
                Text(label, style: const TextStyle(fontSize: 13.5, color: FjInk.body)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ───────────────────────── 所有没理的 ─────────────────────────

class _ListView extends StatelessWidget {
  const _ListView({required this.controller, required this.onOpen, required this.onRunAll});

  final TidyController controller;
  final void Function(TidyBatch) onOpen;
  final VoidCallback onRunAll;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final total = c.batches.fold(0, (s, b) => s + b.files.length);
    final roots = {for (final b in c.batches) tidyRootLabel(b.root)}.join('、');
    final kept = c.keptFolders;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _Header(title: '还没理的 ${c.batches.length} 批', sub: c.batches.isEmpty ? '' : '$total 个 · $roots'),
        const SizedBox(height: 10),
        Expanded(
          child: c.batches.isEmpty
              ? Center(child: Text('下载和桌面都理干净了', style: FjType.caption.copyWith(fontSize: 14.5)))
              : _Scroll(
                  children: [
                    for (final b in c.batches)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: Material(
                          color: _Tone.card,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10),
                            side: const BorderSide(color: _Tone.cardLine),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: InkWell(
                            onTap: c.moving ? null : () => onOpen(b),
                            child: Padding(
                              padding: const EdgeInsets.fromLTRB(8, 7, 6, 7),
                              child: Row(
                                children: [
                                  SizedBox(
                                    width: 66,
                                    child: TidyStack([for (final f in b.files) f.path], size: 40, step: 11),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          '${tidyWhen(b.start)}${tidyRootLabel(b.root) == '下载' ? '' : ' · ${tidyRootLabel(b.root)}'} · ${b.files.length} 个',
                                          style: const TextStyle(
                                            fontSize: 14,
                                            fontWeight: FontWeight.w600,
                                            color: FjInk.title,
                                          ),
                                        ),
                                        const SizedBox(height: 3),
                                        Wrap(
                                          spacing: 4,
                                          runSpacing: 3,
                                          children: [for (final e in b.counts.entries) _KindChip(e.key, e.value)],
                                        ),
                                      ],
                                    ),
                                  ),
                                  const Icon(Icons.chevron_right_rounded, color: Color(0xFFC4BED6)),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
        ),
        _Footer(
          left: Text(kept == 0 ? '' : '你建好的文件夹 $kept 个，不动', style: FjType.caption.copyWith(fontSize: 13.5)),
          right: c.moving
              ? const _Busy('正在整理…')
              : _Secondary('全部整理', key: const ValueKey('tidy-all'), onTap: c.batches.isEmpty ? null : onRunAll),
        ),
      ],
    );
  }
}

class _Busy extends StatelessWidget {
  const _Busy(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: FjColors.purple)),
      const SizedBox(width: 8),
      Text(
        text,
        style: const TextStyle(fontSize: 14, color: FjColors.purple, fontWeight: FontWeight.w600),
      ),
    ],
  );
}

// ───────────────────────── 一批的方案 ─────────────────────────

class _PlanView extends StatefulWidget {
  const _PlanView({required this.controller, required this.plan, required this.onRun, this.onBack});

  final TidyController controller;
  final TidyPlan plan;
  final VoidCallback onRun;
  final VoidCallback? onBack;

  @override
  State<_PlanView> createState() => _PlanViewState();
}

class _PlanViewState extends State<_PlanView> {
  late final _folder = TextEditingController(text: widget.plan.folder);
  bool _editing = false;
  TidyReviewState? _seen;

  TidyPlan get plan => widget.plan;

  @override
  void dispose() {
    _folder.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    // AI 复核完了：文件夹名换成它起的（你正在改的不动）。
    if (_seen != plan.review) {
      _seen = plan.review;
      if (!_editing && _folder.text != plan.folder) _folder.text = plan.folder;
    }
    final b = plan.batch;
    final names = plan.names;
    final trash = plan.trashed;
    final kept = plan.kept;
    final pairs = plan.pairs;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _Header(title: '${tidyWhen(b.start)}到的 ${b.files.length} 个', sub: tidyRootLabel(b.root), onBack: widget.onBack),
        const SizedBox(height: 10),
        _dest(),
        Expanded(
          child: _Scroll(
            children: [
              if (pairs.isNotEmpty) ...[
                const _Section('很像 · 点一下留哪个'),
                for (final pr in pairs) _PairPick(pair: pr, onChanged: () => setState(() {})),
              ],
              if (kept.isNotEmpty) ...[
                if (pairs.isNotEmpty || plan.dups.isNotEmpty)
                  _Section('理进去的 ${kept.length} 个', color: FjInk.caption)
                else
                  const SizedBox(height: 4),
                for (final f in kept)
                  _Row(
                    path: f.path,
                    title: p.basenameWithoutExtension(names[f.path]!),
                    sub: '${f.duration > 0 ? '${_clock(f.duration)} · ' : ''}原名 ${f.name}',
                  ),
              ],
              if (plan.dups.isNotEmpty) ...[
                const _Section('一模一样 · 进待删', color: FjColors.purple),
                for (final d in plan.dups)
                  _Row(
                    path: d.file.path,
                    title: d.file.name,
                    sub: '和${_where(d.same)}的 ${d.same.name} 一模一样',
                    trailing: const _Pill('待删', fg: _Tone.danger, bg: _Tone.dangerBg),
                  ),
              ],
              for (final n in plan.notes) _AiNote(n),
            ],
          ),
        ),
        _Footer(
          left: Row(
            children: [
              _Place(p.dirname(c.destFor(plan))),
              const SizedBox(width: 8),
              Flexible(
                child: _AiEntry(config: c.models.load(), problem: c.aiProblem, onTap: _pickAi),
              ),
            ],
          ),
          right: c.moving
              ? const _Busy('正在整理…')
              : _Primary(
                  trash.isEmpty
                      ? '整理 ${kept.length} 个'
                      : kept.isEmpty
                      ? '${trash.length} 个进待删'
                      : '整理 ${kept.length} 个 · ${trash.length} 个待删',
                  key: const ValueKey('tidy-run'),
                  onTap: () {
                    plan.folder = _folder.text;
                    widget.onRun();
                  },
                ),
        ),
      ],
    );
  }

  /// 接 AI、换 AI：打开和字幕校对共用的“AI 模型”设置。设好了这一批马上按内容重新起名。
  Future<void> _pickAi() async {
    final c = widget.controller;
    final config = await showModelSettingsDialog(context, c.models);
    if (!mounted) return;
    setState(() {});
    // 正在读内容、问 AI 时也算数：这次完了用新设的 AI 再来一遍。
    if (config != null) await c.review(plan);
  }

  /// 在哪：“「团子素材」里”“这一批里”“下载里”。
  String _where(TidyFile f) {
    if (plan.batch.files.contains(f)) return '这一批里';
    if (f.loose) return '${tidyRootLabel(f.root)}里';
    final rel = p.split(p.relative(p.dirname(f.path), from: f.root));
    return '「${rel.first}」里';
  }

  Widget _dest() {
    final c = widget.controller;
    final reading = plan.review == TidyReviewState.reading;
    final running = plan.review == TidyReviewState.running;
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 4, 6, 4),
      decoration: BoxDecoration(
        color: _Tone.destBg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: _editing ? FjColors.purple : _Tone.destLine),
      ),
      child: Row(
        children: [
          const Icon(Icons.folder_rounded, size: 18, color: Color(0xFF9B8FC6)),
          const SizedBox(width: 6),
          const Text('放进 整理 /', style: TextStyle(fontSize: 14, color: Color(0xFF8A82A6))),
          const SizedBox(width: 6),
          Expanded(
            child: Focus(
              onFocusChange: (v) => setState(() {
                _editing = v;
                if (!v) {
                  // 显示的就是真正会用的名字（不能用的字、和待删撞名的都换掉）。
                  plan.folder = p.basename(widget.controller.destFor(plan..folder = _folder.text));
                  plan.folderFromAi = false;
                  _folder.text = plan.folder;
                }
              }),
              child: TextField(
                key: const ValueKey('tidy-folder'),
                controller: _folder,
                maxLength: 30,
                style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700, color: FjInk.title),
                decoration: const InputDecoration(
                  isDense: true,
                  counterText: '',
                  border: InputBorder.none,
                  contentPadding: EdgeInsets.symmetric(vertical: 7),
                ),
                onSubmitted: (_) => FocusScope.of(context).unfocus(),
              ),
            ),
          ),
          if (reading && c.readTotal > 0)
            Padding(padding: const EdgeInsets.only(right: 4), child: _AiTag('在看内容 ${c.readDone}/${c.readTotal}'))
          else if (running)
            const Padding(padding: EdgeInsets.only(right: 4), child: _AiTag('AI 在起名…'))
          else if (plan.folderFromAi && !_editing)
            const Padding(padding: EdgeInsets.only(right: 4), child: _AiTag('AI 起的名'))
          else if (!_editing)
            const Padding(
              padding: EdgeInsets.only(right: 4),
              child: Icon(Icons.edit_rounded, size: 15, color: Color(0xFFB3A9D6)),
            ),
        ],
      ),
    );
  }
}

class _Pill extends StatelessWidget {
  const _Pill(this.text, {required this.fg, required this.bg});

  final String text;
  final Color fg;
  final Color bg;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
    decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(9)),
    child: Text(
      text,
      style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: fg),
    ),
  );
}

/// 很像的一对：并排两张，点哪张留哪张；下面“两个都留”。
class _PairPick extends StatelessWidget {
  const _PairPick({required this.pair, required this.onChanged});

  final TidyPair pair;
  final VoidCallback onChanged;

  @override
  Widget build(BuildContext context) {
    Widget card(TidyFile f) {
      final keep = pair.keep == null || identical(pair.keep, f);
      final chosen = identical(pair.keep, f);
      final t = f.when;
      return Expanded(
        child: GestureDetector(
          onTap: () {
            pair.keep = f;
            onChanged();
          },
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 160),
              padding: const EdgeInsets.all(6),
              decoration: BoxDecoration(
                color: chosen ? const Color(0xFFF8F4FF) : const Color(0xFFFAFAFB),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: chosen ? FjColors.purple : const Color(0xFFEEEEEE), width: 2),
                boxShadow: chosen
                    ? const [BoxShadow(color: Color(0x296200EE), blurRadius: 14, offset: Offset(0, 4))]
                    : null,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Stack(
                    children: [
                      AnimatedOpacity(
                        duration: const Duration(milliseconds: 160),
                        opacity: keep ? 1 : 0.45,
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: SizedBox(
                            height: 72,
                            width: double.infinity,
                            child: FittedBox(
                              fit: BoxFit.cover,
                              clipBehavior: Clip.hardEdge,
                              child: TidyThumb(f.path, size: 120, radius: 0, border: false),
                            ),
                          ),
                        ),
                      ),
                      Positioned(
                        left: 5,
                        top: 5,
                        child: keep
                            ? (chosen
                                  ? const _Badge('✓ 留这个', bg: FjColors.purple)
                                  : const _Badge('留着', bg: Color(0xB82B2B30)))
                            : const _Badge('进待删', bg: Color(0xB82B2B30)),
                      ),
                    ],
                  ),
                  const SizedBox(height: 5),
                  Text(
                    f.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: FjInk.title),
                  ),
                  Text(
                    '${f.duration > 0 ? '${_clock(f.duration)} · ' : ''}'
                    '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')} ${f.media == TidyMedia.photo ? '存的' : '录的'}',
                    style: const TextStyle(fontSize: 13.5, color: Color(0xFF9A98A6)),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(children: [card(pair.a), const SizedBox(width: 10), card(pair.b)]),
          Row(
            children: [
              if (pair.why case final why?) Expanded(child: _AiNote(why)) else const Spacer(),
              TextButton(
                onPressed: pair.keep == null
                    ? null
                    : () {
                        pair.keep = null;
                        onChanged();
                      },
                child: Text(
                  pair.keep == null ? '两个都留着' : '两个都留',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: pair.keep == null ? FjInk.caption : FjColors.purple,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _Badge extends StatelessWidget {
  const _Badge(this.text, {required this.bg});

  final String text;
  final Color bg;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1),
    decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(7)),
    child: Text(
      text,
      style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: Colors.white, height: 1.4),
    ),
  );
}

// ───────────────────────── 理好了 ─────────────────────────

class _DoneView extends StatefulWidget {
  const _DoneView({required this.controller, required this.result, required this.onRetry});

  final TidyController controller;
  final TidyResult result;
  final VoidCallback onRetry;

  @override
  State<_DoneView> createState() => _DoneViewState();
}

class _DoneViewState extends State<_DoneView> {
  TidyUndoResult? _undo;
  bool get _undone => _undo != null;
  bool _cleared = false;

  Future<void> _runUndo() async {
    final u = await widget.controller.undo();
    if (mounted) setState(() => _undo = u);
  }

  /// 撤销没全回去时，逐项说清楚。
  List<String> _undoNotes(TidyUndoResult u) {
    final bin = Platform.isWindows ? '回收站' : '废纸篓';
    return [
      if (u.occupied.isNotEmpty) '${u.occupied.length} 个原位置已经有同名文件，没动它（挪开后可以再撤）',
      if (u.cleared.isNotEmpty) '${u.cleared.length} 个清空时进了$bin，要的话去那里捡回来',
      if (u.missing.isNotEmpty) '${u.missing.length} 个在整理文件夹里找不到了（可能被挪走或删掉了）',
      if (u.failed.isNotEmpty) '${u.failed.length} 个挪不回去（可能正被别的软件打开）',
    ];
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final r = widget.result;
    final (trashN, trashBytes) = c.trashInfo();
    final first = r.firstKept;
    final failed = r.failed;
    final nothing = !_undone && r.moves.isEmpty && failed.isNotEmpty;
    final where = [
      tidyRootLabel(p.dirname(r.root)),
      p.basename(r.root),
      if (r.folder != r.root) p.basename(r.folder),
    ].join(' / ');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Spacer(),
        Center(
          child: TweenAnimationBuilder<double>(
            tween: Tween(begin: 0.6, end: 1),
            duration: const Duration(milliseconds: 420),
            curve: Curves.elasticOut,
            builder: (context, v, child) => Transform.scale(scale: v, child: child),
            child: Container(
              width: 52,
              height: 52,
              decoration: BoxDecoration(
                color: nothing ? const Color(0xFFE08A2E) : (_undone ? const Color(0xFFB9B4C8) : FjColors.purple),
                shape: BoxShape.circle,
                boxShadow: [
                  BoxShadow(
                    color: nothing ? const Color(0x4DE08A2E) : const Color(0x4D6200EE),
                    blurRadius: 18,
                    offset: const Offset(0, 6),
                  ),
                ],
              ),
              child: Icon(
                nothing ? Icons.priority_high_rounded : (_undone ? Icons.undo_rounded : Icons.check_rounded),
                color: Colors.white,
                size: 30,
              ),
            ),
          ),
        ),
        const SizedBox(height: 10),
        Text(
          switch (_undo) {
            null when nothing => '${failed.length} 个都没挪成，还在原处',
            null when failed.isNotEmpty => '理好了 ${r.keptCount} 个，${failed.length} 个没挪成',
            null => '理好了 ${r.keptCount} 个',
            final u when u.complete => '撤销了，文件都回到了原处',
            final u => '撤销了，${u.restored} 个回到了原处',
          },
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: FjInk.title),
        ),
        const SizedBox(height: 3),
        if (!_undone && r.keptCount > 0) Text('放进 $where', textAlign: TextAlign.center, style: FjType.caption),
        if (_undo case final u? when !u.complete)
          Column(
            key: const ValueKey('tidy-undo-note'),
            children: [
              for (final note in _undoNotes(u))
                Text(
                  note,
                  textAlign: TextAlign.center,
                  style: FjType.caption.copyWith(fontSize: 13.5, color: const Color(0xFFB45309)),
                ),
            ],
          ),
        const SizedBox(height: 14),
        if (!_undone && failed.isNotEmpty) _Failures(failed),
        if (!_undone && first != null && failed.isEmpty)
          _Row(
            path: first.to,
            title: p.basenameWithoutExtension(first.to),
            sub: '原名 ${p.basename(first.from)}${r.keptCount > 1 ? ' · 还有 ${r.keptCount - 1} 个' : ''}',
          ),
        if (!_undone && trashN > 0)
          Container(
            padding: const EdgeInsets.fromLTRB(12, 9, 9, 9),
            decoration: BoxDecoration(
              color: const Color(0xFFFAFAFB),
              borderRadius: BorderRadius.circular(11),
              border: Border.all(color: const Color(0xFFEEEEEE)),
            ),
            child: Row(
              children: [
                const Icon(Icons.delete_outline_rounded, size: 22, color: Color(0xFF9A98A6)),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '待删 $trashN 个 · ${_size(trashBytes)}',
                        style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: FjInk.title),
                      ),
                      const Text('在 整理 / 待删 里，确认没用再清空', style: TextStyle(fontSize: 13.5, color: Color(0xFF9A98A6))),
                    ],
                  ),
                ),
                _Secondary(
                  '清空待删',
                  compact: true,
                  key: const ValueKey('tidy-clear'),
                  onTap: c.moving
                      ? null
                      : () async {
                          try {
                            await c.clearTrash();
                            if (!context.mounted) return;
                            setState(() => _cleared = true);
                          } on FileSystemException catch (e) {
                            if (context.mounted) showToast(context, '${e.message}：${e.path ?? ''}');
                          }
                        },
                ),
              ],
            ),
          ),
        if (_cleared && trashN == 0 && !_undone)
          Text(
            '待删的已经进了${Platform.isWindows ? '回收站' : '废纸篓'}，还能捡回来',
            textAlign: TextAlign.center,
            style: FjType.caption.copyWith(fontSize: 13.5),
          ),
        const Spacer(flex: 2),
        _Footer(
          left: c.last == null || c.last!.moves.isEmpty
              ? const SizedBox()
              : TextButton.icon(
                  key: const ValueKey('tidy-undo'),
                  onPressed: c.moving ? null : _runUndo,
                  icon: const Icon(Icons.undo_rounded, size: 17),
                  label: Text(
                    _undone ? '再撤一次' : '撤销',
                    style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                  ),
                  style: TextButton.styleFrom(foregroundColor: FjInk.caption),
                ),
          right: _undone
              ? _Secondary('好的', onTap: () => Navigator.maybePop(context))
              : failed.isNotEmpty
              ? (c.moving
                    ? const _Busy('正在整理…')
                    : _Secondary('再试一次', key: const ValueKey('tidy-retry'), onTap: widget.onRetry))
              : _Secondary(
                  '在${DesktopPaths.fileManagerName}中显示',
                  key: const ValueKey('tidy-reveal'),
                  onTap: () => DesktopPaths.openFolder(r.folder),
                ),
        ),
      ],
    );
  }
}

/// 没挪成的：哪个文件、为什么。多了在框里往下翻。
class _Failures extends StatelessWidget {
  const _Failures(this.items);

  final List<TidyFailure> items;

  @override
  Widget build(BuildContext context) => Container(
    key: const ValueKey('tidy-failed'),
    margin: const EdgeInsets.only(bottom: 8),
    constraints: const BoxConstraints(maxHeight: 132),
    decoration: BoxDecoration(color: _Tone.lookBg, borderRadius: BorderRadius.circular(11)),
    child: ListView(
      shrinkWrap: true,
      primary: false,
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
      children: [
        for (final f in items)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 3),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  p.basename(f.task.from),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: FjInk.title),
                ),
                Text(f.reason, style: const TextStyle(fontSize: 13.5, color: _Tone.look)),
              ],
            ),
          ),
      ],
    ),
  );
}
