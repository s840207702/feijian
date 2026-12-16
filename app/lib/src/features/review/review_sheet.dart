import 'dart:io';

import 'package:feijian_core/feijian_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../services/desktop_paths.dart';
import '../../services/thumbnails.dart';
import '../../theme.dart';
import '../../widgets/asr_model_dialog.dart';
import '../../widgets/drop_sheet.dart';
import '../../widgets/fj_dialog.dart';
import '../convert/output_place.dart';
import 'review_controller.dart';

/// 审片的面板（5.36.0，你看过设计图后定的）：
///
/// * 拖进来马上弹出，一条一条审，审完的马上写结论；口播最慢，单独写进度；
/// * 每条只写结论：可以发（绿）、能修几处（紫）、要你看几处（橙），点一条看细节；
/// * 细节里只摆问题：能修的默认勾上，要你看的写时间点和原话，误报点“不算”；没问题的收成一行；
/// * 底下一个大按钮把勾上的全修好，修好后再审一遍。
///
/// 只拖一条时没有列表，直接是细节。面板高度一开始就定好，审的过程中、进出细节都不跳。
Future<void> showReviewSheet(BuildContext context, ReviewController controller) =>
    showFjDialog<void>(context, builder: (context) => ReviewSheet(controller: controller));

/// 三种结论的颜色。
abstract final class _Tone {
  static const ok = Color(0xFF2E7D32);
  static const okBg = Color(0xFFE7F6EC);
  static const fix = FjColors.purple;
  static const fixBg = Color(0xFFEFE7FE);
  static const look = Color(0xFFC25400);
  static const lookBg = Color(0xFFFFF0E3);
  static const lookCard = Color(0xFFFFF8F1);
  static const card = Color(0xFFFAF9FE);
  static const cardLine = Color(0xFFF0EDF8);
  static const muted = Color(0xFFA9A6B8);
}

class ReviewSheet extends StatefulWidget {
  const ReviewSheet({super.key, required this.controller});

  final ReviewController controller;

  @override
  State<ReviewSheet> createState() => _ReviewSheetState();
}

class _ReviewSheetState extends State<ReviewSheet> {
  ReviewController get c => widget.controller;

  /// 正在看哪一条的细节（多条时）；只拖一条时一直是那一条。
  ReviewItem? _open;
  bool _forward = true;

  bool get _single => c.items.length == 1;
  ReviewItem? get _detail => _single ? c.items.single : _open;

  void _show(ReviewItem? item) => setState(() {
    _forward = item != null;
    _open = item;
  });

