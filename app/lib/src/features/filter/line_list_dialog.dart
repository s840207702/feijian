import 'dart:async';

import 'package:feijian_core/feijian_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../services/asr/asr_models.dart';
import '../../services/audio_preview.dart';
import '../../theme.dart';
import '../../widgets/asr_model_dialog.dart';
import '../../widgets/drop_sheet.dart';
import '../../widgets/fj_widgets.dart';
import '../../widgets/focus_tap.dart';
import '../../widgets/toast.dart';
import '../record/record_controller.dart';
import '../record/record_dialog.dart';
import 'filter_controller.dart';

/// 补录：选要重录的那一句（5.53.0）。
///
/// 先在本机听一遍（和去口误共用，听过的不重听），一句一行列出来：点一句是重录它；鼠标停在两句之间出现“插一句”。
/// 识别模型没下载、也不想下载的，可以直接写时间点插一句。补过的那句标出来，能试听、能撤掉。
Future<void> showLineListDialog(BuildContext context, FilterScan scan, {required FilterController controller}) {
  return showFjDialog<void>(context, builder: (_) => _LineList(scan, controller: controller));
}

class _LineList extends StatefulWidget {
  const _LineList(this.scan, {required this.controller});

  final FilterScan scan;
  final FilterController controller;

  @override
  State<_LineList> createState() => _LineListState();
}

class _LineListState extends State<_LineList> {
  FilterController get _c => widget.controller;
  late FilterItem _item = widget.scan.usable.first;
  final _time = TextEditingController();
  bool _mine = false;
  AudioPreview? _player;
  LinePatch? _playing;
  int _playRound = 0;

