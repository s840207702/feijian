import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:feijian_core/feijian_core.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../services/batch_watch.dart';
import '../../services/engine_service.dart';
import '../../services/mic.dart';
import '../../services/sound/denoiser.dart' show SoundCancelled;
import '../../theme.dart';
import '../../widgets/asr_model_dialog.dart';
import '../../widgets/drop_sheet.dart';
import '../../widgets/fj_widgets.dart';
import '../../widgets/focus_tap.dart';
import '../../widgets/toast.dart';
import '../convert/convert_output.dart';
import '../convert/output_place.dart';
import 'record_controller.dart';
import 'record_waves.dart';

/// 录音面板（5.53.0）：觅音的“录一段”和过滤的“补录”共用。给了 [target] 就是补录。
///
/// 两步，高度一样：先录（提词、波形、一个大录音键），停下来滑到挑（一条条试听、选一条、处理、存）。
/// 存好返回成品；关掉返回 null。[mic]、[controller] 测试里传。
Future<RecordResult?> showRecordDialog(
  BuildContext context, {
  required EngineService engine,
  PatchTarget? target,
  Mic? mic,
  bool Function(String)? taken,
  @visibleForTesting RecordController? controller,
}) {
  final queued = outputTaken(engine.queue);
  return showFjDialog<RecordResult>(
    context,
    builder: (_) => _RecordSheet(
      controller: controller ?? RecordController(executor: engine.executor!, target: target, mic: mic),
      taken: (f) => queued(f) || (taken?.call(f) ?? false),
    ),
  );
}

/// 录音时间：`0:03.4`。
String recordClock(double seconds) {
  final tenths = (seconds * 10).floor();
  final s = tenths ~/ 10;
  String two(int v) => '$v'.padLeft(2, '0');
  final head = s >= 3600 ? '${s ~/ 3600}:${two(s % 3600 ~/ 60)}' : '${s ~/ 60}';
  return '$head:${two(s % 60)}.${tenths % 10}';
}

/// 一条有多长：一分钟以内写“3.2 秒”，再长写“1:08”。
String takeLength(double seconds) =>
    seconds < 60 ? '${seconds.toStringAsFixed(1)} 秒' : sheetDuration(Duration(seconds: seconds.round()));

class _RecordSheet extends StatefulWidget {
  const _RecordSheet({required this.controller, this.taken});

  final RecordController controller;
  final bool Function(String)? taken;

  @override
  State<_RecordSheet> createState() => _RecordSheetState();
}

class _RecordSheetState extends State<_RecordSheet> {
  RecordController get _c => widget.controller;
  PatchTarget? get _target => _c.target;

  /// 0 是录，1 是挑。
  int _step = 0;
  bool _forward = true;
  bool _saving = false;
  bool _asking = false;

  late final _prompt = TextEditingController(text: _target?.text ?? '');
  final _promptFocus = FocusNode();
  final _focus = FocusNode(skipTraversal: true);

  /// 两步都是这么高，切换时面板不跳。
  static const _height = 410.0;

  @override
  void initState() {
    super.initState();
    _c.addListener(_onChange);
    unawaited(_c.start());
  }

  @override
  void dispose() {
    _c
      ..removeListener(_onChange)
      ..dispose();
    _prompt.dispose();
    _promptFocus.dispose();
    _focus.dispose();
    super.dispose();
  }

  int _seen = 0;

