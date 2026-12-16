import 'dart:async';
import 'dart:io';

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart' show CancelToken;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:material_ui/material_ui.dart';

import '../../theme.dart';
import '../../widgets/wheel_guard.dart';
import '../../widgets/fj_widgets.dart';
import '../../widgets/toast.dart';
import 'watermark_controller.dart';

enum _Tab {
  look('外观'),
  adjust('调节'),
  place('位置'),
  pace('节奏');

  const _Tab(this.label);
  final String label;
}

/// 样式与预览：贴在主窗口右边展开的一块。上面是随机一帧加水印的大预览，下面分四页调样式，改一下预览跟着变。
///
/// 改动立刻生效并记住（下次打开还是它）；预览取的那一帧在调样式时不变，“换一帧”才换。
/// 左边的水印页照常能用：改水印文字、换一批视频，预览跟着更新。
class WatermarkStylePanel extends StatefulWidget {
  const WatermarkStylePanel({super.key, required this.controller, required this.onClose});

  final WatermarkController controller;
  final VoidCallback onClose;

  @override
  State<WatermarkStylePanel> createState() => _WatermarkStylePanelState();
}

class _WatermarkStylePanelState extends State<WatermarkStylePanel> {
  /// 可选的文字颜色。
  static const _colors = [0xFFFFFF, 0x000000, 0xFF3B30, 0xFF9500, 0xFFD60A, 0x34C759, 0x0A84FF, 0xAF52DE];

  /// 每行的高度：四页都是三行，切换时下面的按钮不跳。
  static const _rowHeight = 44.0;

  late WatermarkPreviewSpot _spot = widget.controller.newPreviewSpot(0);
  _Tab _tab = _Tab.look;
  String? _image;
  String? _error;
  bool _loading = true;

  /// “看原大小”：按成片的实际像素看水印那一块。
  bool _actual = false;

  /// 当前这张预览图是不是原大小的（切换后新图没出来之前，旧图还按原来的方式摆）。
  bool _imageActual = false;

  /// 预览框有多少个实际像素（原大小时就裁这么大一块）。
  (int, int)? _view;
  CancelToken? _cancel;
  Timer? _debounce;
  Timer? _saveLater;

  /// 上一次看到的水印文字和文件列表：左边改了，这里跟着更新。
  late String _text;
  int _pictureVersion = 0;
  late List<WatermarkFile> _files;
  late final int _session;

  WatermarkController get _c => widget.controller;
  WatermarkStyle get _style => _c.style;