  /// 面板多高：窗口放得下的最高，一开始就定好（审的过程中、进出细节都不跳），细节一屏尽量放下；
  /// 再放不下时列表和细节在中间滚动。
  double _height(BuildContext context) => (MediaQuery.sizeOf(context).height - 36 - 30).clamp(300.0, 560.0);

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: c,
      builder: (context, _) => PopScope(
        // 修的时候不能点外面关掉（要关先点“停止”）。
        canPop: !c.fixing,
        child: FjDialog(
          width: 490,
          padding: const EdgeInsets.fromLTRB(20, 14, 20, 16),
          children: [
            // 关闭按钮贴在面板右上角（离上边、右边都是 12 左右），列表和细节共用一个，不跟着翻页动。
            Stack(
              clipBehavior: Clip.none,
              children: [
                SizedBox(
                  height: _height(context),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(
                        child: SheetSteps(
                          id: 'review',
                          step: _detail == null ? 0 : 1,
                          forward: _forward,
                          children: [
                            _ListView(controller: c, onOpen: _show),
                            if (_detail != null)
                              _DetailView(controller: c, item: _detail!, onBack: _single ? null : () => _show(null))
                            else
                              const SizedBox(),
                          ],
                        ),
                      ),
                      const SizedBox(height: 10),
                      const Divider(height: 1, thickness: 1, color: FjInk.line),
                      const SizedBox(height: 10),
                      _Footer(controller: c),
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

// ───────────────────────── 列表 ─────────────────────────

class _ListView extends StatelessWidget {
  const _ListView({required this.controller, required this.onOpen});

  final ReviewController controller;
  final void Function(ReviewItem) onOpen;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final n = c.items.length;
    final (String title, String sub) = switch (c.phase) {
      ReviewPhase.reviewing || ReviewPhase.idle => ('正在审片', '${c.doneCount} / $n'),
      ReviewPhase.fixing => (
        '正在修',
        '${c.items.where((i) => i.fixStage == ReviewFixStage.done).length} / '
            '${c.items.where((i) => i.fixStage != ReviewFixStage.none).length}',
      ),
      ReviewPhase.reviewed => ('$n 条审完了', _summary(c)),
      ReviewPhase.fixed => (
        '修好了 ${c.items.where((i) => i.fixStage == ReviewFixStage.done).length} 条',
        _summary(c, after: true),
      ),
    };
    final progress = switch (c.phase) {
      ReviewPhase.reviewing || ReviewPhase.idle =>
        c.items.isEmpty
            ? 0.0
            : c.items.fold(
                    0.0,
                    (s, i) =>
                        s +
                        switch (i.stage) {
                          ReviewStage.waiting => 0.0,
                          ReviewStage.checking => 0.2,
                          ReviewStage.listening => 0.3 + 0.7 * i.progress,
                          _ => 1.0,
                        },
                  ) /
                  n,
      ReviewPhase.fixing => () {
        final todo = c.items.where((i) => i.fixStage != ReviewFixStage.none).toList();
        if (todo.isEmpty) return 0.0;
        return todo.fold(
              0.0,
              (s, i) =>
                  s +
                  switch (i.fixStage) {
                    ReviewFixStage.fixing => i.fixProgress,
                    ReviewFixStage.done || ReviewFixStage.failed => 1.0,
                    _ => 0.0,
                  },
            ) /
            todo.length;
      }(),
      _ => null,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _Header(title: title, sub: sub),
        _Bar(progress),
        const SizedBox(height: 10),
        Expanded(
          child: ListView.separated(
            padding: EdgeInsets.zero,
            itemCount: n + (c.missingModel && c.phase == ReviewPhase.reviewed ? 1 : 0),
            separatorBuilder: (_, _) => const SizedBox(height: 7),
            itemBuilder: (context, i) => i == n
                ? _ModelCard(controller: c)
                : _Row(item: c.items[i], phase: c.phase, onTap: () => onOpen(c.items[i])),
          ),
        ),
      ],
    );
  }
}

/// 标题旁边那句小字：“8 处能修 · 4 处要你看”。
String _summary(ReviewController c, {bool after = false}) {
  final failed = c.items.where((i) => i.error != null).length;
  final parts = <String>[];
  if (after) {
    final clean = c.items.where((i) => i.publishable).length,
        left = c.items.where((i) => !i.recheckMissing && i.current.fixCount > 0).length,
        look = c.items.where((i) => !i.recheckMissing && i.current.lookCount > 0).length,
        unchecked = c.items.where((i) => i.recheckMissing).length;
    if (clean > 0) parts.add('$clean 条可以发');
    if (left > 0) parts.add('$left 条还有没修的');
    if (look > 0) parts.add('$look 条要你看');
    if (unchecked > 0) parts.add('$unchecked 条修好了没复查');
  } else {
    final fix = c.fixable, look = c.lookCount;
    if (fix > 0) parts.add('$fix 处能修');
    if (look > 0) parts.add('$look 处要你看');
    if (c.items.isNotEmpty && c.items.every((i) => i.publishable)) parts.add('都可以发');
  }
  final deaf = c.items.where((i) => i.words == ReviewWords.failed).length,
      partial = c.items.where((i) => !i.recheckMissing && i.unchecked.isNotEmpty).length;
  if (failed > 0) parts.add('$failed 条读不了');
  if (partial > 0) parts.add('$partial 条没查全');
  if (c.missingModel) parts.add('口播没查');
  if (deaf > 0) parts.add('$deaf 条口播没听成');
  return parts.join(' · ');
}

class _Header extends StatelessWidget {
  const _Header({required this.title, required this.sub});

  final String title;
  final String sub;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: 26,
    child: Row(
      children: [
        Text(title, style: FjType.label.copyWith(fontSize: 16.5, fontWeight: FontWeight.w700)),
        const SizedBox(width: 10),
        Expanded(
          child: Text(sub, maxLines: 1, overflow: TextOverflow.ellipsis, style: FjType.caption),
        ),
        // 让出右上角的关闭按钮。
        const SizedBox(width: 26),
      ],
    ),
  );
}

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

/// 标题下面一条细细的进度：审的时候、修的时候有，别的时候收起来。
class _Bar extends StatelessWidget {
  const _Bar(this.value);

  final double? value;

  @override
  Widget build(BuildContext context) => AnimatedSize(
    duration: const Duration(milliseconds: 200),
    child: value == null
        ? const SizedBox(width: double.infinity)
        : Padding(
            padding: const EdgeInsets.only(top: 6),
            child: TweenAnimationBuilder<double>(
              tween: Tween(end: value!.clamp(0.0, 1.0)),
              duration: const Duration(milliseconds: 300),
              curve: Curves.easeOutCubic,
              builder: (_, v, _) => ClipRRect(
                borderRadius: BorderRadius.circular(2),
                child: LinearProgressIndicator(
                  value: v,
                  minHeight: 4,
                  color: FjColors.purple,
                  backgroundColor: const Color(0xFFEEEAF8),
                ),
              ),
            ),
          ),
  );
}

/// 列表里的一条：缩略图、名字、一句状态，右边是结论。
class _Row extends StatefulWidget {
  const _Row({required this.item, required this.phase, required this.onTap});

  final ReviewItem item;
  final ReviewPhase phase;
  final VoidCallback onTap;

  @override
  State<_Row> createState() => _RowState();
}

class _RowState extends State<_Row> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final tappable = item.stage != ReviewStage.waiting && item.stage != ReviewStage.checking && item.error == null;
    return MouseRegion(
      cursor: tappable ? SystemMouseCursors.click : MouseCursor.defer,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: tappable ? widget.onTap : null,
        child: AnimatedContainer(
          key: ValueKey('review-row-${item.path}'),
          duration: const Duration(milliseconds: 140),
          height: 61,
          padding: const EdgeInsets.symmetric(horizontal: 9),
          decoration: BoxDecoration(
            color: _hover && tappable ? const Color(0xFFF3EEFF) : _Tone.card,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: _hover && tappable ? const Color(0xFFDCCFFB) : _Tone.cardLine),
          ),
          child: Row(
            children: [
              _Thumb(item.path, size: 44),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: FjInk.title),
                    ),
                    const SizedBox(height: 3),
                    _RowStatus(item: item),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              AnimatedSwitcher(
                duration: const Duration(milliseconds: 220),
                child: KeyedSubtree(
                  key: ValueKey(_verdictKey(item)),
                  child: _Verdict(item: item),
                ),
              ),
              SizedBox(
                width: 18,
                child: tappable ? const Icon(Icons.chevron_right_rounded, size: 18, color: Color(0xFFC4BED6)) : null,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

String _verdictKey(ReviewItem i) =>
    '${i.stage.name}-${i.current.fixCount}-${i.current.lookCount}-${i.fixStage.name}-${i.error != null}';

/// 名字下面那句：排队、在查、在听口播 62%、竖屏 · 5:05、已修好 → 名字_审过.mov。
class _RowStatus extends StatelessWidget {
  const _RowStatus({required this.item});

  final ReviewItem item;

  @override
  Widget build(BuildContext context) {
    const style = TextStyle(fontSize: 13.5, color: FjInk.caption, height: 1.3);
    Widget line(String text, {Color? color, bool spin = false}) => Row(
      children: [
        if (spin) ...[const _Spinner(), const SizedBox(width: 6)],
        Flexible(
          child: Text(
            text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: color == null ? style : style.copyWith(color: color),
          ),
        ),
      ],
    );
    switch (item.fixStage) {
      case ReviewFixStage.waiting:
        return line('等着修');
      case ReviewFixStage.fixing:
        return line('正在修 … ${(item.fixProgress * 100).round()}%', spin: true);
      case ReviewFixStage.done:
        final rest = item.current.fixCount + item.current.lookCount;
        return line(
          item.recheckMissing
              ? '已修好 → ${p.basename(item.output!)}（没能再查一遍）'
              : rest > 0
              ? '已修好 ${item.chosen.length} 处 · 还剩 $rest 处'
              : item.unchecked.isNotEmpty
              ? '已修好 → ${p.basename(item.output!)}（没能再查全）'
              : '已修好 → ${p.basename(item.output!)}',
          color: item.recheckMissing || rest > 0 || item.unchecked.isNotEmpty ? FjInk.caption : _Tone.ok,
        );
      case ReviewFixStage.failed:
        return line(item.fixError ?? '没修成', color: FjInk.danger);
      case ReviewFixStage.none:
    }
    return switch (item.stage) {
      ReviewStage.waiting => line('排队'),
      ReviewStage.checking => line('在查声音和画面…', spin: true),
      ReviewStage.listening => line(
        item.progress > 0 ? '在听口播 … ${(item.progress * 100).round()}%' : '等着听口播',
        spin: item.progress > 0,
      ),
      ReviewStage.failed => line(item.error ?? '读不了', color: FjInk.warning),
      ReviewStage.done => line(item.meta),
    };
  }
}

/// 右边的结论小签。
class _Verdict extends StatelessWidget {
  const _Verdict({required this.item});

  final ReviewItem item;

  @override
  Widget build(BuildContext context) {
    if (item.error != null || item.stage == ReviewStage.waiting || item.stage == ReviewStage.checking) {
      return item.stage == ReviewStage.waiting
          ? const _Chip('排队', fg: _Tone.muted, bg: Color(0xFFF2F2F4))
          : const SizedBox();
    }
    // 能不能发只看 [ReviewItem.publishable]：能修的没勾、口播没查完、修完没复查的都不写“可以发”（审查 R08）。
    if (item.publishable) return const _Chip('✓ 可以发', fg: _Tone.ok, bg: _Tone.okBg);
    // 修好了但没能再审：手里的还是原片的问题，不能说“还有几处没修”。
    if (item.recheckMissing) return const _Chip('修好了，没复查', fg: FjInk.caption, bg: Color(0xFFF2F2F4));
    final issues = item.current;
    final fixed = item.fixStage == ReviewFixStage.done;
    final fix = issues.fixCount;
    final look = issues.lookCount;
    if (fix == 0 && look == 0) {
      const muted = Color(0xFFF2F2F4);
      return switch (item) {
        _ when item.unchecked.isNotEmpty => const _Chip('没查全', fg: _Tone.look, bg: _Tone.lookBg),
        _ when item.words == ReviewWords.noModel => const _Chip('口播没查', fg: FjInk.caption, bg: muted),
        _ when item.words == ReviewWords.failed => const _Chip('口播没听成', fg: _Tone.look, bg: _Tone.lookBg),
        _ => const SizedBox(),
      };
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (fix > 0) _Chip(fixed ? '还有 $fix 处没修' : '能修 $fix', fg: _Tone.fix, bg: _Tone.fixBg),
        if (fix > 0 && look > 0) const SizedBox(width: 5),
        if (look > 0) _Chip('要你看 $look', fg: _Tone.look, bg: _Tone.lookBg),
      ],
    );
  }
}

class _Chip extends StatelessWidget {
  const _Chip(this.text, {required this.fg, required this.bg});

  final String text;
  final Color fg;
  final Color bg;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
    decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(99)),
    child: Text(
      text,
      style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: fg, height: 1.35),
    ),
  );
}

class _Spinner extends StatelessWidget {
  const _Spinner();

  @override
  Widget build(BuildContext context) => const SizedBox(
    width: 11,
    height: 11,
    child: CircularProgressIndicator(strokeWidth: 2, color: FjColors.purple, backgroundColor: Color(0xFFE2D8FB)),
  );
}

class _Thumb extends StatelessWidget {
  const _Thumb(this.path, {required this.size});

  final String path;
  final double size;

  @override
  Widget build(BuildContext context) {
    final icon = Center(
      child: Icon(Icons.movie_outlined, size: size * 0.45, color: FjColors.purple.withValues(alpha: 0.5)),
    );
    return Container(
      width: size,
      height: size,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0xFFE9E7F0)),
      ),
      child: FutureBuilder<File?>(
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

// ───────────────────────── 细节 ─────────────────────────

class _DetailView extends StatelessWidget {
  const _DetailView({required this.controller, required this.item, this.onBack});

  final ReviewController controller;
  final ReviewItem item;
  final VoidCallback? onBack;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final fixed = item.fixStage == ReviewFixStage.done;
    final issues = item.current;
    final fixes = fixed ? issues.where((i) => i.fixable).toList() : item.issues.where((i) => i.fixable).toList();
    final looks = issues.where((i) => i.level == ReviewLevel.look).toList();
    final infos = issues.where((i) => i.level == ReviewLevel.info).toList();
    final checking = item.stage == ReviewStage.waiting || item.stage == ReviewStage.checking;
    final editable = !fixed && (c.phase == ReviewPhase.reviewed || c.phase == ReviewPhase.reviewing);

    final body = <Widget>[
      if (checking)
        const _Loading('在查声音和画面…')
      else if (item.error != null)
        _Card(
          tone: _Tone.lookCard,
          child: _Text(item.error!, color: _Tone.look),
        )
      else ...[
        if (fixed) ...[
          _Card(
            tone: _Tone.okBg,
            child: _Text('✓ 已修好 ${item.chosen.length} 处 → ${p.basename(item.output!)}', color: _Tone.ok, strong: true),
          ),
          const SizedBox(height: 4),
        ],
        if (item.fixStage == ReviewFixStage.failed)
          _Card(
            tone: const Color(0xFFFFF1F0),
            child: _Text(item.fixError ?? '没修成', color: FjInk.danger),
          ),
        if (fixes.isNotEmpty) ...[
          _Section('能一键修 · ${fixes.length}', color: _Tone.fix),
          _Group(
            tone: _Tone.card,
            children: [
              for (final i in fixes)
                _FixRow(
                  issue: i,
                  on: !item.off.contains(i.kind),
                  onTap: editable ? () => c.toggle(item, i.kind) : null,
                ),
            ],
          ),
        ],
        if (looks.isNotEmpty || item.words == ReviewWords.noModel || item.stage == ReviewStage.listening) ...[
          _Section('要你看看${looks.isEmpty ? '' : ' · ${looks.length}'}', color: _Tone.look),
          if (looks.any((i) => i.kind != ReviewKind.words))
            _Group(
              tone: _Tone.lookCard,
              children: [
                for (final i in looks.where((i) => i.kind != ReviewKind.words))
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [_Text(i.title, strong: true), _Text(i.detail, small: true)],
                    ),
                  ),
              ],
            ),
          for (final i in looks.where((i) => i.kind == ReviewKind.words))
            _WordsCard(issue: i, onIgnore: c.busy ? null : c.ignore),
          if (item.stage == ReviewStage.listening)
            _Card(
              tone: _Tone.card,
              child: Row(
                children: [
                  const _Spinner(),
                  const SizedBox(width: 8),
                  _Text(item.progress > 0 ? '在听口播，找敏感说法 … ${(item.progress * 100).round()}%' : '等着听口播…', small: true),
                ],
              ),
            ),
          if (item.words == ReviewWords.noModel) _ModelCard(controller: c),
        ],
        if (item.reviewed && item.unchecked.isNotEmpty)
          _Card(
            tone: _Tone.lookCard,
            child: _Text('${reviewCheckNames(item.unchecked)}没查成，不知道有没有问题，发之前自己看一眼', small: true),
          ),
        if (item.words == ReviewWords.failed)
          const _Card(tone: _Tone.card, child: _Text('口播没听成，这条的敏感说法没查', small: true)),
        if (item.reviewed) _Passed(item: item),
        for (final i in infos)
          Padding(padding: const EdgeInsets.fromLTRB(2, 4, 0, 0), child: _Text('${i.title}：${i.detail}', small: true)),
      ],
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          height: 42,
          child: Row(
            children: [
              if (onBack != null) ...[
                Tooltip(
                  message: '返回',
                  child: Material(
                    color: const Color(0xFFF2F0F7),
                    shape: const CircleBorder(),
                    child: InkWell(
                      customBorder: const CircleBorder(),
                      onTap: onBack,
                      child: const SizedBox(
                        width: 26,
                        height: 26,
                        child: Icon(Icons.chevron_left_rounded, size: 19, color: FjInk.body),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 9),
              ],
              _Thumb(item.path, size: 38),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: FjInk.title),
                    ),
                    Text(_detailMeta(item), maxLines: 1, overflow: TextOverflow.ellipsis, style: FjType.caption),
                  ],
                ),
              ),
              const SizedBox(width: 26),
            ],
          ),
        ),
        if (onBack == null && controller.busy) ...[
          _Bar(
            controller.fixing
                ? item.fixProgress
                : switch (item.stage) {
                    ReviewStage.waiting => 0.0,
                    ReviewStage.checking => 0.2,
                    ReviewStage.listening => 0.3 + 0.7 * item.progress,
                    _ => 1.0,
                  },
          ),
        ],
        const SizedBox(height: 6),
        Expanded(
          child: _Fade(
            child: ListView(padding: const EdgeInsets.only(bottom: 6), children: body),
          ),
        ),
      ],
    );
  }
}