  /// 又录好了一条（自己停的，或者麦克风断开被动停的）：滑到“挑”。
  void _onChange() {
    if (!mounted) return;
    if (_c.notice case final text?) {
      _c.notice = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) showToast(context, text);
      });
    }
    if (_c.takes.length > _seen) {
      _removed = null;
      if (_step == 0 && !_c.active) _to(1);
    }
    _seen = _c.takes.length;
  }

  void _to(int step) {
    if (_step == step) return;
    unawaited(_c.stopPlaying());
    setState(() {
      _forward = step > _step;
      _step = step;
    });
    _focus.requestFocus();
  }

  /// 试听、处理出错时说清楚，不闷着。
  Future<void> _try(Future<void> Function() what) async {
    try {
      await what();
    } on SoundCancelled {
      return;
    } catch (e) {
      if (mounted) await showErrorDialog(context, '没成', '$e');
    }
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent || event.logicalKey != LogicalKeyboardKey.space) return KeyEventResult.ignored;
    if (_promptFocus.hasFocus) return KeyEventResult.ignored; // 正在改提词，空格就是空格
    if (_step == 0) {
      unawaited(_c.toggle());
    } else if (_c.selected case final take?) {
      unawaited(_try(() => _c.playTake(take)));
    }
    return KeyEventResult.handled;
  }

  Future<void> _record() async {
    _focus.requestFocus();
    await _c.toggle();
  }

  Future<void> _toggleDenoise(bool on) async {
    if (on && (!await ensureDenoiseModel(context) || !mounted)) return;
    _c.setDenoise(on);
  }

  /// 刚删的一条：列表下面留一行“撤销”，再录、存下来之前都能放回去。
  (Take, int)? _removed;

  void _remove(Take take) {
    _removed = (take, _c.remove(take));
    _seen = _c.takes.length;
    if (_c.takes.isEmpty) _to(0);
  }

  void _undo() {
    final (take, at) = _removed!;
    _removed = null;
    _seen++;
    _c.restore(take, at);
    _to(1);
  }

  Future<void> _save() async {
    if (_saving || _c.selected == null) return;
    setState(() => _saving = true);
    try {
      final result = await _c.save(fallback: ConvertOutput.base(), now: DateTime.now(), taken: widget.taken);
      if (mounted) _closeWith(result);
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      await showErrorDialog(context, '没存成', '$e');
    }
  }

  /// 点外面、按 Esc：正在录就先停下收好；有录好的没存，问一句。
  Future<void> _close() async {
    if (_saving || _asking) return;
    if (_c.phase == RecordPhase.countdown) return _c.cancelCountdown();
    if (_c.active) {
      await _c.stopRecording();
      return;
    }
    if (_c.takes.isEmpty) return _closeWith(null);
    _asking = true;
    final n = _c.takes.length;
    final drop = await showFjDialog<bool>(
      context,
      builder: (context) => FjDialog(
        width: 380,
        children: [
          const FjDialogHeader('录好的还没存', tone: FjTone.warning),
          FjDialogBody('现在关掉，录好的 $n 条就没了。'),
          FjDialogActions([
            FjAction('不要了', () => Navigator.pop(context, true), kind: FjActionKind.danger, autofocus: false),
            FjAction('接着挑', () => Navigator.pop(context, false), autofocus: true),
          ]),
        ],
      ),
    );
    _asking = false;
    if ((drop ?? false) && mounted) _closeWith(null);
  }

  /// 关掉录音面板自己。存的这一会儿别的页面（混剪出完片）弹了提示盖在上面时，不能把那个关了（5.54.6）。
  void _closeWith(RecordResult? result) {
    final route = ModalRoute.of(context);
    if (route == null || route.isCurrent) return Navigator.pop(context, result);
    Navigator.of(context).removeRoute(route, result);
  }

  // ------------------------------------------------------------------ 画

  Widget _header() {
    final t = _target;
    final title = _step == 1 ? '挑一条' : (t == null ? '录一段' : '补录');
    final where = switch (t) {
      null => null,
      _ when t.insert => '插在 ${sheetDuration(Duration(milliseconds: (t.start * 1000).floor()))}',
      _ => '替换 ${sheetDuration(Duration(milliseconds: (t.start * 1000).floor()))} 那句',
    };
    return SizedBox(
      height: 34,
      child: Row(
        children: [
          Text(title, style: FjType.title),
          if (where != null) ...[
            const SizedBox(width: 10),
            Text(
              where,
              style: FjType.caption.copyWith(fontSize: 14, fontFeatures: const [FontFeature.tabularFigures()]),
            ),
          ],
          const SizedBox(width: 12),
          Expanded(
            child: Align(
              alignment: Alignment.centerRight,
              child: _step == 0
                  ? _MicChip(_c)
                  : _Pill(
                      key: const ValueKey('record-again'),
                      icon: Icons.mic_none_rounded,
                      label: '再录一条',
                      onTap: () => _to(0),
                    ),
            ),
          ),
        ],
      ),
    );
  }

  /// 提词：默认是字幕里的这句，点进去能改（原来那句就是说错了才要补）。
  Widget _promptCard() {
    final t = _target!;
    final canListen = !_c.active && (t.start > 0.3 || !t.insert);
    final listening = _c.playing == 'original' && !_c.active;
    return Container(
      height: 132,
      padding: const EdgeInsets.fromLTRB(16, 12, 12, 10),
      decoration: BoxDecoration(color: const Color(0xFFF6F5FA), borderRadius: BorderRadius.circular(12)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: Center(
              child: TextField(
                key: const ValueKey('record-prompt'),
                controller: _prompt,
                focusNode: _promptFocus,
                readOnly: _c.active,
                maxLines: 2,
                minLines: 1,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 20, height: 1.45, fontWeight: FontWeight.w600, color: FjInk.title),
                cursorColor: FjColors.purple,
                decoration: InputDecoration.collapsed(
                  hintText: '要说的话可以先写在这里，照着念',
                  hintStyle: FjType.body.copyWith(color: const Color(0xFFA9A6B8)),
                ),
              ),
            ),
          ),
          const SizedBox(height: 8),
          SizedBox(
            height: 28,
            child: Row(
              children: [
                _Pill(
                  key: const ValueKey('record-original'),
                  icon: listening ? Icons.stop_rounded : Icons.play_arrow_rounded,
                  label: listening ? '停' : (t.insert ? '听前 3 秒' : '听原来这句'),
                  onTap: canListen ? () => unawaited(_try(_c.playOriginal)) : null,
                ),
                const Spacer(),
                if (t.start > 0.3)
                  _Check(
                    key: const ValueKey('record-preroll'),
                    label: '倒数时放前 3 秒',
                    value: _c.preroll,
                    onChanged: _c.active ? null : (v) => _c.preroll = v,
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 波形 + 电平。
  Widget _waveCard() {
    final trouble = _c.trouble;
    final recording = _c.phase == RecordPhase.recording, paused = _c.phase == RecordPhase.paused;
    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFE9E5F3), width: 1.2),
      ),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
      child: trouble != null
          ? _Trouble(trouble)
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  height: 24,
                  child: Row(
                    children: [
                      AnimatedOpacity(
                        duration: const Duration(milliseconds: 160),
                        opacity: recording || paused ? 1 : 0,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              paused ? Icons.pause_rounded : Icons.circle,
                              size: paused ? 15 : 9,
                              color: paused ? FjInk.caption : FjInk.danger,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              recordClock(_c.elapsed),
                              style: FjType.label.copyWith(
                                color: paused ? FjInk.caption : FjInk.title,
                                fontFeatures: const [FontFeature.tabularFigures()],
                              ),
                            ),
                          ],
                        ),
                      ),
                      const Spacer(),
                      _LevelTag(_c),
                    ],
                  ),
                ),
                Expanded(
                  child: CustomPaint(
                    painter: LiveWavePainter(_c.peaks, count: _c.peaks.length, faded: paused),
                    child: const SizedBox.expand(),
                  ),
                ),
                const SizedBox(height: 8),
                SizedBox(height: 8, child: CustomPaint(painter: LevelPainter(_c.levelDb))),
              ],
            ),
    );
  }

  Widget _controls() {
    final recording = _c.phase == RecordPhase.recording || _c.phase == RecordPhase.paused;
    final ready = _c.trouble == null && !_c.opening;
    final paused = _c.phase == RecordPhase.paused;
    final hint = switch (_c.phase) {
      RecordPhase.idle => '空格开始',
      RecordPhase.countdown => '空格取消',
      _ => '空格停止',
    };
    return SizedBox(
      height: 94,
      child: Row(
        children: [
          Expanded(
            child: Align(
              alignment: const Alignment(0.35, -0.6),
              child: AnimatedOpacity(
                duration: const Duration(milliseconds: 160),
                opacity: recording ? 1 : 0,
                child: IgnorePointer(
                  ignoring: !recording,
                  child: _RoundButton(
                    key: const ValueKey('record-pause'),
                    icon: paused ? Icons.play_arrow_rounded : Icons.pause_rounded,
                    label: paused ? '接着录' : '暂停',
                    onTap: _c.togglePause,
                  ),
                ),
              ),
            ),
          ),
          Column(
            children: [
              _RecordButton(
                key: const ValueKey('record-button'),
                phase: _c.phase,
                countdown: _c.countdown,
                total: _c.countdownFrom,
                onTap: ready ? () => unawaited(_record()) : null,
              ),
              const SizedBox(height: 4),
              SizedBox(
                height: 22,
                child: Text(hint, style: FjType.caption.copyWith(color: const Color(0xFFA9A6B8))),
              ),
            ],
          ),
          Expanded(
            child: Align(
              alignment: const Alignment(-0.1, -0.47),
              child: _c.active
                  ? null
                  : _c.takes.isEmpty
                  ? _back()
                  : _Pill(
                      key: const ValueKey('record-takes'),
                      label: '已录 ${_c.takes.length} 条',
                      trailing: Icons.chevron_right_rounded,
                      onTap: () => _to(1),
                    ),
            ),
          ),
        ],
      ),
    );
  }

  /// 还没有录好的时，右边放“撤销删除”或者“找回上次没存的”。
  Widget? _back() {
    if (_removed != null) {
      return _Pill(key: const ValueKey('record-undo'), icon: Icons.undo_rounded, label: '撤销删除', onTap: _undo);
    }
    if (_c.leftoverCount == 0) return null;
    return Tooltip(
      message: '上次没存就退出了',
      child: _Pill(
        key: const ValueKey('record-recover'),
        icon: Icons.history_rounded,
        label: '找回上次 ${_c.leftoverCount} 条',
        onTap: () => unawaited(_try(_c.recover)),
      ),
    );
  }

  Widget _recordStep() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (_target != null) ...[_promptCard(), const SizedBox(height: 12)],
      Expanded(child: _waveCard()),
      const SizedBox(height: 14),
      _controls(),
    ],
  );

  Widget _pickStep() {
    final t = _target, take = _c.selected;
    final gain = take == null ? 0.0 : _c.gainOf(take);
    final shorter = take == null ? 0.0 : take.seconds - _c.secondsOf(take);
    final options = [
      if (t == null)
        FjOptionRow(
          icon: Icons.volume_up_outlined,
          title: '调到正常音量',
          hint: '短视频常用的响度，录小了会调大',
          trailing: FjToggle(
            key: const ValueKey('record-even'),
            value: _c.matchLoudness,
            onChanged: _c.setMatchLoudness,
          ),
        )
      else
        FjOptionRow(
          icon: Icons.volume_up_outlined,
          title: '响度对齐原片',
          hint: switch (gain) {
            _ when !_c.matchLoudness => '和前后的说话声一样响',
            0 => '本来就一样响，不用调',
            > 0 => '调大 ${gain.toStringAsFixed(1)} dB，和前后一样响',
            _ => '调小 ${(-gain).toStringAsFixed(1)} dB，和前后一样响',
          },
          trailing: FjToggle(
            key: const ValueKey('record-match'),
            value: _c.matchLoudness,
            onChanged: _c.setMatchLoudness,
          ),
        ),
      FjOptionRow(
        icon: Icons.hearing_rounded,
        title: '降噪',
        hint: t == null ? '去掉底噪、电流声' : (_c.denoiseAdvised ? '底噪比原片大，建议打开' : '底噪和原片差不多，不用开'),
        trailing: FjToggle(key: const ValueKey('record-denoise'), value: _c.denoise, onChanged: _toggleDenoise),
      ),
      if (t == null)
        FjOptionRow(
          icon: Icons.compress_rounded,
          title: '去停顿',
          hint: !_c.cutPauses
              ? '剪掉说话之间的空白'
              : (shorter < 0.1 ? '没有能剪的停顿' : '${takeLength(take!.seconds)} → ${takeLength(_c.secondsOf(take))}'),
          trailing: FjToggle(key: const ValueKey('record-pauses'), value: _c.cutPauses, onChanged: _c.setCutPauses),
        ),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ListView.separated(
            padding: EdgeInsets.zero,
            itemCount: _c.takes.length + (_removed == null ? 0 : 1),
            separatorBuilder: (_, _) => const SizedBox(height: 8),
            itemBuilder: (context, i) {
              if (i == _c.takes.length) {
                return Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text('删掉了第 ${_removed!.$1.no} 条', style: FjType.caption),
                    const SizedBox(width: 8),
                    _Pill(key: const ValueKey('record-undo'), icon: Icons.undo_rounded, label: '撤销', onTap: _undo),
                  ],
                );
              }
              final take = _c.takes[i];
              final playing = _c.playing == 'take-${take.no}';
              return _TakeRow(
                key: ValueKey('take-${take.no}'),
                take: take,
                seconds: _c.secondsOf(take),
                selected: take == _c.selected,
                playing: playing,
                playhead: playing ? _c.playhead : null,
                onSelect: () => _c.select(take),
                onPlay: () {
                  _c.select(take);
                  unawaited(_try(() => _c.playTake(take)));
                },
                onRemove: () => _remove(take),
              );
            },
          ),
        ),
        const SizedBox(height: 12),
        FjOptionGroup(children: options),
        const SizedBox(height: 14),
        SizedBox(
          height: 40,
          child: Row(
            children: [
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: t == null
                      ? const OutputPlaceChip(maxWidth: 200)
                      : Text(
                          _c.rendering ? '正在处理…' : 'WAV 存在原片旁边',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: FjType.caption,
                        ),
                ),
              ),
              if (t != null) ...[
                FjDialogButton(
                  key: const ValueKey('record-context'),
                  action: FjAction.secondary(
                    _c.playing == 'context' ? '停' : '连原片一起听',
                    take == null ? null : () => unawaited(_try(() => _c.playInContext(take))),
                  ),
                ),
                const SizedBox(width: 10),
              ],
              FjDialogButton(
                key: const ValueKey('record-save'),
                action: FjAction(
                  _saving ? '正在存…' : (t == null ? '存下来' : '用这条'),
                  take == null || _saving ? null : () => unawaited(_save()),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (done, _) {
        if (!done) unawaited(_close());
      },
      child: FjDialog(
        width: 490,
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
        children: [
          Focus(
            focusNode: _focus,
            autofocus: true,
            onKeyEvent: _onKey,
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: _focus.requestFocus, // 点空白处，提词框收起光标，空格又管录音
              child: ListenableBuilder(
                listenable: _c,
                builder: (context, _) => Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _header(),
                    const SizedBox(height: 12),
                    SizedBox(
                      height: _height,
                      child: SheetSteps(
                        id: 'record',
                        step: _step,
                        forward: _forward,
                        children: [_recordStep(), _pickStep()],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 麦克风“内置麦克风 ▾”胶囊：点开换一个。
class _MicChip extends StatelessWidget {
  const _MicChip(this.c);

  final RecordController c;

  @override
  Widget build(BuildContext context) {
    final name = c.device?.name ?? (c.devices.length == 1 ? c.devices.single.name : '系统默认麦克风');
    final chip = Container(
      height: 30,
      constraints: const BoxConstraints(maxWidth: 230),
      padding: const EdgeInsets.fromLTRB(10, 0, 7, 0),
      decoration: BoxDecoration(color: const Color(0xFFF3F1F8), borderRadius: BorderRadius.circular(99)),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.mic_none_rounded, size: 16, color: FjInk.body),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              c.trouble == null ? name : '麦克风',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: FjInk.body),
            ),
          ),
          if (c.devices.isNotEmpty)
            const Icon(Icons.expand_more_rounded, size: 17, color: FjInk.caption)
          else
            const SizedBox(width: 4),
        ],
      ),
    );
    if (c.active || c.devices.isEmpty) return Opacity(opacity: c.active ? 0.5 : 1, child: chip);
    return PopupMenuButton<MicDevice>(
      key: const ValueKey('record-mic'),
      tooltip: '换一个麦克风',
      color: Colors.white,
      surfaceTintColor: Colors.transparent,
      elevation: 6,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      position: PopupMenuPosition.under,
      constraints: const BoxConstraints(minWidth: 210, maxWidth: 320),
      onSelected: (d) => unawaited(c.connect(d)),
      itemBuilder: (_) => [
        for (final d in c.devices)
          PopupMenuItem(
            value: d,
            height: 38,
            child: Row(
              children: [
                SizedBox(
                  width: 22,
                  child: d == c.device ? const Icon(Icons.check_rounded, size: 17, color: FjColors.purple) : null,
                ),
                Flexible(
                  child: Text(
                    d.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 14, color: d == c.device ? FjColors.purple : FjInk.title),
                  ),
                ),
              ],
            ),
          ),
      ],
      child: chip,
    );
  }
}

/// 电平的一句话：太小 / 合适 / 爆音；没在说话时写“说句话试试”。
class _LevelTag extends StatelessWidget {
  const _LevelTag(this.c);

  final RecordController c;

  @override
  Widget build(BuildContext context) {
    final level = c.clipping ? TakeLevel.clip : c.level;
    final (text, color) = switch (level) {
      TakeLevel.clip => ('爆音，离远一点', FjInk.danger),
      TakeLevel.low => ('太小，靠近一点', FjInk.warning),
      TakeLevel.good => ('合适', FjInk.success),
      TakeLevel.silent => (c.active || c.opening ? '' : '说句话试试', FjInk.caption),
    };
    return Text(
      text,
      key: const ValueKey('record-level'),
      style: FjType.caption.copyWith(fontSize: 14, fontWeight: FontWeight.w600, color: color),
    );
  }
}

/// 麦克风用不了：说原因，没授权的给一个去系统设置的按钮。
class _Trouble extends StatelessWidget {
  const _Trouble(this.trouble);

  final MicTrouble trouble;

  static final _settings = Uri.parse(
    Platform.isWindows
        ? 'ms-settings:privacy-microphone'
        : 'x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone',
  );

  @override
  Widget build(BuildContext context) => Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Icon(Icons.mic_off_outlined, size: 26, color: FjInk.caption),
        const SizedBox(height: 6),
        Text(trouble.title, style: FjType.label),
        const SizedBox(height: 2),
        Text(trouble.hint, style: FjType.caption),
        if (trouble == MicTrouble.denied) ...[
          const SizedBox(height: 10),
          IntrinsicWidth(
            child: FjRowButton(label: '打开系统设置', onTap: () => unawaited(launchUrl(_settings))),
          ),
        ],
      ],
    ),
  );
}