  @override
  void initState() {
    super.initState();
    // 一打开就记下当时的文字和列表（不能等第一次用到才取，那时取到的已经是改过的，就看不出变化了）。
    _text = _c.text.trim();
    _pictureVersion = _c.imageVersion;
    // 图片水印没有“外观”可调，直接从“调节”开始。
    if (_c.image != null) _tab = _Tab.adjust;
    _files = _c.files;
    _session = _c.openPreviews();
    _c.addListener(_onController);
    // 等第一帧排完版，知道预览框多大了再出图。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _load();
    });
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _saveLater?.cancel();
    _cancel?.cancel();
    // 整个水印页一起卸载时控制器已经先销毁了，它自己会收拾。
    if (_c.disposed) return super.dispose();
    _c.removeListener(_onController);
    // 收起面板时结束后台还在截帧、出图的 FFmpeg，删掉预览用的临时图，并把样式存下来。
    final session = _session;
    _c.releaseSpot(_spot).then((_) => _c.clearPreviews(session));
    _c.saveStyle();
    super.dispose();
  }

  void _onController() {
    if (!mounted) return;
    final files = _c.files;
    if (!identical(files, _files)) {
      // 换了一批视频：从第一个重新来。列表空了由水印页把面板收起。
      _files = files;
      if (files.isNotEmpty) _reframe(0, true);
      return;
    }
    final text = _c.text.trim(), picture = _c.image;
    if (_c.imageVersion != _pictureVersion) {
      // 换了水印图片（或改回文字）：外观那一页能调的东西也变了。
      _pictureVersion = _c.imageVersion;
      _text = text;
      setState(() {});
      _loadSoon(Duration.zero);
    } else if (text != _text) {
      _text = text;
      // 用图片当水印时文字不起作用，不用重出预览。
      if (picture == null) _loadSoon(const Duration(milliseconds: 300));
    }
  }

  void _loadSoon(Duration delay) {
    _debounce?.cancel();
    _debounce = Timer(delay, () {
      if (mounted) _load();
    });
  }

  Future<void> _load() async {
    _cancel?.cancel();
    if (_c.files.isEmpty || _spot.index >= _c.files.length) return;
    final cancel = _cancel = CancelToken();
    final actual = _actual;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final path = await _c.preview(_spot, cancel: cancel, actualView: actual ? _view : null);
      if (mounted && !cancel.isCancelled) {
        setState(() {
          _image = path;
          _imageActual = actual && _view != null;
        });
      }
    } catch (e) {
      if (mounted && !cancel.isCancelled) {
        setState(() => _error = '$e'.replaceFirst('Bad state: ', ''));
      }
    } finally {
      if (mounted && identical(cancel, _cancel)) setState(() => _loading = false);
    }
  }

  /// 改样式：界面马上变，预览稍等一下再出（拖滑块时不必每一下都出图）。
  /// 只改节奏时预览图不会变（它是一张静止的图），不重新出。
  void _set(WatermarkStyle next) {
    final before = _style;
    if (next == before) return;
    setState(() => _c.setStyle(next));
    // 停手一会儿就存：不等收起面板，直接退出应用也记得住。
    _saveLater?.cancel();
    _saveLater = Timer(const Duration(milliseconds: 600), _c.saveStyle);
    if (next.looksSameAs(before)) return;
    _loadSoon(const Duration(milliseconds: 120));
  }

  /// 换上一套预设：和手动调样式一样，界面马上变、预览重出。
  void _applyPreset(WatermarkPreset preset) {
    _set(preset.style);
    _saveLater?.cancel();
    _c.saveStyle();
  }

  void _reframe([int? index, bool force = false]) {
    _debounce?.cancel();
    final old = _spot;
    setState(() {
      _spot = _c.newPreviewSpot(index ?? old.index);
      // 换了视频就不留上一个视频的画面（标题已经是新视频了）；同一个视频换一帧时旧图留着不闪。
      if (force || _spot.index != old.index) _image = null;
    });
    _c.releaseSpot(old);
    _load();
  }

  void _go(int delta) {
    final n = _c.files.length;
    if (n == 0) return;
    _reframe(((_spot.index + delta) % n + n) % n);
  }

  void _toggleActual() {
    setState(() => _actual = !_actual);
    _load();
  }

  @override
  Widget build(BuildContext context) {
    final files = _c.files;
    final many = files.length > 1;
    final index = _spot.index < files.length ? _spot.index : 0;
    // 滚轮在面板上不切页（切页会把面板收起）；打开就接管键盘，左右键直接能换视频。
    return WheelGuard(
      child: Focus(
        autofocus: true,
        child: CallbackShortcuts(
          bindings: {
            if (many) ...{
              const SingleActivator(LogicalKeyboardKey.arrowLeft): () => _go(-1),
              const SingleActivator(LogicalKeyboardKey.arrowRight): () => _go(1),
            },
          },
          child: Container(
            color: Colors.white,
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text('样式与预览', style: FjType.title),
                          // 长文件名显示不全，鼠标停上去看全名。
                          Tooltip(
                            message: files.isEmpty ? '' : files[index].name,
                            waitDuration: const Duration(milliseconds: 400),
                            child: Text(
                              files.isEmpty ? '' : '${index + 1}/${files.length} · ${files[index].name}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: FjType.caption,
                            ),
                          ),
                        ],
                      ),
                    ),
                    _PresetButton(controller: _c, onApply: _applyPreset),
                    const SizedBox(width: 4),
                    IconButton(
                      tooltip: '收起',
                      iconSize: 20,
                      icon: const Icon(Icons.close_rounded, color: FjInk.body),
                      onPressed: widget.onClose,
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                // 预览占掉剩下的全部高度：下面的设置和按钮高度固定。
                Expanded(child: LayoutBuilder(builder: _preview)),
                const SizedBox(height: 10),
                FjSlidingSegmented<_Tab>(
                  values: _Tab.values,
                  labelOf: (t) => t.label,
                  value: _tab,
                  onChanged: (t) => setState(() => _tab = t),
                ),
                const SizedBox(height: 8),
                FjOptionGroup(
                  children: switch (_tab) {
                    _Tab.look => _look(),
                    _Tab.adjust => _adjust(),
                    _Tab.place => _place(),
                    _Tab.pace => _pace(),
                  },
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    // 放在预览外面：贴在画面角上会正好盖住“固定在右下角”的水印。
                    FjGreyButton(label: _actual ? '看全图' : '看原大小', height: 34, fontSize: 15, onPressed: _toggleActual),
                    const Spacer(),
                    FjGreyButton(
                      label: '恢复默认',
                      height: 34,
                      fontSize: 15,
                      onPressed: _style == const WatermarkStyle() ? null : () => _set(const WatermarkStyle()),
                    ),
                    const SizedBox(width: 10),
                    FjGreyButton(label: '换一帧', height: 34, fontSize: 15, onPressed: _reframe),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _preview(BuildContext context, BoxConstraints box) {
    final many = _c.files.length > 1;
    // 这里的屏幕倍率已经算进了界面的整体缩放（见 UiScale），直接用就是预览框在屏幕上的实际像素。
    final pixel = MediaQuery.devicePixelRatioOf(context);
    final view = ((box.maxWidth * pixel).round(), (box.maxHeight * pixel).round());
    // 窗口拖到另一块倍率不同的屏幕上：原大小的图要按新的像素数重新裁。
    if (_actual && _view != null && view != _view) _loadSoon(const Duration(milliseconds: 200));
    _view = view;
    return Container(
      decoration: BoxDecoration(color: const Color(0xFF17181A), borderRadius: BorderRadius.circular(12)),
      clipBehavior: Clip.antiAlias,
      // 换图时旧图留着，只在角上转圈，调样式时画面不闪。
      child: Stack(
        alignment: Alignment.center,
        children: [
          if (_error != null && !_loading)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 52, vertical: 16),
              child: Text(
                _error!,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white70, fontSize: 14),
              ),
            )
          else if (_image != null)
            Positioned.fill(
              child: Image.file(
                File(_image!),
                // 原大小：一个图片像素对一个屏幕像素，不放大不缩小。
                fit: _imageActual ? BoxFit.none : BoxFit.contain,
                scale: _imageActual ? pixel : 1,
                filterQuality: _imageActual ? FilterQuality.none : FilterQuality.medium,
                gaplessPlayback: true,
              ),
            ),
          if (_loading && _image == null) const CircularProgressIndicator(color: Colors.white, strokeWidth: 3),
          if (_loading && _image != null)
            const Positioned(
              top: 10,
              right: 10,
              child: SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2),
              ),
            ),
          if (many) ...[
            Positioned(left: 8, child: _RoundIcon(Icons.chevron_left_rounded, '上一个视频', () => _go(-1))),
            Positioned(right: 8, child: _RoundIcon(Icons.chevron_right_rounded, '下一个视频', () => _go(1))),
          ],
          if (!_c.hasWatermark)
            const Positioned(
              top: 10,
              left: 10,
              child: _Pill(icon: Icons.edit_outlined, label: '在左边输入水印文字，或选一张图片'),
            ),
          // 预览只是一帧，看不出时隐时现：调节奏时说一声，免得以为没生效。
          if (_c.hasWatermark && _tab == _Tab.pace && !_style.always)
            const Positioned(
              top: 10,
              left: 10,
              child: _Pill(icon: Icons.schedule_rounded, label: '预览是一帧，时隐时现在成片里才看得到'),
            ),
        ],
      ),
    );
  }

  Widget _row(String title, Widget control, {bool enabled = true}) => SizedBox(
    height: _rowHeight,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14),
      child: Opacity(
        opacity: enabled ? 1 : 0.4,
        child: IgnorePointer(
          ignoring: !enabled,
          child: Row(
            children: [
              Text(title, style: FjType.label),
              const SizedBox(width: 12),
              Expanded(
                child: Align(alignment: Alignment.centerRight, child: control),
              ),
            ],
          ),
        ),
      ),
    ),
  );

  Widget _note(String text) => SizedBox(
    height: _rowHeight,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Text(text, maxLines: 2, overflow: TextOverflow.ellipsis, style: FjType.caption),
      ),
    ),
  );

  /// 图片水印用图片自己的颜色，这一页的三项用不上，置灰。
  List<Widget> _look() {
    final text = _c.image == null;
    if (!text) {
      // 图片水印：这一页的三项都用不上，直接说明白，不摆一排点不动的灰控件。
      return [
        SizedBox(
          height: _rowHeight * 3 + 2,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: Center(
              child: Text(
                '图片水印用图片本来的样子，\n颜色、边缘、加粗只对文字水印有用。\n不透明度、大小、倾斜在“调节”里调。',
                textAlign: TextAlign.center,
                style: FjType.caption.copyWith(height: 1.7),
              ),
            ),
          ),
        ),
      ];
    }
    return [
      _row(
        '颜色',
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final (i, rgb) in _colors.indexed) ...[
              if (i > 0) const SizedBox(width: 8),
              _Swatch(
                rgb: rgb,
                selected: _style.color == rgb,
                onTap: () => _set(_style.copyWith(color: rgb)),
              ),
            ],
          ],
        ),
        enabled: text,
      ),
      _row(
        '边缘',
        FjSegmented<WatermarkEdge>(
          values: WatermarkEdge.values,
          labelOf: (e) => e.label,
          value: _style.edge,
          onChanged: (e) => _set(_style.copyWith(edge: e)),
        ),
        enabled: text,
      ),
      _row(
        '加粗',
        FjToggle(
          value: _style.bold,
          onChanged: (v) => _set(_style.copyWith(bold: v)),
        ),
        enabled: text,
      ),
    ];
  }

  List<Widget> _adjust() => [
    _row(
      '不透明度',
      _ValueSlider(
        value: _style.opacity * 100,
        min: WatermarkStyle.minOpacity * 100,
        max: WatermarkStyle.maxOpacity * 100,
        step: 5,
        text: '${(_style.opacity * 100).round()}%',
        onChanged: (v) => _set(_style.copyWith(opacity: v / 100)),
      ),
    ),
    _row(
      '大小',
      _ValueSlider(
        value: _style.scale * 100,
        min: WatermarkStyle.minScale * 100,
        max: WatermarkStyle.maxScale * 100,
        step: 10,
        text: '${(_style.scale * 100).round()}%',
        onChanged: (v) => _set(_style.copyWith(scale: v / 100)),
      ),
    ),
    _row(
      '倾斜',
      _ValueSlider(
        value: _style.angle,
        min: WatermarkStyle.minAngle,
        max: WatermarkStyle.maxAngle,
        step: 3,
        text: '${_style.angle.round()}°',
        onChanged: (v) => _set(_style.copyWith(angle: v)),
      ),
    ),
  ];

  List<Widget> _place() => [
    _row(
      '摆法',
      FjSegmented<WatermarkPlacement>(
        values: WatermarkPlacement.values,
        labelOf: (x) => x.label,
        value: _style.placement,
        onChanged: (x) => _set(_style.copyWith(placement: x)),
      ),
    ),
    ...switch (_style.placement) {
      WatermarkPlacement.roam => [
        // 两句说明占两行的高度，中间不画分隔线。
        SizedBox(
          height: _rowHeight * 2 + 1,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '每 ${_style.cycleSeconds} 秒换一个位置，落在画面中间一带。\n每个视频的位置各不相同，预览里看到的是其中一处。',
                style: FjType.caption.copyWith(height: 1.7),
              ),
            ),
          ),
        ),
      ],
      WatermarkPlacement.fixed => [
        // 九宫格占两行的高度，中间不画分隔线。
        SizedBox(
          height: _rowHeight * 2 + 1,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('放在${_style.anchor.label}', style: FjType.label),
                      const SizedBox(height: 2),
                      Text(_style.anchor == WatermarkAnchor.center ? '画面的正中间' : '离画面边缘留一点空', style: FjType.caption),
                    ],
                  ),
                ),
                _AnchorGrid(
                  value: _style.anchor,
                  onChanged: (a) => _set(_style.copyWith(anchor: a)),
                ),
              ],
            ),
          ),
        ),
      ],
      WatermarkPlacement.tile => [
        _row(
          '疏密',
          FjSegmented<WatermarkDensity>(
            values: WatermarkDensity.values,
            labelOf: (x) => x.label,
            value: _style.density,
            onChanged: (x) => _set(_style.copyWith(density: x)),
          ),
        ),
        _note('水印重复铺满整个画面，裁掉一角也去不掉'),
      ],
    },
  ];

  List<Widget> _pace() => [
    _row(
      '显示',
      FjSegmented<bool>(
        values: const [false, true],
        labelOf: (always) => always ? '一直显示' : '时隐时现',
        value: _style.always,
        onChanged: (v) => _set(_style.copyWith(always: v)),
      ),
    ),
    _row(
      '每次显示',
      _Stepper(
        value: _style.showSeconds,
        min: 1,
        max: WatermarkStyle.maxShowSeconds,
        onChanged: (v) => _set(_style.copyWith(showSeconds: v)),
      ),
      enabled: !_style.always,
    ),
    _row(
      '然后隐藏',
      _Stepper(
        value: _style.hideSeconds,
        min: 1,
        max: WatermarkStyle.maxHideSeconds,
        onChanged: (v) => _set(_style.copyWith(hideSeconds: v)),
      ),
      enabled: !_style.always,
    ),
  ];
}

