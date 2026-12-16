import 'package:feijian_core/feijian_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import 'package:flutter/services.dart';

import '../../widgets/drop_sheet.dart';
import '../../widgets/fj_widgets.dart';
import '../gaihua/gaihua_controller.dart';
import 'output_place.dart';
import 'image_controller.dart';
import 'pdf_controller.dart';

/// 转换页的处理面板（5.28.0，原来是一种文件一个选择框）：拖进文件后，顶上是拖进来的文件，中间按文件类型给选项，
/// 底下写存到哪、可以改。一次拖进来几种文件时，最上面切换处理哪一种（一次只处理一种）。
///
/// 选项都按同一条规矩（5.31.0）：第一步几个大按钮选做哪件事，有子选项的再进第二步点具体的，点一下就开始；
/// 只有一件事的（音频转格式）直接给格式。选项区高度固定，按钮撑满，换文件类型、换步骤面板都不跳。

/// 视频点了什么：转成某种格式，或改成某个尺寸。
class VideoChoice {
  const VideoChoice.format(String this.format) : size = null;
  const VideoChoice.size(SizeOption this.size) : format = null;

  final String? format;
  final SizeOption? size;
}

/// 面板里点的事，按文件类型分。
sealed class ConvertPick {
  const ConvertPick();
}

final class VideoPick extends ConvertPick {
  const VideoPick(this.choice);
  final VideoChoice choice;
}

final class AudioPick extends ConvertPick {
  const AudioPick(this.format);
  final AudioFormat format;
}

final class ImagePick extends ConvertPick {
  const ImagePick(this.choice);
  final ImageChoice choice;
}

final class PdfPick extends ConvertPick {
  const PdfPick(this.action);
  final PdfAction action;
}

/// 拖进来、读过信息的文件，按类型分好。
class ConvertBatch {
  const ConvertBatch({
    this.videos = const [],
    this.videoSize,
    this.videoFormat,
    this.audios = const [],
    this.images = const [],
    this.pdfs = const [],
  });

  final List<GaihuaVideo> videos;

  /// 整批视频共同的尺寸、格式；不止一种时为 null。对应的按钮标成“已经是”不可点。
  final (int, int)? videoSize;
  final String? videoFormat;
  final List<String> audios;
  final List<ImageItem> images;
  final List<PdfItem> pdfs;

  int count(ConvertKind kind) => switch (kind) {
    ConvertKind.video => videos.length,
    ConvertKind.audio => audios.length,
    ConvertKind.image => images.length,
    ConvertKind.pdf => pdfs.length,
  };

  List<ConvertKind> get kinds => [
    for (final k in ConvertKind.values)
      if (count(k) > 0) k,
  ];
}

/// 打开处理面板。返回点了什么；关掉面板时为 null。
/// [compressEstimate] 是图片“压小一点”后大约多大（原来, 压完），估好了写在按钮上。
Future<ConvertPick?> showConvertSheet(
  BuildContext context,
  ConvertBatch batch, {
  Future<(int, int)?>? compressEstimate,
}) {
  assert(batch.kinds.isNotEmpty);
  return showFjDialog<ConvertPick>(context, builder: (context) => _ConvertSheet(batch, compressEstimate));
}

IconData _kindIcon(ConvertKind k) => switch (k) {
  ConvertKind.video => Icons.movie_outlined,
  ConvertKind.audio => Icons.music_note_rounded,
  ConvertKind.image => Icons.image_outlined,
  ConvertKind.pdf => Icons.picture_as_pdf_outlined,
};

String _upper(String ext) => ext.replaceFirst('.', '').toUpperCase();

/// 视频格式小方块下面的两三个字。
const _formatHint = {
  '.mp4': '最通用',
  '.gif': '动图',
  '.mov': '苹果设备',
  '.mkv': '带字幕',
  '.avi': '存档',
  '.flv': '直播点播',
  '.wmv': '老电脑',
};

class _ConvertSheet extends StatefulWidget {
  const _ConvertSheet(this.batch, this.compressEstimate);

  final ConvertBatch batch;
  final Future<(int, int)?>? compressEstimate;

  @override
  State<_ConvertSheet> createState() => _ConvertSheetState();
}

class _ConvertSheetState extends State<_ConvertSheet> {
  ConvertBatch get b => widget.batch;