String _detailMeta(ReviewItem item) {
  final m = item.media;
  if (m == null) return '';
  final size = (() {
    try {
      final b = File(item.path).lengthSync();
      return b >= 1 << 30
          ? '${(b / (1 << 30)).toStringAsFixed(1)} GB'
          : '${(b / (1 << 20)).toStringAsFixed(b < 10 << 20 ? 1 : 0)} MB';
    } on FileSystemException {
      return null;
    }
  })();
  return [item.meta, ?size].join(' · ');
}

/// 底下淡出：下面还有内容时才淡出，告诉人可以滚；到底了或一屏放得下就不淡。
class _Fade extends StatefulWidget {
  const _Fade({required this.child});

  final Widget child;

  @override
  State<_Fade> createState() => _FadeState();
}

class _FadeState extends State<_Fade> {
  bool _more = false;

  bool _update(ScrollMetrics m) {
    final more = m.extentAfter > 1;
    if (more != _more) setState(() => _more = more);
    return false;
  }

  @override
  Widget build(BuildContext context) => NotificationListener<ScrollMetricsNotification>(
    onNotification: (n) => _update(n.metrics),
    child: NotificationListener<ScrollNotification>(
      onNotification: (n) => _update(n.metrics),
      child: ShaderMask(
        blendMode: BlendMode.dstIn,
        shaderCallback: (r) => LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Colors.black, Colors.black, _more ? Colors.transparent : Colors.black],
          stops: const [0, 0.93, 1],
        ).createShader(r),
        child: widget.child,
      ),
    ),
  );
}