  /// 听了但没听成（模型读不了、识别出错）：不再一直显示“正在听”，可以再听一次或按时间插。
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    if (AsrModels.instance.ready && !widget.scan.listened) {
      // 等面板打开的动画走完再听，不然动画会卡。
      Timer(const Duration(milliseconds: 220), _listen);
    }
  }

  @override
  void dispose() {
    if (_mine && _c.listening) _c.cancel();
    _player?.stop();
    _time.dispose();
    super.dispose();
  }

  Future<void> _listen() async {
    // 去口误那边正在听：等它听完，用同一份。
    while (mounted && _c.listening) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (!mounted || widget.scan.listened) return setStateIfMounted();
    _mine = true;
    _failed = false;
    try {
      if (!await _c.listen(widget.scan) && mounted && !widget.scan.listened) _failed = true;
    } on FilterException catch (e) {
      _failed = true;
      if (mounted) unawaited(showErrorDialog(context, '没听成', e.message));
    }
    _mine = false;
    setStateIfMounted();
  }

  void setStateIfMounted() {
    if (mounted) setState(() {});
  }

  Future<void> _download() async {
    final ok = await ensureAsrModels(context, body: '要一句句列出来，得先听懂说了什么。在这台电脑上听，声音不会上传。第一次使用要先下载识别模型，之后不用联网、不限次数。');
    if (!ok || !mounted) return;
    setState(() {});
    await _listen();
  }

  Future<void> _record(PatchTarget target) async {
    _stop();
    // 补过的 WAV 挪走了也不重用它的名字：不然两处会放同一句（5.54.6）。
    bool used(String f) => widget.scan.items.any((i) => i.patches.any((x) => p.equals(x.path, f)));
    final made = await showRecordDialog(context, engine: _c.engine, target: target, taken: used);
    if (made == null || !mounted) return;
    setState(() => _item.addPatch(LinePatch(target, made.path, made.seconds)));
  }

  void _stop() {
    _playRound++;
    _player?.stop();
    _player = null;
    _playing = null;
  }

  Future<void> _play(LinePatch patch) async {
    final again = _playing == patch;
    setState(_stop);
    if (again) return;
    final round = _playRound;
    final player = await AudioPreview.start(patch.path, seconds: patch.seconds);
    // 连点两下：只放最后一下的。
    if (!mounted || round != _playRound) {
      player.stop();
      return;
    }
    setState(() {
      _player = player;
      _playing = patch;
    });
    final ok = await player.done;
    if (!mounted || _player != player) return;
    setState(_stop);
    if (!ok) showToast(context, '放不出声音，文件可能挪走了');
  }

  void _undo(LinePatch patch) {
    if (_playing == patch) _stop();
    setState(() => _item.removePatch(patch));
  }

  /// 补过的：试听、撤掉。
  Widget _patched(LinePatch patch) {
    Widget button(IconData icon, String label, VoidCallback onTap) => Tooltip(
      message: label,
      child: FocusTap(
        onTap: onTap,
        label: label,
        builder: (context, hover, focused) => Container(
          width: 30,
          height: 30,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: hover ? const Color(0xFFDCCBFF) : const Color(0xFFEFE6FF),
            border: Border.all(color: focused ? FjColors.purple : Colors.transparent, width: 1.5),
          ),
          child: Icon(icon, size: 19, color: FjColors.purple),
        ),
      ),
    );
    final playing = _playing == patch;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        button(
          playing ? Icons.stop_rounded : Icons.play_arrow_rounded,
          playing ? '停' : '听补录的',
          () => unawaited(_play(patch)),
        ),
        const SizedBox(width: 6),
        button(Icons.undo_rounded, '撤掉，用回原来的', () => _undo(patch)),
      ],
    );
  }

  Widget _tag(String text) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
    decoration: BoxDecoration(color: const Color(0xFFEFE6FF), borderRadius: BorderRadius.circular(6)),
    child: Text(
      text,
      style: const TextStyle(fontSize: 13.5, height: 1.3, fontWeight: FontWeight.w700, color: FjColors.purple),
    ),
  );

  Widget _row({
    required Key key,
    required double time,
    required Widget body,
    required LinePatch? patch,
    VoidCallback? onTap,
  }) => FocusTap(
    key: key,
    onTap: onTap,
    builder: (context, hover, focused) => AnimatedContainer(
      duration: const Duration(milliseconds: 120),
      constraints: const BoxConstraints(minHeight: 42),
      padding: const EdgeInsets.fromLTRB(12, 5, 8, 5),
      decoration: BoxDecoration(
        color: patch != null ? const Color(0xFFF8F4FF) : (hover ? const Color(0xFFF3F1F8) : Colors.transparent),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: focused ? FjColors.purple : Colors.transparent, width: 1.5),
      ),
      child: Row(
        children: [
          // 补没补过，文字能占的宽度都一样：不会补完一句就折成两行，把下面的往下顶。
          SizedBox(
            width: 60,
            child: Align(
              alignment: Alignment.centerLeft,
              child: patch != null
                  ? _tag(patch.target.insert ? '已插入' : '已补录')
                  : Text(
                      filterTimeOf(time),
                      style: FjType.caption.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                    ),
            ),
          ),
          Expanded(child: body),
          const SizedBox(width: 10),
          SizedBox(
            width: 66,
            child: Align(
              alignment: Alignment.centerRight,
              child: patch != null
                  ? _patched(patch)
                  : AnimatedOpacity(
                      duration: const Duration(milliseconds: 120),
                      opacity: hover || focused ? 1 : 0,
                      child: const Padding(
                        padding: EdgeInsets.only(right: 6),
                        child: Icon(Icons.mic_none_rounded, size: 20, color: FjColors.purple),
                      ),
                    ),
            ),
          ),
        ],
      ),
    ),
  );

  Widget _line(TranscriptLine l, PatchTarget target) {
    final patch = _item.patchAt(target.start, target.end);
    return _row(
      key: ValueKey('line-${l.no}'),
      time: l.start,
      patch: patch,
      onTap: () => unawaited(_record(target)),
      body: Text(
        l.fullText,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: FjType.body.copyWith(fontSize: 15, height: 1.45, color: FjInk.title),
      ),
    );
  }

  Widget _inserted(LinePatch patch) => _row(
    key: ValueKey('insert-${patch.target.start}'),
    time: patch.target.start,
    patch: patch,
    body: Text(
      '${filterTimeOf(patch.target.start)} 处，${takeLength(patch.seconds)}',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: FjType.body.copyWith(fontSize: 15, height: 1.45, color: FjInk.body),
    ),
  );

  /// 两句之间：平时只是一条缝，鼠标停上去出现“插一句”。
  Widget _gap(PatchTarget target) {
    final at = target.start;
    final patch = _item.patchAt(at, at);
    if (patch != null) return _inserted(patch);
    return FocusTap(
      key: ValueKey('gap-${at.toStringAsFixed(2)}'),
      onTap: () => unawaited(_record(target)),
      label: '在这里插一句',
      builder: (context, hover, focused) => SizedBox(
        height: 14,
        child: OverflowBox(
          maxHeight: 20,
          child: AnimatedOpacity(
            duration: const Duration(milliseconds: 120),
            opacity: hover || focused ? 1 : 0,
            child: Row(
              children: [
                const SizedBox(width: 12),
                const Expanded(child: Divider(height: 1, color: Color(0xFFC9B5F2))),
                Container(
                  margin: const EdgeInsets.symmetric(horizontal: 8),
                  child: const Text(
                    '＋ 插一句',
                    style: TextStyle(fontSize: 13.5, height: 1.2, fontWeight: FontWeight.w600, color: FjColors.purple),
                  ),
                ),
                const Expanded(child: Divider(height: 1, color: Color(0xFFC9B5F2))),
                const SizedBox(width: 12),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 每一句、每个插入点从哪里切开：算一次就够，列表重画时不重算。
  ({Transcript from, List<TranscriptLine> lines, List<PatchTarget> replace, List<PatchTarget> insert})? _spots;

  ({Transcript from, List<TranscriptLine> lines, List<PatchTarget> replace, List<PatchTarget> insert}) _spotsOf(
    Transcript t,
  ) {
    if (_spots case final done? when identical(done.from, t)) return done;
    final lines = patchSentences(t);
    TranscriptLine? next(int i) => i + 1 < lines.length ? lines[i + 1] : null;
    return _spots = (
      from: t,
      lines: lines,
      replace: [
        for (final (i, l) in lines.indexed)
          _item.replaceTarget(
            l.start,
            l.end,
            before: i == 0 ? 0 : lines[i - 1].end,
            after: next(i)?.start,
            text: l.fullText,
          ),
      ],
      // 第一句前面，和每一句后面。
      insert: [_item.insertTarget(0), for (final (i, l) in lines.indexed) _item.insertTarget(_between(l, next(i)))],
    );
  }

  Widget _lines(Transcript t) {
    final (from: _, :lines, :replace, :insert) = _spotsOf(t);
    // 没有逐句文字时按时间点插过的，和上面的位置对不上，也要列出来。
    final loose = _item.patches.where((x) => x.target.insert && !insert.any((g) => g.start == x.target.start)).toList();
    // 挨得很近的两句，插入点可能对到同一帧：只留一个。
    final seen = <double>{insert.first.start};
    final rows = <Widget>[_gap(insert.first)];
    for (final (i, l) in lines.indexed) {
      rows.add(_line(l, replace[i]));
      for (final x in loose) {
        final at = x.target.start;
        if ((at >= l.start || i == 0) && (i + 1 == lines.length || at < lines[i + 1].start)) rows.add(_inserted(x));
      }
      if (seen.add(insert[i + 1].start)) rows.add(_gap(insert[i + 1]));
    }
    return ListView(key: ValueKey(_item.path), padding: const EdgeInsets.only(right: 6), children: rows);
  }

  /// 插在两句的正中间；最后一句后面就是它的结尾。
  double _between(TranscriptLine a, TranscriptLine? b) =>
      b == null ? a.end + 0.2 : (b.start > a.end ? (a.end + b.start) / 2 : a.end);

  /// 没有逐句文字：写个时间点插一句，或者下载模型。
  Widget _byTime(bool offerModel, {bool failed = false}) {
    final at = parseTimePoint(_time.text);
    final ok = at != null && at <= _item.duration;
    // 按时间插了好几句时能往下翻，不会顶出面板。
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.only(right: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (failed) ...[
              Text('这次没听成', style: FjType.label),
              const SizedBox(height: 12),
              IntrinsicWidth(
                child: FjDialogButton(action: FjAction('再听一次', () => unawaited(_listen()), autofocus: false)),
              ),
              const SizedBox(height: 26),
            ] else if (offerModel) ...[
              Text('下载识别模型，就能一句句挑着补', style: FjType.label),
              const SizedBox(height: 4),
              Text('大小${AsrModels.downloadLabel}，只下一次，以后都在本机听', style: FjType.caption),
              const SizedBox(height: 12),
              IntrinsicWidth(
                child: FjDialogButton(action: FjAction('下载模型', () => unawaited(_download()), autofocus: false)),
              ),
              const SizedBox(height: 26),
            ] else ...[
              Text('没听出说话声', style: FjType.label),
              const SizedBox(height: 22),
            ],
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('或者在', style: FjType.subtitle),
                const SizedBox(width: 8),
                SizedBox(
                  width: 92,
                  child: FjTextBox(
                    key: const ValueKey('patch-time'),
                    controller: _time,
                    height: 36,
                    fontSize: 15,
                    hintText: '0:12.5',
                    textAlign: TextAlign.center,
                    style: FjTextBoxStyle.filled,
                    onChanged: (_) => setState(() {}),
                    onSubmitted: (_) => ok ? unawaited(_record(_item.insertTarget(at))) : null,
                  ),
                ),
                const SizedBox(width: 8),
                Opacity(
                  opacity: ok ? 1 : 0.45,
                  child: IgnorePointer(
                    ignoring: !ok,
                    child: FjRowButton(label: '插一句', onTap: () => unawaited(_record(_item.insertTarget(at!)))),
                  ),
                ),
              ],
            ),
            for (final x in _item.patches) Padding(padding: const EdgeInsets.only(top: 10), child: _inserted(x)),
          ],
        ),
      ),
    );
  }

  Widget _waiting() => Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text('正在听说了什么 ${(_c.listenProgress * 100).floor()}%', style: FjType.label),
        const SizedBox(height: 10),
        SizedBox(
          width: 220,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: LinearProgressIndicator(
              value: _c.listenProgress,
              minHeight: 6,
              color: FjColors.purple,
              backgroundColor: const Color(0xFFEDE7F8),
            ),
          ),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final files = widget.scan.usable;
    return FjDialog(
      width: 490,
      padding: const EdgeInsets.fromLTRB(20, 18, 16, 18),
      children: [
        Row(
          children: [
            const Text('补哪一句', style: FjType.title),
            const SizedBox(width: 12),
            Expanded(
              child: files.length > 1
                  ? Align(alignment: Alignment.centerRight, child: _filePicker(files))
                  : Text('点一句重录；漏了的，在两句之间插', style: FjType.caption, maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
          ],
        ),
        const SizedBox(height: 10),
        SizedBox(
          height: 344,
          child: ListenableBuilder(
            listenable: _c,
            builder: (context, _) {
              final t = _item.transcript;
              if (t != null && t.lines.isNotEmpty) return _lines(t);
              if (!AsrModels.instance.ready) return _byTime(true);
              if (!widget.scan.listened) return _failed && !_c.listening ? _byTime(false, failed: true) : _waiting();
              return _byTime(false);
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(right: 4),
          child: FjDialogActions([FjAction('好了', () => Navigator.pop(context))], top: 14),
        ),
      ],
    );
  }

  /// 一批拖进来几个时，先选是哪个文件。
  Widget _filePicker(List<FilterItem> files) => PopupMenuButton<FilterItem>(
    tooltip: '换一个文件',
    color: Colors.white,
    surfaceTintColor: Colors.transparent,
    elevation: 6,
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
    position: PopupMenuPosition.under,
    constraints: const BoxConstraints(minWidth: 210, maxWidth: 360),
    onSelected: (f) => setState(() {
      _stop();
      _item = f;
    }),
    itemBuilder: (_) => [
      for (final f in files)
        PopupMenuItem(
          value: f,
          height: 38,
          // 不同文件夹里的同名文件：写上文件夹，免得补错（5.54.6）。
          child: Text(
            f.label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 14, color: f == _item ? FjColors.purple : FjInk.title),
          ),
        ),
    ],
    child: Container(
      height: 30,
      constraints: const BoxConstraints(maxWidth: 250),
      padding: const EdgeInsets.fromLTRB(11, 0, 7, 0),
      decoration: BoxDecoration(color: const Color(0xFFF3F1F8), borderRadius: BorderRadius.circular(99)),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Text(
              p.basename(_item.label),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: FjInk.body),
            ),
          ),
          const Icon(Icons.expand_more_rounded, size: 17, color: FjInk.caption),
        ],
      ),
    ),
  );
}

/// 一句从哪开始：`4:54`。
String filterTimeOf(double seconds) => sheetDuration(Duration(milliseconds: (seconds * 1000).floor()));