  /// 默认处理文件最多的那一种。
  late ConvertKind _kind = b.kinds.reduce((a, c) => b.count(c) > b.count(a) ? c : a);

  /// 每种文件走到哪一步：0 是第一步（选做哪件事），1、2 是各个第二步。
  final _step = <ConvertKind, int>{};

  int _stepOf(ConvertKind k) => _step[k] ?? 0;

  /// 换步骤后被点的按钮藏起来了，键盘焦点放回面板上：Tab 接着在新的一步里走，Esc 能返回。
  final _focus = FocusNode(debugLabel: '转换面板', skipTraversal: true);

  /// 往下一步走（新的一步从右边滑进来）还是返回（从左边）。
  bool _forward = true;

  void _to(ConvertKind k, int step) {
    setState(() {
      _forward = step > _stepOf(k);
      _step[k] = step;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  /// 选项区的高度：最高的一步（视频改尺寸，返回 + 三行）刚好放下，其余撑满。
  static const _optionsHeight = 232.0;

  void _go(ConvertPick pick) => Navigator.pop(context, pick);

  // ---------------------------------------------------------------------------
  // 文件条
  // ---------------------------------------------------------------------------

  Widget _files(ConvertKind kind) {
    final icon = _kindIcon(kind);
    switch (kind) {
      case ConvertKind.video:
        String? info(GaihuaVideo v) => [
          if (v.width != null && v.height != null) '${v.width}×${v.height}',
          if (v.duration != null) sheetDuration(Duration(milliseconds: (v.duration! * 1000).round())),
        ].join(' · ');
        final one = b.videos.length == 1 ? b.videos.single : null;
        final mixed = one == null && b.videoFormat == null && b.videoSize == null;
        return SheetFiles(
          files: [for (final v in b.videos) SheetFile(v.path, icon: icon, info: info(v))],
          title: one != null ? p.basename(one.path) : '${b.videos.length} 个视频',
          info: mixed ? '格式、尺寸不一' : null,
          tags: mixed
              ? null
              : [
                  if (b.videoFormat != null) _upper(b.videoFormat!),
                  if (b.videoSize case (final w, final h)) '$w×$h',
                  if (one != null && one.duration != null)
                    sheetDuration(Duration(milliseconds: (one.duration! * 1000).round())),
                ],
        );
      case ConvertKind.audio:
        final exts = b.audios.map(lowerExtension).toSet();
        final one = b.audios.length == 1 ? b.audios.single : null;
        return SheetFiles(
          files: [for (final a in b.audios) SheetFile(a, icon: icon, info: _upper(lowerExtension(a)))],
          title: one != null ? p.basename(one) : '${b.audios.length} 个音频',
          info: exts.length == 1 ? null : '格式不一',
          tags: exts.length == 1 ? [_upper(exts.single)] : null,
        );
      case ConvertKind.image:
        final exts = b.images.map((i) => lowerExtension(i.path)).toSet();
        final one = b.images.length == 1 ? b.images.single : null;
        return SheetFiles(
          files: [for (final i in b.images) SheetFile(i.path, icon: icon, info: '${i.info.width}×${i.info.height}')],
          title: one != null ? p.basename(one.path) : '${b.images.length} 张图片',
          info: exts.length == 1 ? null : '格式不一',
          tags: exts.length == 1
              ? [_upper(exts.single), if (one != null) '${one.info.width}×${one.info.height}']
              : null,
        );
      case ConvertKind.pdf:
        final pages = b.pdfs.fold(0, (sum, f) => sum + f.pages);
        final one = b.pdfs.length == 1 ? b.pdfs.single : null;
        return SheetFiles(
          files: [for (final f in b.pdfs) SheetFile(f.path, icon: icon, info: '${f.pages} 页')],
          title: one != null ? p.basename(one.path) : '${b.pdfs.length} 个 PDF',
          tags: ['PDF', one != null ? '$pages 页' : '共 $pages 页'],
        );
    }
  }

  // ---------------------------------------------------------------------------
  // 两步走的骨架
  // ---------------------------------------------------------------------------

  /// 第一步：一排大按钮，撑满选项区。
  Widget _first(List<Widget> tiles) => Padding(
    padding: const EdgeInsets.only(top: 12),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (i, t) in tiles.indexed) ...[if (i > 0) const SizedBox(width: 10), Expanded(child: t)],
      ],
    ),
  );

