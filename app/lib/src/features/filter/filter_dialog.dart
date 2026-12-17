import 'dart:async';

import 'package:feijian_core/feijian_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../services/asr/asr_models.dart';
import '../../theme.dart';
import '../../widgets/asr_model_dialog.dart';
import '../../widgets/drop_sheet.dart';
import '../../widgets/fj_widgets.dart';
import '../convert/output_place.dart';
import 'filter_controller.dart';
import 'line_list_dialog.dart';

/// 面板上选的做法：[mode] 为 null 是只换补录、不剪停顿。
typedef FilterChoice = ({FilterMode? mode});

/// 过滤：找完停顿后的面板（5.34.0，和转换、觅音同一套）。
///
/// 三个模式的大按钮上直接写剪完多长、少了多少，点一下就开始；上次用的标出来；
/// 这个模式下几乎没有停顿的不能点。一批里有剪不了的（分不出停顿、没有声音、读不了）写在下面，会跳过。
/// 底下是和转换、觅音共用的“存到哪”。返回选的做法；关掉面板时为 null。
///
/// 三个按钮下面是“去口误”（5.52.0）：打开就在本机听一遍，找出说错重来的地方，三个按钮上的时长跟着变；
/// 点“看看”能一处一处看，不想剪的关掉。开没开会记住，下次拖进来接着听。
///
/// “补录”（5.53.0）：选一句重录、或者在两句之间插一句。补过以后点模式就一起换进去；不想剪停顿的点“只换补录”。
///
/// 分不出停顿的（一直在说话、背景声太大，5.55.0）照样打开面板：三个模式灰掉、写“分不出停顿”，去口误不显示，只能补录。
Future<FilterChoice?> showFilterDialog(
  BuildContext context,
  FilterScan scan, {
  required FilterController controller,
  FilterMode? last,
}) {
  return showFjDialog<FilterChoice>(
    context,
    builder: (context) => _FilterSheet(scan, controller: controller, last: last),
  );
}

/// 时长的说法（四舍五入到秒）：`4:54`。
String filterTime(double seconds) => sheetDuration(Duration(seconds: seconds.round()));

/// 从 [from] 剪到 [to] 少了多少：不到 1 分钟写“58 秒”，再长写“1:02”。两头先各自取整，和写出来的时长对得上。
String filterLess(double from, double to) {
  final s = from.round() - to.round();
  return s < 60 ? '$s 秒' : sheetDuration(Duration(seconds: s));
}

String _duration(double seconds) => filterTime(seconds);

class _FilterSheet extends StatefulWidget {
  const _FilterSheet(this.scan, {required this.controller, this.last});

  final FilterScan scan;
  final FilterController controller;
  final FilterMode? last;

  @override
  State<_FilterSheet> createState() => _FilterSheetState();
}

class _FilterSheetState extends State<_FilterSheet> {
  FilterScan get _scan => widget.scan;

  /// 三个大按钮那一行的高度：插图、名字、用途、剪完多长、少了多少。
  static const _tilesHeight = 172.0;

  FilterController get _controller => widget.controller;

  @override
  void initState() {
    super.initState();
    // 全都分不出停顿时剪不了，口误也就不找了。
    _scan.dropRetakes = FilterController.retakesOn && AsrModels.instance.ready && !_scan.onlyPatch;
    // 等面板打开的动画走完再听，不然动画会卡。
    if (_scan.dropRetakes && !_scan.listened) Timer(const Duration(milliseconds: 220), _listen);
  }

  @override
  void dispose() {
    if (_controller.listening) _controller.cancel();
    super.dispose();
  }

  /// 正在听的那一遍：刚关掉又马上打开时，等上一遍停下来再重新听。
  Future<void>? _listening;

  Future<void> _listen() async {
    final before = _listening;
    final done = Completer<void>();
    _listening = done.future;
    await before;
    try {
      if (mounted && _scan.dropRetakes) await _listenOnce();
    } finally {
      done.complete();
    }
  }

  Future<void> _listenOnce() async {
    try {
      // 停下来的（关掉了开关、关掉了面板）不用管；中途又打开的，后面排着的那一遍会接着听。
      await _controller.listen(_scan);
    } on FilterException catch (e) {
      _scan.dropRetakes = false;
      if (mounted) unawaited(showErrorDialog(context, '没听成', e.message));
    }
    if (mounted) setState(() {});
  }