class _Loading extends StatelessWidget {
  const _Loading(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 80),
    child: Column(
      children: [
        const SizedBox(
          width: 26,
          height: 26,
          child: CircularProgressIndicator(strokeWidth: 2.6, color: FjColors.purple),
        ),
        const SizedBox(height: 12),
        Text(text, style: FjType.caption),
      ],
    ),
  );
}

class _Section extends StatelessWidget {
  const _Section(this.text, {required this.color});

  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(2, 8, 0, 5),
    child: Text(
      text,
      style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: color),
    ),
  );
}

class _Card extends StatelessWidget {
  const _Card({required this.tone, required this.child});

  final Color tone;
  final Widget child;

  @override
  Widget build(BuildContext context) => Container(
    margin: const EdgeInsets.only(bottom: 6),
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
    decoration: BoxDecoration(color: tone, borderRadius: BorderRadius.circular(11)),
    child: child,
  );
}

/// 一组同类的问题收进一张卡片，一处一行，行之间一条白缝。
class _Group extends StatelessWidget {
  const _Group({required this.tone, required this.children});

  final Color tone;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Container(
    margin: const EdgeInsets.only(bottom: 6),
    clipBehavior: Clip.antiAlias,
    decoration: BoxDecoration(color: tone, borderRadius: BorderRadius.circular(11)),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (i, w) in children.indexed) ...[if (i > 0) Container(height: 1.5, color: Colors.white), w],
      ],
    ),
  );
}

