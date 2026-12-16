import 'package:feijian_core/feijian_core.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../services/sound/sound_models.dart';
import '../../widgets/drop_sheet.dart';
import '../../widgets/fj_widgets.dart';
import '../convert/output_place.dart';
import 'sound_controller.dart';

/// 面板里点了什么：做哪件事；提取音频存成什么格式、人声分离留哪一份。
class SoundPick {
  const SoundPick(this.action, {this.format, this.keep = SeparateKeep.both});

  final SoundAction action;

  /// 提取音频存成的格式。
  final AudioFormat? format;

  /// 人声分离留哪一份。
  final SeparateKeep keep;

  @override
  bool operator ==(Object other) =>
      other is SoundPick && other.action == action && other.format == format && other.keep == keep;

  @override
  int get hashCode => Object.hash(action, format, keep);

  @override
  String toString() => 'SoundPick($action, $format, $keep)';
}

/// 觅音：拖进视频或音频后的处理面板（5.33.0 改成和转换一样的两步走）。
///
/// 第一步四个带插图的大按钮：音量统一、降噪点了直接开始；提取音频再选存成什么格式，人声分离再选留哪一份。
/// 没有视频时不能提取音频。底下是“存到哪”的胶囊，和转换页共用一个存放位置。
/// 返回点的事；关掉面板时为 null。[separateReady] 是人声分离模型下好了没有（测试里传）。
Future<SoundPick?> showSoundDialog(BuildContext context, List<SoundItem> items, {bool? separateReady}) {
  return showFjDialog<SoundPick>(
    context,
    builder: (context) => _SoundSheet(items, separateReady: separateReady ?? SoundModels.instance.separateReady),
  );
}

class _SoundSheet extends StatefulWidget {
  const _SoundSheet(this.items, {required this.separateReady});

  final List<SoundItem> items;
  final bool separateReady;

  @override
  State<_SoundSheet> createState() => _SoundSheetState();
}

class _SoundSheetState extends State<_SoundSheet> {
  late final int _videos = widget.items.where((f) => f.isVideo).length;
  late final int _audios = widget.items.length - _videos;

  /// 0 是第一步，1 是提取音频选格式，2 是人声分离选留哪份。
  int _step = 0;
  bool _forward = true;
  final _focus = FocusNode(skipTraversal: true);

  /// 选项区的高度：和转换面板一样，两行大按钮刚好放下。
  static const _optionsHeight = 232.0;

  /// 人声分离的速度：M5 Pro 上约 5 倍速，老电脑、Windows 慢一些，按 3 倍速估。
  static const _separateSpeed = 3;

  Duration _sum(Iterable<SoundItem> files) =>
      files.fold(Duration.zero, (sum, f) => sum + (f.probe.duration ?? Duration.zero));