  Future<void> _toggleRetakes(bool on) async {
    if (!on) {
      if (_controller.listening) _controller.cancel();
      FilterController.retakesOn = false;
      setState(() => _scan.dropRetakes = false);
      return;
    }
    if (!await ensureAsrModels(context, body: '找口误要先听懂说了什么，在这台电脑上听，声音不会上传。第一次使用要先下载识别模型，之后不用联网、不限次数。')) return;
    if (!mounted) return;
    FilterController.retakesOn = true;
    setState(() => _scan.dropRetakes = true);
    if (!_scan.listened) await _listen();
  }

  /// 去口误那一行。
  Widget _retakes() {
    final on = _scan.dropRetakes, count = _scan.retakeCount, cut = _scan.droppedCount;
    final found = on && _scan.listened;
    final hint = switch (null) {
      _ when on && !_scan.listened => '正在听 ${(_controller.listenProgress * 100).floor()}%',
      _ when found && count == 0 => '没有说错重来的',
      _ when found => cut == count ? '找到 $count 处，剪掉前一遍' : '找到 $count 处，剪 $cut 处',
      _ => '说错重来的，只留最后一遍',
    };
    if (_scan.onlyPatch) return FjOptionGroup(children: [_patches()]);
    return FjOptionGroup(
      key: const ValueKey('filter-retakes'),
      children: [
        FjOptionRow(
          icon: Icons.replay_rounded,
          title: '去口误',
          hint: hint,
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (found && count > 0) ...[
                FjRowButton(key: const ValueKey('filter-retakes-list'), label: '看看', onTap: _showRetakes),
                const SizedBox(width: 12),
              ],
              FjToggle(value: on, onChanged: _toggleRetakes),
            ],
          ),
        ),
        _patches(),
      ],
    );
  }

  /// 补录那一行：选一句重录，或者在两句之间插一句。
  Widget _patches() {
    final count = _scan.patchCount;
    return FjOptionRow(
      icon: Icons.mic_none_rounded,
      title: '补录',
      hint: count == 0
          ? '哪句说错、漏了，重新录一遍'
          : _scan.onlyPatch
          ? '补了 $count 句'
          : '补了 $count 句，选模式时一起换进去',
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          FjRowButton(key: const ValueKey('filter-patch'), label: count == 0 ? '选一句' : '看看', onTap: _showLines),
          if (count > 0) ...[
            const SizedBox(width: 8),
            FjRowButton(
              key: const ValueKey('filter-patch-only'),
              label: '只换补录',
              onTap: () => Navigator.pop(context, (mode: null)),
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _showLines() async {
    await showLineListDialog(context, _scan, controller: _controller);
    if (mounted) setState(() {});
  }

  Future<void> _showRetakes() async {
    await showFjDialog<void>(context, builder: (_) => _RetakeList(_scan));
    if (mounted) setState(() {});
  }

  Widget _files() {
    final items = _scan.items;
    final single = items.length == 1 ? items.single : null;
    final files = [
      for (final f in items)
        SheetFile(
          f.path,
          icon: f.video ? Icons.movie_outlined : Icons.graphic_eq_rounded,
          info: f.ok ? _duration(f.duration) : f.problemShort,
        ),
    ];
    if (single != null) {
      return SheetFiles(
        files: files,
        title: p.basename(single.path),
        tags: [lowerExtension(single.path).replaceFirst('.', '').toUpperCase(), _duration(single.duration)],
      );
    }
    final videos = items.where((f) => f.video).length, audios = items.length - videos;
    final bad = _scan.problems.length;
    return SheetFiles(
      files: files,
      title: [if (videos > 0) '$videos 个视频', if (audios > 0) '$audios 个音频'].join(' · '),
      tags: ['共 ${_duration(_scan.duration)}', if (bad > 0) '$bad 个剪不了'],
    );
  }

  Widget _tile(FilterMode m) {
    final waiting = _scan.dropRetakes && !_scan.listened;
    final worth = _scan.worth(m);
    final result = _scan.result(m), before = _scan.before(m);
    final (usage, gaps) = switch (m) {
      FilterMode.steady => ('网课、教学', 1),
      FilterMode.refined => ('访谈、vlog', 2),
      FilterMode.compact => ('短视频口播', 3),
    };
    return Tooltip(
      message: m.tooltip,
      waitDuration: const Duration(milliseconds: 600),
      child: SheetBigTile(
        key: ValueKey('filter-${m.name}'),
        art: SheetArt.pauses(gaps),
        title: m.shortName,
        subtitle: usage,
        tag: m == widget.last ? '上次用的' : null,
        disabled: waiting
            ? '正在听…'
            : worth
            ? null
            : _scan.onlyPatch
            ? FilterItem.unclearShort
            : '几乎没有停顿',
        extra: Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Column(
            children: [
              Text(
                _duration(result),
                style: const TextStyle(
                  fontSize: 18,
                  height: 1.2,
                  fontWeight: FontWeight.w800,
                  color: FjColors.purple,
                  fontFeatures: [FontFeature.tabularFigures()],
                ),
              ),
              Text(
                result > before ? '多 ${filterLess(result, before)}' : '少 ${filterLess(before, result)}',
                style: FjType.caption,
              ),
            ],
          ),
        ),
        onTap: () => Navigator.pop(context, (mode: m)),
      ),
    );
  }

  /// 一批里剪不了的、分不出停顿的：各最多写两个名字。
  Widget? _warning() {
    String names(List<FilterItem> list, String Function(FilterItem) what) {
      final named = list.take(2).map((f) => '“${p.basename(f.label)}”${what(f)}').join('、');
      return list.length > 2 ? '$named等 ${list.length} 个' : named;
    }

    final bad = _scan.problems, unclear = _scan.noPauses;
    final text = [
      if (bad.isNotEmpty) '${names(bad, (f) => f.problemShort ?? '')}，会跳过。',
      if (_scan.onlyPatch)
        '分不出停顿：一直在说话，或者背景声太大。补录照样能用；想剪停顿，有底噪的可以先到觅音降噪再拖进来。'
      else if (unclear.isNotEmpty)
        '${names(unclear, (_) => FilterItem.unclearShort)}，不剪停顿：补录了就只换补录，没补就跳过。背景声太大的，可以先到觅音降噪。',
    ];
    if (text.isEmpty) return null;
    return Container(
      key: const ValueKey('filter-warning'),
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(color: const Color(0xFFFFF8EC), borderRadius: BorderRadius.circular(10)),
      child: Text(text.join('\n'), style: const TextStyle(fontSize: 13.5, height: 1.5, color: Color(0xFFB26A00))),
    );
  }

  @override
  Widget build(BuildContext context) {
    return DropSheet(
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _files(),
          const SizedBox(height: 12),
          SizedBox(
            height: _tilesHeight,
            child: ListenableBuilder(
              listenable: _controller,
              builder: (context, _) =>
                  SheetGrid(columns: 3, fill: true, children: [for (final m in FilterMode.values) _tile(m)]),
            ),
          ),
          const SizedBox(height: 10),
          ListenableBuilder(listenable: _controller, builder: (context, _) => _retakes()),
          ?_warning(),
        ],
      ),
      footer: OutputPlaceRow(note: _scan.items.length > 1 ? '新建文件夹装' : '', onChanged: () => setState(() {})),
    );
  }
}

