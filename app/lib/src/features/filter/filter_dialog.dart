import 'package:feijian_core/feijian_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../theme.dart';
import '../../widgets/drop_sheet.dart';
import '../../widgets/fj_dialog.dart';
import '../../widgets/fj_widgets.dart';
import '../convert/output_place.dart';
import 'filter_controller.dart';

/// 过滤：找完停顿后的面板（5.34.0，和转换、觅音同一套）。
///
/// 三个模式的大按钮上直接写剪完多长、少了多少，点一下就开始；上次用的标出来；
/// 这个模式下几乎没有停顿的不能点。一批里有剪不了的（分不出停顿、没有声音、读不了）写在下面，会跳过。
/// 底下是和转换、觅音共用的“存到哪”。返回选的模式；关掉面板时为 null。
Future<FilterMode?> showFilterDialog(BuildContext context, FilterScan scan, {FilterMode? last}) {
  return showFjDialog<FilterMode>(context, builder: (context) => _FilterSheet(scan, last: last));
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
  const _FilterSheet(this.scan, {this.last});

  final FilterScan scan;
  final FilterMode? last;

  @override
  State<_FilterSheet> createState() => _FilterSheetState();
}

class _FilterSheetState extends State<_FilterSheet> {
  FilterScan get _scan => widget.scan;

  /// 三个大按钮那一行的高度：插图、名字、用途、剪完多长、少了多少。
  static const _tilesHeight = 172.0;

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
    final worth = _scan.worth(m);
    final result = _scan.result(m);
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
        disabled: worth ? null : '几乎没有停顿',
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
              Text('少 ${filterLess(_scan.duration, result)}', style: FjType.caption),
            ],
          ),
        ),
        onTap: () => Navigator.pop(context, m),
      ),
    );
  }

  /// 一批里剪不了的：最多写两个名字。
  Widget? _warning() {
    final bad = _scan.problems;
    if (bad.isEmpty) return null;
    final names = bad.take(2).map((f) => '“${p.basename(f.label)}”${f.problemShort}').join('、');
    final more = bad.length > 2 ? '等 ${bad.length} 个' : '';
    final tip = bad.any((f) => f.unclear) ? '\n背景声太大的，可以先到觅音降噪再拖进来。' : '';
    return Container(
      key: const ValueKey('filter-warning'),
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(color: const Color(0xFFFFF8EC), borderRadius: BorderRadius.circular(10)),
      child: Text(
        '$names$more，会跳过。$tip',
        style: const TextStyle(fontSize: 13.5, height: 1.5, color: Color(0xFFB26A00)),
      ),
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
            child: SheetGrid(columns: 3, fill: true, children: [for (final m in FilterMode.values) _tile(m)]),
          ),
          ?_warning(),
        ],
      ),
      footer: OutputPlaceRow(note: _scan.items.length > 1 ? '新建文件夹装' : '', onChanged: () => setState(() {})),
    );
  }
}