/// 大录音键：没录是红圆点，倒数时写数字、外圈转一圈，录着是红方块。
class _RecordButton extends StatelessWidget {
  const _RecordButton({super.key, required this.phase, required this.countdown, required this.total, this.onTap});

  final RecordPhase phase;
  final int countdown;
  final int total;
  final VoidCallback? onTap;

  static const size = 64.0;

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    final counting = phase == RecordPhase.countdown;
    final recording = phase == RecordPhase.recording || phase == RecordPhase.paused;
    final red = enabled ? FjInk.danger : const Color(0xFFD9DBE0);
    final inner = recording ? 26.0 : 50.0;
    return FocusTap(
      onTap: onTap,
      label: recording ? '停止' : (counting ? '取消' : '开始录音'),
      builder: (context, hover, focused) => SizedBox(
        width: size,
        height: size,
        child: Stack(
          alignment: Alignment.center,
          children: [
            AnimatedContainer(
              duration: const Duration(milliseconds: 160),
              width: size,
              height: size,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: hover || focused ? const Color(0xFFFFF1F0) : Colors.white,
                border: Border.all(color: red.withValues(alpha: counting ? 0.2 : 0.45), width: 3),
              ),
            ),
            if (counting)
              SizedBox(
                width: size - 3,
                height: size - 3,
                child: TweenAnimationBuilder<double>(
                  tween: Tween(begin: 0, end: 1),
                  duration: Duration(seconds: total),
                  builder: (context, v, _) => CircularProgressIndicator(
                    value: v,
                    strokeWidth: 3,
                    color: red,
                    backgroundColor: Colors.transparent,
                  ),
                ),
              ),
            AnimatedContainer(
              duration: const Duration(milliseconds: 200),
              curve: Curves.easeOutCubic,
              width: counting ? 0 : inner,
              height: counting ? 0 : inner,
              decoration: BoxDecoration(color: red, borderRadius: BorderRadius.circular(recording ? 7 : 25)),
            ),
            if (counting)
              AnimatedSwitcher(
                duration: const Duration(milliseconds: 180),
                transitionBuilder: (child, a) => FadeTransition(
                  opacity: a,
                  child: ScaleTransition(scale: Tween(begin: 1.4, end: 1.0).animate(a), child: child),
                ),
                child: Text(
                  '$countdown',
                  key: ValueKey(countdown),
                  style: TextStyle(fontSize: 28, height: 1.1, fontWeight: FontWeight.w800, color: red),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// 录音键旁边的圆按钮（暂停）。
class _RoundButton extends StatelessWidget {
  const _RoundButton({super.key, required this.icon, required this.label, required this.onTap});

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: label,
    child: FocusTap(
      onTap: onTap,
      label: label,
      builder: (context, hover, focused) => AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        width: 44,
        height: 44,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: hover ? const Color(0xFFEAE4F7) : const Color(0xFFF3F1F8),
          border: Border.all(color: focused ? FjColors.purple : Colors.transparent, width: 2),
        ),
        child: Icon(icon, size: 24, color: hover ? FjColors.purple : FjInk.body),
      ),
    ),
  );
}

/// 小胶囊按钮。
class _Pill extends StatelessWidget {
  const _Pill({super.key, this.icon, required this.label, this.trailing, this.onTap});

  final IconData? icon;
  final String label;
  final IconData? trailing;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => FocusTap(
    onTap: onTap,
    label: label,
    builder: (context, hover, focused) {
      final color = onTap == null ? const Color(0xFFC4C0D2) : FjColors.purple;
      return AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        height: 30,
        padding: EdgeInsets.fromLTRB(icon == null ? 12 : 8, 0, trailing == null ? 12 : 6, 0),
        decoration: BoxDecoration(
          color: hover ? const Color(0xFFEAE0FF) : const Color(0xFFF1EAFF),
          borderRadius: BorderRadius.circular(99),
          border: Border.all(color: focused ? FjColors.purple : Colors.transparent, width: 1.5),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[Icon(icon, size: 18, color: color), const SizedBox(width: 4)],
            Text(
              label,
              maxLines: 1,
              style: TextStyle(fontSize: 14, height: 1.2, fontWeight: FontWeight.w600, color: color),
            ),
            if (trailing != null) Icon(trailing, size: 18, color: color),
          ],
        ),
      );
    },
  );
}

/// 小勾选：方框 + 一句话。
class _Check extends StatelessWidget {
  const _Check({super.key, required this.label, required this.value, this.onChanged});