class _Text extends StatelessWidget {
  const _Text(this.text, {this.color, this.strong = false, this.small = false});

  final String text;
  final Color? color;
  final bool strong;
  final bool small;

  @override
  Widget build(BuildContext context) => Text(
    text,
    style: TextStyle(
      fontSize: small ? 13.5 : 14.5,
      height: 1.38,
      fontWeight: strong ? FontWeight.w600 : FontWeight.w400,
      color: color ?? (small ? FjInk.caption : FjInk.title),
    ),
  );
}

/// 能修的一处：勾选框、标题、一句说明 → 怎么修。
class _FixRow extends StatelessWidget {
  const _FixRow({required this.issue, required this.on, this.onTap});

  final ReviewIssue issue;
  final bool on;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Material(
    color: on ? Colors.transparent : const Color(0xFFF4F4F6),
    child: InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 140),
                width: 18,
                height: 18,
                decoration: BoxDecoration(
                  color: on ? FjColors.purple : Colors.white,
                  borderRadius: BorderRadius.circular(5),
                  border: Border.all(color: on ? FjColors.purple : const Color(0xFFCFCBDB), width: 1.5),
                ),
                child: on ? const Icon(Icons.check_rounded, size: 14, color: Colors.white) : null,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _Text(issue.title, strong: true, color: on ? null : FjInk.caption),
                  _Text(issue.action == null ? issue.detail : '${issue.detail} → ${issue.action}', small: true),
                ],
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