/// 预览图上的小标签。
class _Pill extends StatelessWidget {
  const _Pill({required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(color: const Color(0xA6000000), borderRadius: BorderRadius.circular(8)),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 16, color: Colors.white),
          const SizedBox(width: 5),
          Text(label, style: const TextStyle(fontSize: 14, color: Colors.white)),
        ],
      ),
    );
  }
}

/// 预览图上的圆形小按钮（上一个 / 下一个）。
class _RoundIcon extends StatelessWidget {
  const _RoundIcon(this.icon, this.label, this.onTap);

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: label,
      waitDuration: const Duration(milliseconds: 400),
      child: Semantics(
        button: true,
        label: label,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            onTap: onTap,
            onPanStart: isDesktop ? (_) {} : null,
            child: Container(
              width: 30,
              height: 30,
              decoration: const BoxDecoration(color: Color(0x8C000000), shape: BoxShape.circle),
              child: Icon(icon, size: 22, color: Colors.white),
            ),
          ),
        ),
      ),
    );
  }
}

/// 颜色圆点：选中的外面套一圈紫色。
class _Swatch extends StatelessWidget {
  const _Swatch({required this.rgb, required this.selected, required this.onTap});

  final int rgb;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: selected,
      label: '颜色 ${rgb.toRadixString(16).padLeft(6, '0')}',
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: onTap,
          onPanStart: isDesktop ? (_) {} : null,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            width: 26,
            height: 26,
            padding: const EdgeInsets.all(3),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(color: selected ? FjColors.purple : Colors.transparent, width: 2),
            ),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: Color(0xFF000000 | rgb),
                shape: BoxShape.circle,
                border: Border.all(color: const Color(0x33000000)),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 滑块 + 右边的数值。