  final String label;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) => Semantics(
    checked: value,
    child: FocusTap(
      onTap: onChanged == null ? null : () => onChanged!(!value),
      label: label,
      builder: (context, hover, focused) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            width: 17,
            height: 17,
            decoration: BoxDecoration(
              color: value ? FjColors.purple.withValues(alpha: onChanged == null ? 0.4 : 1) : Colors.white,
              borderRadius: BorderRadius.circular(5),
              border: Border.all(
                color: value && !focused
                    ? Colors.transparent
                    : (hover || focused ? FjColors.purple : const Color(0xFFC9C4D8)),
                width: 1.4,
              ),
            ),
            child: value ? const Icon(Icons.check_rounded, size: 13, color: Colors.white) : null,
          ),
          const SizedBox(width: 7),
          Text(label, style: FjType.caption.copyWith(fontSize: 14, color: FjInk.body)),
        ],
      ),
    ),
  );
}

/// 录好的一条：点一下选它，右边能放、能删。
class _TakeRow extends StatelessWidget {
  const _TakeRow({
    super.key,
    required this.take,
    required this.seconds,
    required this.selected,
    required this.playing,
    this.playhead,
    required this.onSelect,
    required this.onPlay,
    required this.onRemove,
  });

  final Take take;
  final double seconds;
  final bool selected;
  final bool playing;
  final double? playhead;
  final VoidCallback onSelect;
  final VoidCallback onPlay;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    Widget small(String key, IconData icon, String label, VoidCallback onTap, {bool strong = false}) => Tooltip(
      message: label,
      child: FocusTap(
        key: ValueKey('$key-${take.no}'),
        onTap: onTap,
        label: label,
        builder: (context, hover, focused) => Container(
          width: 32,
          height: 32,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: strong ? const Color(0xFFF1EAFF) : (hover ? FjInk.fillHover : Colors.transparent),
            border: Border.all(color: focused ? FjColors.purple : Colors.transparent, width: 1.5),
          ),
          child: Icon(icon, size: strong ? 21 : 18, color: strong || hover ? FjColors.purple : FjInk.caption),
        ),
      ),
    );
    return FocusTap(
      onTap: onSelect,
      label: '第 ${take.no} 条',
      selected: selected,
      builder: (context, hover, focused) => AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        height: 56,
        padding: const EdgeInsets.fromLTRB(12, 0, 8, 0),
        decoration: BoxDecoration(
          color: selected ? const Color(0xFFF8F4FF) : Colors.white,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: selected ? FjColors.purple : (hover || focused ? const Color(0xFF8B5CF6) : const Color(0xFFE9E5F3)),
            width: 1.3,
          ),
        ),
        child: Row(
          children: [
            AnimatedContainer(
              duration: const Duration(milliseconds: 140),
              width: 17,
              height: 17,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: Colors.white,
                border: Border.all(
                  color: selected ? FjColors.purple : const Color(0xFFC2C6CE),
                  width: selected ? 5 : 1.5,
                ),
              ),
            ),
            const SizedBox(width: 10),
            SizedBox(
              width: 84,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('第 ${take.no} 条', maxLines: 1, style: FjType.label.copyWith(fontSize: 14.5)),
                  Text(
                    take.flaw ?? takeLength(seconds),
                    maxLines: 1,
                    style: FjType.caption.copyWith(
                      color: take.flaw == null ? FjInk.caption : FjInk.warning,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: SizedBox(
                height: 30,
                child: CustomPaint(
                  painter: TakeWavePainter(
                    take.peaks,
                    from: take.trim.start / math.max(0.01, take.total),
                    to: take.trim.end / math.max(0.01, take.total),
                    playhead: playhead,
                    strong: selected,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            small(
              'take-play',
              playing ? Icons.stop_rounded : Icons.play_arrow_rounded,
              playing ? '停' : '试听',
              onPlay,
              strong: true,
            ),
            small('take-remove', Icons.delete_outline_rounded, '删掉', onRemove),
          ],
        ),
      ),
    );
  }
}

/// 海报上的“录一段”。
class RecordEntry extends StatelessWidget {
  const RecordEntry({super.key, this.onTap});

  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => FocusTap(
    key: const ValueKey('miyin-record'),
    onTap: onTap,
    label: '录一段',
    builder: (context, hover, focused) => AnimatedContainer(
      duration: const Duration(milliseconds: 160),
      curve: Curves.easeOutCubic,
      height: 40,
      padding: const EdgeInsets.fromLTRB(14, 0, 18, 0),
      transform: Matrix4.translationValues(0, hover ? -1.5 : 0, 0),
      decoration: BoxDecoration(
        color: hover ? Colors.white : const Color(0xEBFFFFFF),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: hover || focused ? const Color(0xFF8B5CF6) : FjColors.posterBorder, width: 1.2),
        boxShadow: [
          BoxShadow(
            color: FjColors.purple.withValues(alpha: hover ? 0.18 : 0.06),
            blurRadius: hover ? 16 : 8,
            offset: Offset(0, hover ? 5 : 2),
          ),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 11,
            height: 11,
            decoration: const BoxDecoration(color: FjInk.danger, shape: BoxShape.circle),
          ),
          const SizedBox(width: 9),
          const Text(
            '录一段',
            style: TextStyle(fontSize: 16, height: 1.2, fontWeight: FontWeight.w600, color: FjInk.title),
          ),
        ],
      ),
    ),
  );
}