/// 口播里的敏感说法：每处一行，时间点、原话（标出那个词）、哪一类、“不算”。
class _WordsCard extends StatelessWidget {
  const _WordsCard({required this.issue, this.onIgnore});

  final ReviewIssue issue;
  final Future<void> Function(String word)? onIgnore;

  @override
  Widget build(BuildContext context) => _Card(
    tone: _Tone.lookCard,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _Text(issue.title, strong: true),
        const SizedBox(height: 2),
        for (final h in issue.hits)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 2.5),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  margin: const EdgeInsets.only(top: 1),
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                  decoration: BoxDecoration(color: const Color(0xFFFFE6CF), borderRadius: BorderRadius.circular(6)),
                  child: Text(
                    reviewClock(h.at),
                    style: const TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                      color: _Tone.look,
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(child: _Quote(hit: h)),
                if (onIgnore != null)
                  Tooltip(
                    message: '“${h.word}”不算敏感词，以后不再报',
                    child: InkWell(
                      borderRadius: BorderRadius.circular(6),
                      onTap: () => onIgnore!(h.word),
                      child: const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                        child: Text('不算', style: TextStyle(fontSize: 13.5, color: FjInk.caption)),
                      ),
                    ),
                  ),
              ],
            ),
          ),
      ],
    ),
  );
}