  void _to(int step) {
    setState(() {
      _forward = step > _step;
      _step = step;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
  }

  void _go(SoundPick pick) => Navigator.pop(context, pick);

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  /// 人声分离大约要多久；读不到时长时为 null。
  String? get _separateTime {
    final total = _sum(widget.items);
    if (total == Duration.zero) return null;
    final seconds = total.inSeconds / _separateSpeed;
    return seconds < 60 ? '不到 1 分钟' : '约 ${(seconds / 60).ceil()} 分钟';
  }

  /// 提取成某种格式大约多大（只算视频）；读不到时长时为 null。
  String? _size(int bytesPerSecond) {
    final seconds = _sum(widget.items.where((f) => f.isVideo)).inSeconds;
    if (seconds == 0) return null;
    final mb = seconds * bytesPerSecond / 1e6;
    return mb < 1 ? '约 ${(mb * 1000).round()}KB' : '约 ${mb < 10 ? mb.toStringAsFixed(1) : mb.round()}MB';
  }

  /// 底下“存到哪”后面那句小字。
  String get _note {
    if (_step == 2 && !widget.separateReady) {
      return '第一次用先下载模型 ${(SoundModels.separateBytes / 1024 / 1024).round()}MB';
    }
    return widget.items.length > 1 ? '新建文件夹装' : '';
  }

  Widget _files() {
    final items = widget.items;
    final total = _sum(items);
    final single = items.length == 1 ? items.single : null;
    final files = [
      for (final f in items)
        SheetFile(
          f.path,
          icon: f.isVideo ? Icons.movie_outlined : Icons.graphic_eq_rounded,
          info: f.probe.duration == null ? null : sheetDuration(f.probe.duration!),
        ),
    ];
    final title = single != null
        ? p.basename(single.path)
        : [if (_videos > 0) '$_videos 个视频', if (_audios > 0) '$_audios 个音频'].join(' · ');
    final info = single != null
        ? [
            single.isVideo ? '视频' : lowerExtension(single.path).replaceFirst('.', '').toUpperCase(),
            if (single.probe.duration != null) sheetDuration(single.probe.duration!),
          ].join(' · ')
        : (total > Duration.zero ? '共 ${sheetDuration(total)}' : null);
    return SheetFiles(files: files, title: title, info: info);
  }

  /// 第一步：两行两列四个大按钮。
  Widget _first() {
    final time = _separateTime;
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: SheetGrid(
        columns: 2,
        fill: true,
        children: [
          SheetBigTile(
            key: const ValueKey('sound-extract'),
            art: SheetArt.icons([Icons.movie_outlined, Icons.audio_file_outlined], arrow: true),
            title: SoundAction.extract.label,
            subtitle: 'WAV、MP3 等',
            disabled: _videos == 0 ? '要拖进视频' : null,
            next: true,
            onTap: () => _to(1),
          ),
          SheetBigTile(
            key: const ValueKey('sound-loudness'),
            art: SheetArt.levels(),
            title: SoundAction.loudness.label,
            subtitle: SoundAction.loudness.description,
            direct: true,
            onTap: () => _go(const SoundPick(SoundAction.loudness)),
          ),
          SheetBigTile(
            key: const ValueKey('sound-denoise'),
            art: SheetArt.icons([Icons.graphic_eq_rounded, Icons.hearing_rounded], arrow: true),
            title: SoundAction.denoise.label,
            subtitle: SoundAction.denoise.description,
            direct: true,
            onTap: () => _go(const SoundPick(SoundAction.denoise)),
          ),
          SheetBigTile(
            key: const ValueKey('sound-separate'),
            art: SheetArt.icons([Icons.mic_none_rounded, Icons.music_note_rounded]),
            title: SoundAction.separate.label,
            subtitle: time ?? '人声、配乐分开',
            next: true,
            onTap: () => _to(2),
          ),
        ],
      ),
    );
  }

  /// 提取音频：存成什么格式，点一下就开始。视频、音频混着拖时只取视频的声音。
  Widget _extract() {
    Widget chip(AudioFormat f, String caption) => SheetChip(
      key: ValueKey('sound-${f.name}'),
      label: f.label,
      caption: caption,
      onTap: () => _go(SoundPick(SoundAction.extract, format: f)),
    );
    final mp3 = _size(40000), m4a = _size(32000);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SheetStepHeader(
          label: SoundAction.extract.label,
          hint: _audios > 0 ? '只取 $_videos 个视频的声音' : '点一下就开始',
          onBack: () => _to(0),
        ),
        Expanded(
          child: SheetGrid(
            columns: 2,
            fill: true,
            children: [
              chip(AudioFormat.wav, '无损，剪辑、配音用'),
              chip(AudioFormat.mp3, mp3 == null ? '最通用' : '最通用 · $mp3'),
              chip(AudioFormat.m4a, m4a == null ? '苹果设备，更小' : '苹果设备 · $m4a'),
              chip(AudioFormat.flac, '无损，比 WAV 小一半'),
            ],
          ),
        ),
      ],
    );
  }

  /// 人声分离：留哪一份，点一下就开始。
  Widget _separate() {
    Widget big(SeparateKeep keep, List<IconData> icons) => SheetBigTile(
      key: ValueKey('sound-${keep.name}'),
      art: SheetArt.icons(icons),
      title: keep.label,
      subtitle: keep.description,
      onTap: () => _go(SoundPick(SoundAction.separate, keep: keep)),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SheetStepHeader(label: SoundAction.separate.label, hint: _separateTime ?? '点一下就开始', onBack: () => _to(0)),
        Expanded(
          child: SheetGrid(
            columns: 3,
            fill: true,
            children: [
              big(SeparateKeep.vocals, [Icons.mic_none_rounded]),
              big(SeparateKeep.music, [Icons.music_note_rounded]),
              big(SeparateKeep.both, [Icons.mic_none_rounded, Icons.music_note_rounded]),
            ],
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    // 第二步里按 Esc 先回第一步，第一步再按才关掉面板。
    return CallbackShortcuts(
      bindings: {if (_step > 0) const SingleActivator(LogicalKeyboardKey.escape): () => _to(0)},
      child: Focus(
        focusNode: _focus,
        skipTraversal: true,
        child: DropSheet(
          body: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _files(),
              SizedBox(
                height: _optionsHeight,
                child: SheetSteps(
                  id: 'sound',
                  step: _step,
                  forward: _forward,
                  children: [_first(), _extract(), _separate()],
                ),
              ),
            ],
          ),
          footer: OutputPlaceRow(note: _note, onChanged: () => setState(() {})),
        ),
      ),
    );
  }
}
