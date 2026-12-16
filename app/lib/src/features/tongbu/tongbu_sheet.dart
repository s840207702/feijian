import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../services/desktop_paths.dart';
import '../../theme.dart';
import '../../widgets/drop_sheet.dart';
import '../../widgets/fj_dialog.dart';
import '../../widgets/toast.dart';
import '../convert/output_place.dart';
import 'tongbu_controller.dart';

/// 机位：对好以后的面板（5.46.0）。上面一句话写对上几个、几台设备、多长；中间是时间线，每台设备一行、每段放在哪；
/// 没对上的、读不了的用红字写出来；拿不准的段画黄框，点开试听挑一处。底下是存放位置和“出对齐好的文件”。
/// 点了按钮返回 true；关掉面板为 null。
Future<bool?> showTongbuSheet(BuildContext context, TongbuController controller) {
  return showFjDialog<bool>(context, builder: (context) => _TongbuSheet(controller));
}

/// 时长：`4:18`，一小时以上 `1:02:03`。
String tongbuTime(double seconds) => sheetDuration(Duration(seconds: seconds.round()));

/// 大约多久：不到 1 分钟、约 N 分钟。
String tongbuAbout(double seconds) => seconds < 60 ? '不到 1 分钟' : '约 ${(seconds / 60).round()} 分钟';

/// 每行的颜色：录音紫色，视频绿、蓝、橙、粉、青轮着用。
const _audioColor = Color(0xFF7C5CFF);
const _videoColors = [Color(0xFF38A169), Color(0xFF3182CE), Color(0xFFDD6B20), Color(0xFFD53F8C), Color(0xFF0BA5A5)];

class _TongbuSheet extends StatelessWidget {
  const _TongbuSheet(this.controller);

  final TongbuController controller;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final s = controller.scan!;
        final lanes = s.lanes;
        final placed = s.placedCount;
        final unsure = s.unsure;
        return DropSheet(
          body: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                children: [
                  Text(unsure.isEmpty ? '对好了' : '基本对好了', style: FjType.title.copyWith(fontSize: 17)),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      '$placed 个文件 · ${lanes.length} 台设备 · 共 ${tongbuTime(s.total)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: FjType.caption,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              TongbuTimeline(controller: controller, lanes: lanes),
              ..._notes(s, lanes),
            ],
          ),
          footer: Row(
            children: [
              const OutputPlaceChip(),
              const Spacer(),
              FilledButton(
                key: const ValueKey('tongbu-go'),
                onPressed: () => Navigator.pop(context, true),
                style: FilledButton.styleFrom(
                  backgroundColor: FjColors.purple,
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
                ),
                child: Text.rich(
                  TextSpan(
                    children: [
                      const TextSpan(
                        text: '出对齐好的文件',
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                      ),
                      TextSpan(
                        text: '  ${tongbuAbout(controller.estimate(s))}',
                        style: const TextStyle(fontSize: 13.5, color: Color(0xD9FFFFFF)),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  List<Widget> _notes(TongbuScan s, List<TongbuLane> lanes) {
    final out = <Widget>[];
    final bad = [...s.unmatched.map((f) => (f.label, '没对上')), ...s.problems.map((f) => (f.label, f.problem!))];
    if (bad.isNotEmpty) {
      final names = bad.take(2).map((b) => '${p.basename(b.$1)} ${b.$2}').join('，');
      out.add(
        _Note(
          key: const ValueKey('tongbu-missing'),
          icon: Icons.close_rounded,
          color: const Color(0xFFC0392B),
          text: '$names${bad.length > 2 ? ' 等 ${bad.length} 个' : ''}，不放进来',
        ),
      );
    }
    final unsure = s.unsure;
    if (unsure.isNotEmpty) {
      final lane = lanes.where((l) => l.items.contains(unsure.first)).firstOrNull;
      final who = unsure.length == 1 && lane != null ? '${lane.name}有 1 段' : '有 ${unsure.length} 段';
      out.add(
        _Note(
          key: const ValueKey('tongbu-unsure'),
          icon: Icons.circle,
          iconSize: 9,
          color: const Color(0xFFB45309),
          text: '$who拿不准，点黄框试听',
        ),
      );
    }
    return out;
  }
}

class _Note extends StatelessWidget {
  const _Note({super.key, required this.icon, required this.color, required this.text, this.iconSize = 15});

  final IconData icon;
  final Color color;
  final String text;
  final double iconSize;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 9),
      child: Row(
        children: [
          SizedBox(
            width: 16,
            child: Icon(icon, size: iconSize, color: color),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              text,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 13.5, height: 1.4, color: color),
            ),
          ),
        ],
      ),
    );
  }
}

/// 时间线：上面一排刻度，每台设备一行，片段是一块块圆角色块；拿不准的画黄框，点开挑位置。
class TongbuTimeline extends StatelessWidget {
  const TongbuTimeline({super.key, required this.controller, required this.lanes});

  final TongbuController controller;
  final List<TongbuLane> lanes;

  static const _nameWidth = 96.0;

  @override
  Widget build(BuildContext context) {
    final s = controller.scan!;
    final total = math.max(1.0, s.total);
    final step = _tick(total);
    var video = 0;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
      decoration: BoxDecoration(color: const Color(0xFFF7F6FB), borderRadius: BorderRadius.circular(12)),
      child: LayoutBuilder(
        builder: (context, box) {
          final w = box.maxWidth - _nameWidth;
          return Column(
            children: [
              SizedBox(
                height: 20,
                child: Stack(
                  children: [
                    for (final (t, left) in _ticks(total, step, w))
                      Positioned(
                        left: left,
                        width: 44,
                        child: Text(
                          tongbuTime(t),
                          textAlign: TextAlign.center,
                          style: const TextStyle(fontSize: 13.5, height: 1.1, color: Color(0xFF9A95AD)),
                        ),
                      ),
                  ],
                ),
              ),
              for (final lane in lanes)
                _LaneRow(
                  controller: controller,
                  lane: lane,
                  color: lane.video ? _videoColors[video++ % _videoColors.length] : _audioColor,
                  total: total,
                  nameWidth: _nameWidth,
                ),
            ],
          );
        },
      ),
    );
  }

  /// 刻度间隔：让刻度在 3~6 个之间。
  /// 刻度和字的位置：最右边的字往里收，不让它被切掉；和前一个挨得太近的不画。
  static List<(double, double)> _ticks(double total, double step, double w) {
    final out = <(double, double)>[];
    for (var t = 0.0; t <= total + 0.01; t += step) {
      final left = math.min(_nameWidth + t / total * w - 22, _nameWidth + w - 44);
      if (out.isNotEmpty && left - out.last.$2 < 52) continue;
      out.add((t, left));
    }
    return out;
  }

  static double _tick(double total) {
    for (final s in const <double>[10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600]) {
      if (total / s <= 5) return s;
    }
    return 7200;
  }
}

class _LaneRow extends StatelessWidget {
  const _LaneRow({
    required this.controller,
    required this.lane,
    required this.color,
    required this.total,
    required this.nameWidth,
  });