class _ValueSlider extends StatelessWidget {
  const _ValueSlider({
    required this.value,
    required this.min,
    required this.max,
    required this.step,
    required this.text,
    required this.onChanged,
  });

  final double value;
  final double min;
  final double max;
  final double step;
  final String text;
  final ValueChanged<double> onChanged;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        SliderTheme(
          data: SliderTheme.of(context).copyWith(
            trackHeight: 5,
            activeTrackColor: FjColors.purple,
            inactiveTrackColor: FjInk.fillPressed,
            thumbColor: FjColors.purple,
            overlayShape: SliderComponentShape.noOverlay,
            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 8),
            tickMarkShape: SliderTickMarkShape.noTickMark,
          ),
          child: SizedBox(
            width: 230,
            height: 30,
            child: Slider(
              value: value.clamp(min, max).toDouble(),
              min: min,
              max: max,
              divisions: ((max - min) / step).round(),
              padding: const EdgeInsets.symmetric(horizontal: 8),
              onChanged: onChanged,
            ),
          ),
        ),
        SizedBox(
          width: 52,
          child: Text(
            text,
            textAlign: TextAlign.right,
            style: FjType.label.copyWith(fontWeight: FontWeight.w500),
          ),
        ),
      ],
    );
  }
}

/// 秒数：减号、数值、加号；点一下加一秒，按住不放连着加。
class _Stepper extends StatefulWidget {
  const _Stepper({required this.value, required this.min, required this.max, required this.onChanged});