/// 原话，敏感的词标出来，后面跟着是哪一类。
class _Quote extends StatelessWidget {
  const _Quote({required this.hit});

  final ReviewWordHit hit;

  @override
  Widget build(BuildContext context) {
    final s = hit.sentence.replaceAll(RegExp(r'[，。、；：,.;:]+$'), '');
    final i = s.toLowerCase().indexOf(hit.word.toLowerCase());
    const base = TextStyle(fontSize: 14, height: 1.45, color: FjInk.body);
    return Text.rich(
      TextSpan(
        style: base,
        children: [
          const TextSpan(text: '「'),
          if (i < 0)
            TextSpan(text: s)
          else ...[
            TextSpan(text: s.substring(0, i)),
            TextSpan(
              text: s.substring(i, i + hit.word.length),
              style: const TextStyle(
                fontWeight: FontWeight.w700,
                color: _Tone.look,
                backgroundColor: Color(0xFFFFE6CF),
              ),
            ),
            TextSpan(text: s.substring(i + hit.word.length)),
          ],
          const TextSpan(text: '」'),
          TextSpan(
            text: '  ${hit.kind.label}',
            style: const TextStyle(fontSize: 13.5, color: Color(0xFFB07A4A)),
          ),
        ],
      ),
    );
  }
}

/// 识别模型还没下载：口播没查，点一下下载并补听。
class _ModelCard extends StatelessWidget {
  const _ModelCard({required this.controller});

  final ReviewController controller;

  @override
  Widget build(BuildContext context) => _Card(
    tone: _Tone.card,
    child: Row(
      children: [
        const Expanded(child: _Text('口播还没查：要先下载识别模型（和字幕页同一个，下载一次就行）', small: true)),
        const SizedBox(width: 8),
        TextButton(
          onPressed: controller.busy
              ? null
              : () async {
                  if (await ensureAsrModels(context, models: controller.models)) await controller.listenAgain();
                },
          child: const Text('下载并查口播', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700)),
        ),
      ],
    ),
  );
}