  final TongbuController controller;
  final TongbuLane lane;
  final Color color;
  final double total;
  final double nameWidth;

  @override
  Widget build(BuildContext context) {
    final s = controller.scan!;
    return SizedBox(
      height: 32,
      child: Row(
        children: [
          SizedBox(
            width: nameWidth,
            child: Tooltip(
              message: lane.name,
              child: Text(
                lane.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: FjColors.textStrong),
              ),
            ),
          ),
          Expanded(
            child: LayoutBuilder(
              builder: (context, box) {
                final w = box.maxWidth;
                return Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Positioned.fill(
                      top: 6,
                      bottom: 6,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: const Color(0xFFEEEDF3),
                          borderRadius: BorderRadius.circular(5),
                        ),
                      ),
                    ),
                    for (final i in lane.items)
                      () {
                        final pl = s.placeOf(i)!;
                        final left = pl.start / total * w;
                        final width = math.max(7.0, (s.endOf(i) - pl.start) / total * w);
                        return Positioned(
                          left: left,
                          width: math.min(width, w - left + 1),
                          top: 6,
                          bottom: 6,
                          child: _Block(
                            key: ValueKey('tongbu-block-$i'),
                            color: color,
                            unsure: pl.unsure,
                            tip:
                                '${p.basename(s.items[i].path)} · ${tongbuTime(pl.start)} 起 · ${tongbuTime(s.items[i].duration)}',
                            onTap: pl.unsure ? () => showTongbuChoice(context, controller, i) : null,
                          ),
                        );
                      }(),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _Block extends StatelessWidget {
  const _Block({super.key, required this.color, required this.unsure, required this.tip, this.onTap});

  final Color color;
  final bool unsure;
  final String tip;
  final VoidCallback? onTap;

  static const amber = Color(0xFFF59E0B);

  @override
  Widget build(BuildContext context) {
    final block = DecoratedBox(
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(5),
        border: unsure ? Border.all(color: amber, width: 2, strokeAlign: BorderSide.strokeAlignOutside) : null,
      ),
    );
    return Tooltip(
      message: unsure ? '$tip\n拿不准，点开试听' : tip,
      child: MouseRegion(
        cursor: onTap == null ? MouseCursor.defer : SystemMouseCursors.click,
        child: GestureDetector(
          onTap: onTap,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Positioned.fill(child: block),
              if (unsure)
                Positioned(
                  right: -10,
                  top: -11,
                  child: Container(
                    width: 19,
                    height: 19,
                    decoration: const BoxDecoration(color: amber, shape: BoxShape.circle),
                    alignment: Alignment.center,
                    child: const Text(
                      '?',
                      style: TextStyle(fontSize: 13.5, height: 1, fontWeight: FontWeight.w900, color: Colors.white),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 拿不准的一段：两处都像，各自能试听（这段的画面配上它挂靠的那条声音），点一处就用它；都不对可以不要。
Future<void> showTongbuChoice(BuildContext context, TongbuController controller, int item) {
  return showFjDialog<void>(context, builder: (context) => _ChoiceDialog(controller, item));
}

class _ChoiceDialog extends StatefulWidget {
  const _ChoiceDialog(this.controller, this.item);

  final TongbuController controller;
  final int item;

  @override
  State<_ChoiceDialog> createState() => _ChoiceDialogState();
}

class _ChoiceDialogState extends State<_ChoiceDialog> {
  int? _previewing;
  bool _saving = false;

  TongbuController get c => widget.controller;

  Future<void> _preview(int choice) async {
    setState(() => _previewing = choice);
    try {
      final out = await c.preview(widget.item, choice);
      if (out != null) {
        await DesktopPaths.openFile(out);
      } else if (mounted) {
        showToast(context, '这段太短，试听不了');
      }
    } on TongbuException catch (e) {
      if (mounted) showToast(context, e.message);
    } finally {
      if (mounted) setState(() => _previewing = null);
    }
  }

  Future<void> _act(Future<void> Function() f) async {
    setState(() => _saving = true);
    await f();
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final s = c.scan!;
    final f = s.items[widget.item];
    final pl = s.placeOf(widget.item)!;
    return FjDialog(
      width: 400,
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 14),
      children: [
        Text('${p.basename(f.path)}（${tongbuTime(f.duration)}）有两处都像', style: FjType.label),
        const SizedBox(height: 4),
        Text('同一句话可能说了两遍。试听是这段的画面配上另一台的声音，口型、手势对得上的就是。', style: FjType.caption),
        const SizedBox(height: 6),
        for (final (k, start) in pl.choices.indexed)
          _Option(
            key: ValueKey('tongbu-choice-$k'),
            time: tongbuTime(start),
            note: k == 0 ? '更像一些' : '也有点像',
            selected: k == pl.chosen,
            previewing: _previewing == k,
            enabled: !_saving,
            onPick: () => _act(() => c.choose(widget.item, k)),
            onPreview: _previewing == null ? () => _preview(k) : null,
          ),
        const SizedBox(height: 8),
        Center(
          child: TextButton(
            key: const ValueKey('tongbu-drop'),
            onPressed: _saving ? null : () => _act(() => c.drop(widget.item)),
            child: const Text.rich(
              TextSpan(
                children: [
                  TextSpan(
                    text: '都不对？',
                    style: TextStyle(color: FjInk.caption),
                  ),
                  TextSpan(
                    text: '这段不要',
                    style: TextStyle(color: FjColors.purple, fontWeight: FontWeight.w700),
                  ),
                ],
              ),
              style: TextStyle(fontSize: 13.5),
            ),
          ),
        ),
      ],
    );
  }
}

class _Option extends StatelessWidget {
  const _Option({
    super.key,
    required this.time,
    required this.note,
    required this.selected,
    required this.previewing,
    required this.enabled,
    required this.onPick,
    required this.onPreview,
  });

  final String time;
  final String note;
  final bool selected;
  final bool previewing;
  final bool enabled;
  final VoidCallback onPick;
  final VoidCallback? onPreview;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Material(
        color: selected ? const Color(0xFFFBF8FF) : Colors.white,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(11),
          side: BorderSide(color: selected ? FjColors.purple : const Color(0xFFE6E3F0), width: 1.5),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(11),
          onTap: enabled ? onPick : null,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 8, 8),
            child: Row(
              children: [
                Icon(
                  selected ? Icons.radio_button_checked_rounded : Icons.radio_button_off_rounded,
                  size: 20,
                  color: selected ? FjColors.purple : const Color(0xFFCFC8E6),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '时间线 $time 处',
                        style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700, color: FjInk.title),
                      ),
                      Text(note, style: FjType.caption),
                    ],
                  ),
                ),
                TextButton.icon(
                  onPressed: onPreview,
                  style: TextButton.styleFrom(
                    backgroundColor: FjColors.dropActive,
                    foregroundColor: FjColors.purple,
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                  ),
                  icon: previewing
                      ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.play_arrow_rounded, size: 18),
                  label: const Text('试听', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700)),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