  final int value;
  final int min;
  final int max;
  final ValueChanged<int> onChanged;

  @override
  State<_Stepper> createState() => _StepperState();
}

class _StepperState extends State<_Stepper> {
  Timer? _repeat;

  @override
  void dispose() {
    _repeat?.cancel();
    super.dispose();
  }

  void _step(int delta) {
    final next = widget.value + delta;
    if (next < widget.min || next > widget.max) return _stop();
    widget.onChanged(next);
  }

  void _hold(int delta) {
    _repeat?.cancel();
    _repeat = Timer.periodic(const Duration(milliseconds: 90), (_) => _step(delta));
  }

  void _stop() {
    _repeat?.cancel();
    _repeat = null;
  }

  @override
  Widget build(BuildContext context) {
    Widget button(IconData icon, String label, int delta) {
      final next = widget.value + delta;
      final ok = next >= widget.min && next <= widget.max;
      return Semantics(
        button: true,
        enabled: ok,
        label: label,
        child: MouseRegion(
          cursor: ok ? SystemMouseCursors.click : SystemMouseCursors.basic,
          child: GestureDetector(
            onTap: ok ? () => _step(delta) : null,
            onLongPressStart: ok ? (_) => _hold(delta) : null,
            onLongPressEnd: (_) => _stop(),
            onLongPressCancel: _stop,
            onPanStart: isDesktop ? (_) {} : null,
            child: Container(
              width: 28,
              height: 28,
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(7),
                border: Border.all(color: FjInk.line),
              ),
              child: Icon(icon, size: 16, color: ok ? FjInk.body : FjInk.line),
            ),
          ),
        ),
      );
    }

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        button(Icons.remove_rounded, '减一秒', -1),
        SizedBox(
          width: 64,
          child: Text(
            '${widget.value} 秒',
            textAlign: TextAlign.center,
            style: FjType.label.copyWith(fontWeight: FontWeight.w500),
          ),
        ),
        button(Icons.add_rounded, '加一秒', 1),
      ],
    );
  }
}