  /// 第二步顶上的一行：圆形“‹”回第一步、标题、右边一句提示；[back] 为 false 时只有标题（音频这种只有一步的）。
  Widget _header(ConvertKind k, String label, {bool back = true, String hint = '点一下就开始'}) =>
      SheetStepHeader(label: label, hint: hint, onBack: back ? () => _to(k, 0) : null);

  /// 第二步：顶上一行，下面的格子撑满。
  Widget _second(ConvertKind k, String label, SheetGrid grid, {bool back = true, String hint = '点一下就开始'}) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      _header(k, label, back: back, hint: hint),
      Expanded(child: grid),
    ],
  );

  /// 几步之间切换：新的一步滑进来、淡入（往下走从右边来，返回从左边来）。
  Widget _steps(ConvertKind k, List<Widget> steps) =>
      SheetSteps(id: k, step: _stepOf(k), forward: _forward, children: steps);

  // ---------------------------------------------------------------------------
  // 各类文件
  // ---------------------------------------------------------------------------

  /// 视频：转格式（7 种）、改尺寸（6 种比例）。
  Widget _video() {
    const k = ConvertKind.video;
    final current = b.videoFormat?.toLowerCase();
    const formats = ['.mp4', '.gif', '.mov', '.mkv', '.avi', '.flv', '.wmv'];
    const sizes = {
      '9:16': ('9:16 竖屏', '抖音、视频号'),
      '16:9': ('16:9 横屏', 'B站、YouTube'),
      '1:1': ('1:1 方形', '朋友圈'),
      '4:3': ('4:3', '老电视比例'),
      '3:4': ('3:4', '竖版海报'),
      '21:9': ('21:9', '电影宽屏'),
    };
    final all = [...popularSizes, ...proSizes];
    Widget format(String ext) => SheetChip(
      label: _upper(ext),
      caption: _formatHint[ext],
      disabled: ext == current ? '当前格式' : null,
      current: ext == current,
      onTap: () => _go(VideoPick(VideoChoice.format(ext))),
    );
    Widget size(String ratio) {
      final o = all.firstWhere((o) => o.ratio == ratio);
      final (title, usage) = sizes[ratio]!;
      final isCurrent = b.videoSize == (o.width, o.height);
      return SheetTile(
        leading: RatioBox(o.width, o.height),
        title: title,
        subtitle: usage,
        padding: const EdgeInsets.fromLTRB(10, 2, 6, 2),
        disabled: isCurrent ? '当前尺寸' : null,
        current: isCurrent,
        onTap: () => _go(VideoPick(VideoChoice.size(o))),
      );
    }

    final from = current == null ? null : _upper(current);
    return _steps(k, [
      _first([
        SheetBigTile(
          art: SheetArt.formats(from == 'GIF' ? ['MP4', 'MOV'] : ['GIF', 'MOV'], from: from ?? 'MP4'),
          title: '转格式',
          subtitle: 'MP4、GIF 等 7 种',
          next: true,
          onTap: () => _to(k, 1),
        ),
        SheetBigTile(art: SheetArt.ratios(), title: '改尺寸', subtitle: '竖屏、方形等 6 种', next: true, onTap: () => _to(k, 2)),
      ]),
      _second(k, '转格式', SheetGrid(columns: 4, fill: true, children: [for (final e in formats) format(e)])),
      _second(
        k,
        '改尺寸',
        SheetGrid(columns: 2, fill: true, children: [for (final r in sizes.keys) size(r)]),
        hint: '不够的地方补黑边',
      ),
    ]);
  }

  /// 和当前文件一样的格式不能点（ALAC 和 M4A 扩展名一样，但不是一回事，照样能点）。
  bool _audioCurrent(AudioFormat f) {
    final exts = b.audios.map(lowerExtension).toSet();
    return exts.length == 1 && exts.single == f.extension && f != AudioFormat.alac;
  }

  /// 音频：只有转格式一件事，直接给八种格式。
  Widget _audio() {
    Widget chip(AudioFormat f) => SheetChip(
      label: f.label,
      caption: f == AudioFormat.mp3 ? '最通用' : f.group,
      disabled: _audioCurrent(f) ? '当前格式' : null,
      current: _audioCurrent(f),
      onTap: () => _go(AudioPick(f)),
    );
    return _second(
      ConvertKind.audio,
      '转成哪种格式',
      SheetGrid(columns: 4, fill: true, children: [for (final f in AudioFormat.values) chip(f)]),
      back: false,
    );
  }

  /// 图片：转格式（JPG、PNG、WebP、AVIF、图标、PDF）、压小一点（点了直接开始，按钮上写压完大约多大）。
  /// 格式下面的小字跟着拖进来的图片变：已经是这种格式的不动、透明的存 PNG。
  Widget _image() {
    const k = ConvertKind.image;
    final images = b.images;
    final n = images.length;
    int noOp(ImageChoice c) => images.where((i) => ImageConvertController.isNoOp(i, c)).length;
    void go(ImageChoice c) => _go(ImagePick(c));

    const jpg = ImageChoice.format(ImageFormat.jpg);
    final isJpg = images.where((i) => ImageFormat.jpg.matches(lowerExtension(i.path))).length;
    final transparent = images.where((i) => i.info.hasAlpha && !ImageFormat.jpg.matches(lowerExtension(i.path))).length;
    // 全是 JPG 时 JPG 是“当前格式”；透明图转 JPG 也不动（保持 PNG），写原因。
    final jpgCurrent = isJpg == n;
    final String? jpgOff = noOp(jpg) < n
        ? null
        : jpgCurrent
        ? '当前格式'
        : (n == 1 ? '透明，保持 PNG' : '不用转');
    // 格子一行三个，小字要短。
    final String jpgSub = switch ((n == 1 ? 0 : isJpg, transparent)) {
      (0, 0) => '哪里都能打开',
      (final s, 0) => '$s 张跳过',
      (0, _) => '透明的存 PNG',
      _ => '有的跳过',
    };

    Widget chip(String label, String caption, ImageChoice c, {String? disabled, bool? current}) {
      final same = current ?? noOp(c) == n;
      return SheetChip(
        key: ValueKey('image-${label.toLowerCase()}'),
        label: label,
        caption: caption,
        disabled: disabled ?? (same ? '当前格式' : null),
        current: same,
        onTap: () => go(c),
      );
    }

    final ext = images.map((i) => lowerExtension(i.path)).toSet();
    return _steps(k, [
      _first([
        SheetBigTile(
          art: SheetArt.formats(['JPG', 'PNG', 'ICO', 'PDF']),
          title: '转格式',
          subtitle: 'JPG、图标、PDF 等',
          next: true,
          onTap: () => _to(k, 1),
        ),
        FutureBuilder<(int, int)?>(
          future: widget.compressEstimate,
          builder: (context, snap) {
            final String sub;
            var ratio = 0.3;
            if (snap.connectionState != ConnectionState.done && widget.compressEstimate != null) {
              sub = '正在估算…';
            } else if (snap.data case (final before, final after)) {
              ratio = before == 0 ? 1 : after / before;
              sub = after >= before * 0.9 ? '已经很小了' : '${sheetBytes(before)} → 约 ${sheetBytes(after)}';
            } else {
              sub = '太大的先缩小再压';
            }
            return SheetBigTile(
              key: const ValueKey('image-compress'),
              art: SheetArt.shrink(ratio),
              title: '压小一点',
              subtitle: sub,
              direct: true,
              onTap: () => go(const ImageChoice.compress()),
            );
          },
        ),
      ]),
      _second(
        k,
        '转格式',
        SheetGrid(
          columns: 3,
          fill: true,
          children: [
            chip('JPG', jpgSub, jpg, disabled: jpgOff, current: jpgCurrent),
            for (final f in imageOtherFormats)
              chip(f.label, f.caption, ImageChoice.format(f), current: ext.length == 1 && f.matches(ext.single)),
            chip('ICO', n == 1 ? '软件图标' : '每张一个图标', const ImageChoice.ico()),
            chip('PDF', n == 1 ? '打印、交材料' : '合成一个', const ImageChoice.pdf(), current: false),
          ],
        ),
      ),
    ]);
  }

  /// PDF：转成图片（再选 JPG / PNG）、拆成单页、合并；按钮上写会出几个。
  Widget _pdf() {
    const k = ConvertKind.pdf;
    final n = b.pdfs.length;
    final pages = b.pdfs.fold(0, (sum, f) => sum + f.pages);
    final splitPages = b.pdfs.where((f) => f.pages > 1).fold(0, (sum, f) => sum + f.pages);
    Widget big(
      String key,
      Widget art,
      String title,
      String sub,
      VoidCallback onTap, {
      String? disabled,
      bool next = false,
      bool direct = false,
    }) => SheetBigTile(
      key: ValueKey(key),
      art: art,
      title: title,
      subtitle: sub,
      disabled: disabled,
      next: next,
      direct: direct,
      onTap: onTap,
    );
    return _steps(k, [
      _first([
        big(
          'pdf-image',
          SheetArt.icons([Icons.description_outlined, Icons.image_outlined], arrow: true),
          '转成图片',
          'JPG 或 PNG',
          () => _to(k, 1),
          next: true,
        ),
        big(
          'pdf-split',
          SheetArt.icons([Icons.call_split_rounded]),
          '拆成单页',
          '$splitPages 个 PDF',
          () => _go(const PdfPick(PdfAction.split)),
          disabled: splitPages == 0 ? '只有一页，不用拆' : null,
          direct: true,
        ),
        big(
          'pdf-merge',
          SheetArt.icons([Icons.merge_rounded]),
          '合并',
          '$n 个接成一份',
          () => _go(const PdfPick(PdfAction.merge)),
          disabled: n == 1 ? '要拖两个以上' : null,
          direct: true,
        ),
      ]),
      _second(
        k,
        '转成图片',
        SheetGrid(
          columns: 2,
          fill: true,
          children: [
            big(
              'pdf-jpg',
              SheetArt.formats(['JPG']),
              '转成 JPG',
              pages == 1 ? '存成一张图片' : '每页一张，共 $pages 张',
              () => _go(const PdfPick(PdfAction.toJpg)),
            ),
            big('pdf-png', SheetArt.formats(['PNG']), '转成 PNG', '无损，文字更清楚', () => _go(const PdfPick(PdfAction.toPng))),
          ],
        ),
      ),
    ]);
  }

  // ---------------------------------------------------------------------------
  // 存到哪
  // ---------------------------------------------------------------------------

  /// 底下“存到哪”胶囊后面那句小字：多个新建文件夹装、会不会复制到剪贴板、名字怎么起。
  String _whereNote(ConvertKind kind) {
    const folder = '新建文件夹装';
    switch (kind) {
      case ConvertKind.video:
        if (b.videos.length > 1) return folder;
        return switch (_stepOf(kind)) {
          1 => 'GIF 还会复制到剪贴板',
          2 => '名字带上比例',
          _ => '',
        };
      case ConvertKind.audio:
        return b.audios.length > 1 ? folder : '';
      case ConvertKind.image:
        return b.images.length == 1 ? '并复制到剪贴板' : folder;
      case ConvertKind.pdf:
        final pages = b.pdfs.fold(0, (sum, f) => sum + f.pages);
        if (pages == 1) return '并复制到剪贴板';
        return b.pdfs.length > 1 ? '新建文件夹装（合并的除外）' : folder;
    }
  }

  Widget _footer() => OutputPlaceRow(note: _whereNote(_kind), onChanged: () => setState(() {}));

  @override
  Widget build(BuildContext context) {
    final kinds = b.kinds;
    // 第二步里按 Esc 先回第一步，第一步再按才关掉面板。
    return CallbackShortcuts(
      bindings: {if (_stepOf(_kind) > 0) const SingleActivator(LogicalKeyboardKey.escape): () => _to(_kind, 0)},
      child: Focus(focusNode: _focus, skipTraversal: true, child: _sheet(kinds)),
    );
  }

  Widget _sheet(List<ConvertKind> kinds) {
    return DropSheet(
      top: kinds.length < 2
          ? null
          : FjSlidingSegmented<ConvertKind>(
              values: kinds,
              labelOf: (k) => '${k.label} ${b.count(k)}',
              iconOf: _kindIcon,
              value: _kind,
              onChanged: (k) => setState(() => _kind = k),
            ),
      // 几种文件叠在一起，切换时面板不跳。
      body: IndexedStack(
        index: kinds.indexOf(_kind),
        alignment: Alignment.topCenter,
        children: [
          for (final k in kinds)
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _files(k),
                SizedBox(
                  height: _optionsHeight,
                  child: switch (k) {
                    ConvertKind.video => _video(),
                    ConvertKind.audio => _audio(),
                    ConvertKind.image => _image(),
                    ConvertKind.pdf => _pdf(),
                  },
                ),
              ],
            ),
        ],
      ),
      footer: _footer(),
    );
  }
}