/// 说错重来的一处一处列出来：上面是剪掉的那一遍，下面是留下的；右边关掉就两遍都留。
class _RetakeList extends StatefulWidget {
  const _RetakeList(this.scan);

  final FilterScan scan;

  @override
  State<_RetakeList> createState() => _RetakeListState();
}

class _RetakeListState extends State<_RetakeList> {
  Widget _row(FilterItem item, Retake r) {
    final spared = item.isSpared(r);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 46,
            child: Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Text(
                filterTime(r.start),
                style: FjType.caption.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
              ),
            ),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  r.dropped,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: FjType.caption.copyWith(
                    fontSize: 14.5,
                    color: spared ? FjInk.title : FjInk.caption,
                    decoration: spared ? null : TextDecoration.lineThrough,
                    decorationColor: FjInk.caption,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '${r.kept}…',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: FjType.caption.copyWith(fontSize: 14.5, color: FjInk.title),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          FjToggle(value: !spared, onChanged: (cut) => setState(() => widget.scan.spare(item, r, !cut))),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final files = [
      for (final f in widget.scan.usable)
        if (f.retakes?.isNotEmpty ?? false) f,
    ];
    return FjDialog(
      width: 490,
      children: [
        const FjDialogHeader('说错重来的'),
        const SizedBox(height: 14),
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 360),
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final (i, f) in files.indexed) ...[
                  if (widget.scan.items.length > 1) ...[
                    if (i > 0) const SizedBox(height: 12),
                    SheetLabel(p.basename(f.label)),
                    const SizedBox(height: 6),
                  ],
                  FjOptionGroup(children: [for (final r in f.retakes!) _row(f, r)]),
                ],
              ],
            ),
          ),
        ),
        FjDialogActions([FjAction('好了', () => Navigator.pop(context))]),
      ],
    );
  }
}