/// 九宫格：一个小画面里九个点，点哪个水印就贴在哪。
class _AnchorGrid extends StatelessWidget {
  const _AnchorGrid({required this.value, required this.onChanged});

  final WatermarkAnchor value;
  final ValueChanged<WatermarkAnchor> onChanged;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 112,
      height: 70,
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: FjInk.line),
      ),
      child: Column(
        children: [
          for (var row = 0; row < 3; row++)
            Expanded(
              child: Row(
                children: [
                  for (final a in WatermarkAnchor.values.where((a) => a.row == row))
                    Expanded(
                      child: Semantics(
                        button: true,
                        selected: a == value,
                        label: a.label,
                        child: MouseRegion(
                          cursor: SystemMouseCursors.click,
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () => onChanged(a),
                            onPanStart: isDesktop ? (_) {} : null,
                            child: Center(
                              child: AnimatedContainer(
                                duration: const Duration(milliseconds: 140),
                                width: a == value ? 22 : 8,
                                height: a == value ? 12 : 8,
                                decoration: BoxDecoration(
                                  color: a == value ? FjColors.purple : FjInk.fillPressed,
                                  borderRadius: BorderRadius.circular(a == value ? 3 : 4),
                                ),
                              ),
                            ),
                          ),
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
}

/// “预设”：把调好的一套样式起个名字存下来，下次点一下换上。
class _PresetButton extends StatefulWidget {
  const _PresetButton({required this.controller, required this.onApply});

  final WatermarkController controller;
  final ValueChanged<WatermarkPreset> onApply;

  @override
  State<_PresetButton> createState() => _PresetButtonState();
}

class _PresetButtonState extends State<_PresetButton> {
  final _menu = GlobalKey<PopupMenuButtonState<Object>>();

  WatermarkController get _c => widget.controller;

  Future<void> _save() async {
    final name = await showFjDialog<String>(context, builder: (_) => _PresetNameDialog(controller: _c));
    if (name == null || !mounted) return;
    if (_c.savePreset(name) case final problem?) showToast(context, problem);
  }

  @override
  Widget build(BuildContext context) {
    return PopupMenuButton<Object>(
      key: _menu,
      tooltip: '',
      position: PopupMenuPosition.under,
      color: Colors.white,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      constraints: const BoxConstraints(minWidth: 230, maxWidth: 280),
      onSelected: (v) {
        if (v is WatermarkPreset) {
          widget.onApply(v);
        } else {
          _save();
        }
      },
      itemBuilder: (menu) {
        final presets = _c.presets;
        return [
          if (presets.isEmpty)
            const PopupMenuItem(
              enabled: false,
              height: 40,
              padding: EdgeInsets.only(left: 14),
              child: Text('还没有预设', style: TextStyle(fontSize: 14, color: FjInk.caption)),
            ),
          for (final x in presets)
            PopupMenuItem(
              value: x,
              height: 40,
              padding: const EdgeInsets.only(left: 14),
              child: Row(
                children: [
                  // 正在用的那一套打勾。
                  Icon(
                    Icons.check_rounded,
                    size: 17,
                    color: x.style == _c.style ? FjColors.purple : Colors.transparent,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      x.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 14),
                    ),
                  ),
                  // 垃圾桶占满这一行右边一整块，点偏一点也不会误换上这套；不参与键盘切换，免得按回车误删。
                  ExcludeFocus(
                    child: IconButton(
                      tooltip: '删掉这套预设',
                      iconSize: 17,
                      constraints: const BoxConstraints.tightFor(width: 44, height: 40),
                      padding: EdgeInsets.zero,
                      color: FjInk.caption,
                      icon: const Icon(Icons.delete_outline_rounded),
                      onPressed: () {
                        Navigator.of(menu).pop();
                        if (!mounted || _c.disposed) return;
                        _c.deletePreset(x.name);
                        showToast(context, '已删掉预设“${x.name}”');
                      },
                    ),
                  ),
                ],
              ),
            ),
          const PopupMenuDivider(),
          const PopupMenuItem(
            value: #save,
            height: 40,
            padding: EdgeInsets.only(left: 14),
            child: Row(
              children: [
                Icon(Icons.add_rounded, size: 17, color: FjInk.body),
                SizedBox(width: 8),
                Text('把现在的样式存成预设…', style: TextStyle(fontSize: 14)),
              ],
            ),
          ),
        ];
      },
      child: FjGreyButton(
        label: '预设',
        icon: Icons.bookmarks_outlined,
        width: 84,
        height: 32,
        fontSize: 15,
        onPressed: () => _menu.currentState?.showButtonMenu(),
      ),
    );
  }
}

/// 给预设起名字。和已有的重名时说明会换掉那一套。
class _PresetNameDialog extends StatefulWidget {
  const _PresetNameDialog({required this.controller});

  final WatermarkController controller;

  @override
  State<_PresetNameDialog> createState() => _PresetNameDialogState();
}

class _PresetNameDialogState extends State<_PresetNameDialog> {
  final _name = TextEditingController();
  bool _done = false;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final clean = watermarkPresetName(_name.text);
    final c = widget.controller;
    final same = c.presets.any((x) => x.name == clean);
    final full = !same && c.presets.length >= kWatermarkPresetLimit;
    final ok = clean.isNotEmpty && !full;
    void submit() {
      // 中文输入法还在选词时按回车是选词，不是“存下来”；也不重复关两次。
      if (!ok || _done || _name.value.composing.isValid) return;
      _done = true;
      Navigator.of(context).pop(clean);
    }

    return FjDialog(
      width: 380,
      onEnter: submit,
      children: [
        const FjDialogHeader('存成预设', subtitle: '只存样式，水印文字和图片不跟着存'),
        TextField(
          controller: _name,
          autofocus: true,
          maxLength: kWatermarkPresetNameLimit,
          onChanged: (_) => setState(() {}),
          onSubmitted: (_) => submit(),
          style: const TextStyle(fontSize: 15, color: FjColors.text),
          cursorColor: FjColors.purple,
          decoration: InputDecoration(
            hintText: '起个名字，比如“右下角白字”',
            hintStyle: const TextStyle(color: FjColors.textFaint, fontSize: 15),
            counterText: '',
            isDense: true,
            contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
            filled: true,
            fillColor: FjColors.button,
            enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
              borderSide: const BorderSide(color: FjColors.purple, width: 1.5),
            ),
          ),
        ),
        // 这一行一直占着位置，出不出提示对话框都一样高。
        SizedBox(
          height: 26,
          child: Align(
            alignment: Alignment.bottomLeft,
            child: Text(
              same
                  ? '已经有一套叫这个名字的，会换成现在的样式'
                  : full
                  ? '预设最多存 $kWatermarkPresetLimit 套，先删掉不用的'
                  : '',
              style: FjType.caption,
            ),
          ),
        ),
        FjDialogActions([
          FjAction.secondary('取消', () => Navigator.of(context).pop(), autofocus: false),
          FjAction('存下来', ok ? submit : null, autofocus: false),
        ], top: 12),
      ],
    );
  }
}