/// 没问题的收成一行：“✓ 声音、开头结尾、画面、文件信息都没问题”。
class _Passed extends StatelessWidget {
  const _Passed({required this.item});

  final ReviewItem item;

  @override
  Widget build(BuildContext context) {
    final kinds = item.current.where((i) => i.level != ReviewLevel.info).map((i) => i.kind).toSet();
    final m = item.media;
    bool none(Set<ReviewKind> ks) => kinds.intersection(ks).isEmpty;
    final ok = [
      if (m != null &&
          m.hasAudio &&
          !item.unchecked.contains(ReviewCheck.sound) &&
          none({ReviewKind.loud, ReviewKind.quiet, ReviewKind.peak, ReviewKind.uneven, ReviewKind.noSound}))
        '声音',
      if (item.unchecked.isEmpty &&
          none({
            ReviewKind.headSilence,
            ReviewKind.earlyPause,
            ReviewKind.headBlack,
            ReviewKind.headFreeze,
            ReviewKind.tailBlack,
            ReviewKind.tailFreeze,
          }))
        '开头结尾',
      if (m != null && m.hasVideo && none({ReviewKind.hdr, ReviewKind.lowQuality, ReviewKind.lowFps})) '画面',
      if (none({ReviewKind.platformMark, ReviewKind.location})) '文件信息',
      if (item.words == ReviewWords.done && none({ReviewKind.words})) '口播',
    ];
    if (ok.isEmpty) return const SizedBox();
    final all = item.publishable;
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 6, 0, 0),
      child: _Text(all ? '✓ ${ok.join('、')}都没问题，可以发' : '✓ ${ok.join('、')}没问题', color: _Tone.ok, small: true),
    );
  }
}

// ───────────────────────── 底下一行 ─────────────────────────

class _Footer extends StatelessWidget {
  const _Footer({required this.controller});

  final ReviewController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    Widget stop() => TextButton(
      onPressed: c.cancel,
      child: const Text(
        '停止',
        style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: FjColors.purple),
      ),
    );
    final right = switch (c.phase) {
      ReviewPhase.reviewing || ReviewPhase.fixing || ReviewPhase.idle => stop(),
      ReviewPhase.reviewed when c.busy => stop(),
      ReviewPhase.reviewed =>
        c.fixCount > 0
            ? _Primary('修好 ${c.fixCount} 处', onTap: c.fix, key: const ValueKey('review-fix'))
            : _Secondary(
                c.fixable > 0 ? '一处都没勾' : '好的',
                onTap: c.fixable > 0 ? null : () => Navigator.maybePop(context),
              ),
      ReviewPhase.fixed => _Secondary(
        '在${DesktopPaths.fileManagerName}中显示',
        key: const ValueKey('review-reveal'),
        onTap: () async {
          final t = c.revealTarget;
          if (t == null) return;
          if (FileSystemEntity.isDirectorySync(t)) {
            await DesktopPaths.openFolder(t);
          } else {
            await DesktopPaths.revealFile(t);
          }
        },
      ),
    };
    return SizedBox(
      height: 40,
      child: Row(
        children: [
          Expanded(
            child: IgnorePointer(
              ignoring: c.busy,
              child: OutputPlaceRow(note: c.phase == ReviewPhase.reviewed && c.fixCount > 0 ? '原视频不动，另存一份' : ''),
            ),
          ),
          const SizedBox(width: 10),
          AnimatedSwitcher(duration: const Duration(milliseconds: 180), child: right),
        ],
      ),
    );
  }
}

class _Primary extends StatelessWidget {
  const _Primary(this.text, {super.key, required this.onTap});

  final String text;
  final VoidCallback onTap;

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
  const _Secondary(this.text, {super.key, required this.onTap});

  final String text;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => TextButton(
    onPressed: onTap,
    style: TextButton.styleFrom(
      backgroundColor: onTap == null ? const Color(0xFFF4F4F6) : const Color(0xFFF3EEFF),
      foregroundColor: FjColors.purple,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(11)),
    ),
    child: Text(text, style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700)),
  );
}
