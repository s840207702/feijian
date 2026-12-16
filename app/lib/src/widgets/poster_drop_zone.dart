import 'dart:math' as math;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:material_ui/material_ui.dart';

import '../services/desktop_window.dart';
import '../theme.dart';
import 'drop_gate.dart';
import 'window_drag_area.dart';

/// 4.0 的“海报即拖放区”：整张海报接收拖入的文件或文件夹。
///
/// 沿用 4.0 的交互：双击切换模式、按住拖动移动窗口；海报按原始比例完整显示，圆角、细边框加柔和阴影。
/// 海报比例从图片本身读取，横版、竖版海报都不会被裁切。
/// 5.1 的海报是浅色插画，图里不放文字：[hint] 写在海报底部的留白里，[modes] 在顶部显示模式切换条
/// （单击切换，双击海报照样切换）。
/// [overlay] 叠在海报上（例如状态标签），坐标以海报本身为准；尽量别挡住海报内容。
///
/// 5.37.0 起桌面上有几处轻微的动效：鼠标在海报上移动时海报跟着微微倾斜、表面有一点跟着走的光泽；
/// 拖着文件进来时海报浮起一点、阴影透出紫色；松手时从落点泛起一圈涟漪。系统设置了“减弱动态效果”时都不动。
/// 海报上叠着要点的东西（卡片、按钮）时把 [followMouse] 关掉：鼠标挪过去点的时候海报不歪，按钮不跟着跑；
/// 拖着文件进来时照样倾斜、浮起（5.38.0）。
class PosterDropZone extends StatefulWidget {
  const PosterDropZone({
    super.key,
    required this.poster,
    required this.onPaths,
    this.onDoubleTap,
    this.onTap,
    this.enabled = true,
    this.busy = false,
    this.busyText,
    this.disabledText,
    this.overlay = const [],
    this.radius = 20,
    this.shadow = true,
    this.aspect,
    this.hint,
    this.modes = const [],
    this.modeIndex = 0,
    this.onModeSelected,
    this.followMouse = true,
  });

  /// 鼠标在海报上移动时海报跟着倾斜、有光泽。海报上有要点的东西时传 false。
  final bool followMouse;

  /// 海报底部的操作提示，例如“拖入视频或文件夹，提取音频”。
  final String? hint;

  /// 模式名称（两个以上时在海报顶部显示切换条），当前是第 [modeIndex] 个。
  final List<String> modes;
  final int modeIndex;
  final ValueChanged<int>? onModeSelected;

  /// 指定显示比例（图片按此比例裁切铺满），不按海报原比例留白（4.0 字幕页）。
  final double? aspect;

  /// 圆角半径：多数页面 20，加壳 15（4.0）。
  final double radius;

  /// 4.0 多数海报带柔和阴影，加壳页没有。
  final bool shadow;

  final String poster;
  final ValueChanged<List<String>> onPaths;
  final VoidCallback? onDoubleTap;

  /// 先把要切换的几张海报解码好、记下比例（例如加壳“单个 / 拼贴”的四张）：切换时直接画，不闪空白、不跳大小。
  static void warmUp(BuildContext context, List<String> posters) {
    for (final poster in posters) {
      final image = AssetImage(poster);
      precacheImage(image, context, onError: (_, _) {});
      if (PosterDropZoneState._aspects.containsKey(poster)) continue;
      final stream = image.resolve(createLocalImageConfiguration(context));
      late final ImageStreamListener listener;
      listener = ImageStreamListener((info, _) {
        PosterDropZoneState._aspects[poster] = info.image.width / info.image.height;
        stream.removeListener(listener);
      }, onError: (_, _) => stream.removeListener(listener));
      stream.addListener(listener);
    }
  }

  /// 移动端没有拖放，单击海报选择文件。
  final VoidCallback? onTap;
  final bool enabled;
  final bool busy;

  /// 忙碌时遮罩上的文字，默认“正在读取文件…”。
  final String? busyText;
  final String? disabledText;
  final List<Widget> overlay;

  @override
  State<PosterDropZone> createState() => PosterDropZoneState();
}

class PosterDropZoneState extends State<PosterDropZone> with TickerProviderStateMixin {
  bool _hovering = false;

  /// 倾斜方向（-1～1，海报中心是 0）、光泽的位置（0～1），鼠标或拖着的文件不在海报上时为 null。
  Offset _tilt = Offset.zero;
  Offset? _gloss;

  /// 海报在拖放区里的位置（拖放事件的坐标是整个拖放区的）。
  Rect _posterRect = Rect.zero;

  /// 松手时的涟漪：从哪里泛起（海报上的坐标）。
  late final _ripple = AnimationController(vsync: this, duration: const Duration(milliseconds: 1400));
  Offset? _rippleAt;

  bool get _motion => isDesktop && !MediaQuery.disableAnimationsOf(context);

  /// 处理中的动效：一道紫光沿着海报边框绕圈、一道柔光从海报上扫过。一圈 2.6 秒。
  late final _work = AnimationController(vsync: this, duration: const Duration(milliseconds: 2600));

  /// 按忙不忙开关处理中的动效（画完这一帧再改，不在 build 里动动画；测试里不动）。
  void _updateWork(bool on) {
    if (on == _work.isAnimating) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (on && !_work.isAnimating) {
        _work.repeat();
      } else if (!on && _work.isAnimating) {
        _work
          ..stop()
          ..value = 0;
      }
    });
  }

  /// 测试用：从海报上的 [at] 泛起涟漪（桌面拖放在测试里模拟不了）。
  @visibleForTesting
  void debugRipple(Offset at) {
    _rippleAt = at;
    _ripple.forward(from: 0);
    setState(() {});
  }

  /// 测试用：像拖着文件悬停在海报的 [at] 上（null 是拖走了）。
  @visibleForTesting
  void debugDragOver(Offset? at) {
    setState(() => _hovering = at != null);
    if (at == null) {
      _leave();
    } else {
      _point(at);
    }
  }

  /// 指针（鼠标或拖着的文件）在海报上的位置，海报坐标。
  void _point(Offset local) {
    // 处理中、不能拖的时候海报不跟着倾斜（不然一直歪着）。
    if (!_motion || _posterRect.isEmpty || widget.busy || !widget.enabled) return;
    final size = _posterRect.size;
    final u = Offset((local.dx / size.width).clamp(0.0, 1.0), (local.dy / size.height).clamp(0.0, 1.0));
    setState(() {
      _tilt = Offset(u.dx * 2 - 1, u.dy * 2 - 1);
      _gloss = u;
    });
  }

  void _leave() {
    if (_gloss == null && _tilt == Offset.zero) return;
    setState(() {
      _tilt = Offset.zero;
      _gloss = null;
    });
  }

  /// 海报宽高比缓存，切换海报时不闪动。
  static final Map<String, double> _aspects = {};
  ImageStream? _stream;
  ImageStreamListener? _listener;

  /// 新海报的比例还没读出来时沿用上一张的，不先跳成 4:3 再跳回来。
  double? _lastAspect;

  double get _aspect => _aspects[widget.poster] ?? _lastAspect ?? 4 / 3;

  /// 按下的位置：鼠标拖出几个点才算拖窗口（双击时手抖一下不会被当成拖动，双击不再丢）。
  Offset? _down;
  bool _dragging = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _resolveAspect();
  }

  @override
  void didUpdateWidget(PosterDropZone oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.followMouse && !widget.followMouse && !_hovering) _leave();
    if (oldWidget.poster != widget.poster) {
      _lastAspect = _aspects[oldWidget.poster] ?? _lastAspect;
      _resolveAspect();
    }
  }

  void _resolveAspect() {
    if (_aspects.containsKey(widget.poster)) return;
    _stopListening();
    final poster = widget.poster;
    _stream = AssetImage(poster).resolve(createLocalImageConfiguration(context));
    _listener = ImageStreamListener((info, _) {
      _aspects[poster] = info.image.width / info.image.height;
      if (mounted) setState(() {});
      _stopListening();
    });
    _stream!.addListener(_listener!);
  }

  void _stopListening() {
    if (_stream != null && _listener != null) _stream!.removeListener(_listener!);
    _stream = null;
    _listener = null;
  }

  @override
  void dispose() {
    _stopListening();
    _ripple.dispose();
    _work.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(widget.radius);
    final accepting = widget.enabled && !widget.busy;
    final canDrop = accepting && canAcceptDrop(context);
    // 拖着文件悬停时页面被切走、弹出对话框或开始读取，DropTarget 不会再发“离开”事件，悬停高亮会一直留着。
    if (!canDrop && _hovering) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() => _hovering = false);
      });
    }
    final hovering = _hovering && canDrop;

    final motion = _motion;
    final working = widget.busy && motion && !underTest;
    _updateWork(working);
    // 拖着文件进来时浮起一点，阴影透出紫色。
    final lifted = hovering && motion;
    return DropTarget(
      enable: canDrop,
      onDragEntered: (_) => setState(() => _hovering = true),
      onDragUpdated: (d) => _point(d.localPosition - _posterRect.topLeft),
      onDragExited: (_) {
        setState(() => _hovering = false);
        _leave();
      },
      onDragDone: (details) {
        setState(() => _hovering = false);
        _leave();
        final paths = details.files.map((f) => f.path).where((path) => path.isNotEmpty).toList();
        if (paths.isEmpty) return;
        if (motion) {
          _rippleAt = details.localPosition - _posterRect.topLeft;
          _ripple.forward(from: 0);
        }
        if (isDesktop) DesktopWindow.bringToFront();
        widget.onPaths(paths);
      },
      child: LayoutBuilder(
        builder: (context, box) {
          // 和下面 Center + AspectRatio 摆出来的位置一样：按比例放进可用空间、居中。
          final a = widget.aspect ?? _aspect;
          final w = math.min(box.maxWidth, box.maxHeight * a), h = w / a;
          _posterRect = Rect.fromLTWH((box.maxWidth - w) / 2, (box.maxHeight - h) / 2, w, h);
          return _poster(context, radius, accepting, hovering, motion, lifted, working);
        },
      ),
    );
  }

  Widget _poster(
    BuildContext context,
    BorderRadius radius,
    bool accepting,
    bool hovering,
    bool motion,
    bool lifted,
    bool working,
  ) {
    return Center(
      child: AspectRatio(
        aspectRatio: widget.aspect ?? _aspect,
        // 模式切换条放在海报的手势区之外：否则单击要等双击判定超时才生效，双击切换条还会再切一次。
        child: Stack(
          fit: StackFit.expand,
          children: [
            MouseRegion(
              onHover: motion && widget.followMouse ? (e) => _point(e.localPosition) : null,
              onExit: (_) => _leave(),
              child: TweenAnimationBuilder<Offset>(
                tween: Tween(end: motion && accepting ? _tilt : Offset.zero),
                duration: const Duration(milliseconds: 260),
                curve: Curves.easeOutCubic,
                builder: (context, t, child) => TweenAnimationBuilder<double>(
                  tween: Tween(end: lifted ? 1.0 : 0.0),
                  duration: const Duration(milliseconds: 220),
                  curve: Curves.easeOutCubic,
                  builder: (context, lift, child) {
                    // 最多倾斜约 5 度，浮起时放大 1.5%。
                    final m = Matrix4.identity()
                      ..setEntry(3, 2, 0.0016)
                      ..rotateX(-t.dy * 0.085)
                      ..rotateY(t.dx * 0.085)
                      ..multiply(Matrix4.diagonal3Values(1 + 0.015 * lift, 1 + 0.015 * lift, 1));
                    return Transform(alignment: Alignment.center, transform: m, child: child);
                  },
                  child: child,
                ),
                child: Listener(
                  onPointerDown: (e) {
                    // 按在叠加层里自己要拖的控件上（例如对比线）时不拖窗口。
                    _down = NoWindowDrag.claims(e.pointer) ? null : e.position;
                    _dragging = false;
                  },
                  onPointerMove: (e) {
                    if (!isDesktop || _dragging || _down == null) return;
                    if ((e.position - _down!).distance < 6) return;
                    _dragging = true;
                    DesktopWindow.startDragging();
                  },
                  child: GestureDetector(
                    // 读取文件期间不响应双击（切换模式会和正在准备的这一批对不上）；不可用时不弹选择文件。
                    onDoubleTap: widget.busy ? null : widget.onDoubleTap,
                    onTap: accepting ? widget.onTap : null,
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 150),
                      foregroundDecoration: BoxDecoration(
                        borderRadius: radius,
                        border: hovering
                            ? Border.all(color: FjColors.purple, width: 2)
                            : Border.all(color: FjColors.posterBorder),
                      ),
                      decoration: BoxDecoration(
                        borderRadius: radius,
                        boxShadow: widget.shadow
                            ? [
                                lifted
                                    ? const BoxShadow(color: Color(0x336200EE), blurRadius: 34, offset: Offset(0, 12))
                                    : const BoxShadow(color: Color(0x14301A60), blurRadius: 20, offset: Offset(0, 4)),
                              ]
                            : null,
                      ),
                      child: ClipRRect(
                        borderRadius: radius,
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            AnimatedSwitcher(
                              duration: const Duration(milliseconds: 320),
                              switchInCurve: Curves.easeOutCubic,
                              switchOutCurve: Curves.easeInCubic,
                              // 默认布局给子组件的是松约束，图片会按自身比例缩小；铺满后 BoxFit.cover 才生效。
                              layoutBuilder: (current, previous) =>
                                  Stack(fit: StackFit.expand, children: [...previous, ?current]),
                              // 新海报淡入、从略小放大到原大，旧海报淡出：换模式时有过渡，不是一下子变。
                              transitionBuilder: (child, animation) => FadeTransition(
                                opacity: animation,
                                child: ScaleTransition(
                                  scale: Tween(begin: 0.96, end: 1.0).animate(animation),
                                  child: child,
                                ),
                              ),
                              child: Image.asset(
                                widget.poster,
                                key: ValueKey(widget.poster),
                                fit: BoxFit.cover,
                                filterQuality: FilterQuality.medium,
                                gaplessPlayback: true,
                              ),
                            ),
                            if (widget.hint case final hint?)
                              Positioned(
                                left: 12,
                                right: 12,
                                bottom: 16,
                                child: IgnorePointer(
                                  child: AnimatedSwitcher(
                                    duration: const Duration(milliseconds: 220),
                                    child: Text(
                                      hint,
                                      key: ValueKey(hint),
                                      textAlign: TextAlign.center,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(fontSize: pt(7.5), color: FjColors.posterHint),
                                    ),
                                  ),
                                ),
                              ),
                            // 表面一点跟着鼠标走的光泽，像玻璃。
                            IgnorePointer(
                              child: AnimatedOpacity(
                                opacity: _gloss != null && accepting ? 1 : 0,
                                duration: const Duration(milliseconds: 260),
                                child: DecoratedBox(
                                  decoration: BoxDecoration(
                                    gradient: RadialGradient(
                                      center: Alignment((_gloss?.dx ?? 0.5) * 2 - 1, (_gloss?.dy ?? 0.5) * 2 - 1),
                                      radius: 0.6,
                                      colors: const [Color(0x59FFFFFF), Color(0x00FFFFFF)],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            if (hovering) const _Veil(icon: Icons.file_download_outlined, text: '松开即可开始处理'),
                            // 松手时从落点泛起的涟漪。
                            if (_rippleAt case final at?)
                              IgnorePointer(
                                child: AnimatedBuilder(
                                  animation: _ripple,
                                  builder: (context, _) => _ripple.isAnimating
                                      ? CustomPaint(painter: _RipplePainter(at, _ripple.value))
                                      : const SizedBox.shrink(),
                                ),
                              ),
                            if (widget.busy)
                              working
                                  ? _WorkingVeil(
                                      text: widget.busyText ?? '正在读取文件…',
                                      animation: _work,
                                      radius: widget.radius,
                                    )
                                  : _Veil(text: widget.busyText ?? '正在读取文件…', spinner: true),
                            if (!widget.enabled && widget.disabledText != null)
                              _Veil(icon: Icons.warning_amber_rounded, text: widget.disabledText!),
                            ...widget.overlay,
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            if (widget.modes.length > 1 && !hovering && !widget.busy && widget.enabled)
              Positioned(
                top: 12,
                left: 0,
                right: 0,
                child: Center(
                  child: ModeSwitch(modes: widget.modes, index: widget.modeIndex, onSelected: widget.onModeSelected),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// 处理中盖在海报上的一层（5.37.0）：遮罩比静止时薄，海报看得见；一道柔光从左往右扫过海报，
/// 一道紫光带着渐隐的尾巴沿着边框绕圈（不用再转圈圈），中间是在做什么。
class _WorkingVeil extends StatelessWidget {
  const _WorkingVeil({required this.text, required this.animation, required this.radius});

  final String text;
  final Animation<double> animation;
  final double radius;

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      const ColoredBox(color: Color(0xB8FAF9FE)),
      AnimatedBuilder(
        animation: animation,
        builder: (context, _) => CustomPaint(painter: _WorkPainter(animation.value, radius)),
      ),
      Center(
        child: Padding(
          padding: const EdgeInsets.only(bottom: 20),
          child: Text(
            text,
            textAlign: TextAlign.center,
            style: const TextStyle(
              color: FjColors.purple,
              fontSize: 16,
              fontWeight: FontWeight.bold,
              // 字压在海报上：垫一圈白光，看得清。
              shadows: [
                Shadow(color: Colors.white, blurRadius: 10),
                Shadow(color: Colors.white, blurRadius: 4),
              ],
            ),
          ),
        ),
      ),
    ],
  );
}

class _WorkPainter extends CustomPainter {
  _WorkPainter(this.t, this.radius);

  final double t;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    // 柔光：一条斜的浅色光带从左往右扫过（一圈里前 60% 的时间在扫，后面歇一下）。
    final sweep = (t / 0.6).clamp(0.0, 1.0);
    if (sweep < 1) {
      final band = size.width * 0.35;
      final x = -band + (size.width + band * 2) * Curves.easeInOut.transform(sweep);
      final rect = Rect.fromLTWH(x - band, 0, band * 2, size.height);
      canvas.drawRect(
        rect,
        Paint()
          ..shader = const LinearGradient(
            begin: Alignment(-1, -0.35),
            end: Alignment(1, 0.35),
            colors: [Color(0x00FFFFFF), Color(0x8CFFFFFF), Color(0x00FFFFFF)],
          ).createShader(rect),
      );
    }

    // 边框上绕圈的紫光：头亮、尾巴渐隐，底下垫一层模糊的光晕。
    const stroke = 3.0;
    final path = Path()
      ..addRRect(RRect.fromRectAndRadius((Offset.zero & size).deflate(stroke / 2), Radius.circular(radius - 1)));
    final metric = path.computeMetrics().first;
    final len = metric.length;
    final head = len * t;
    final tail = len * 0.28;
    const pieces = 28;
    for (var i = 0; i < pieces; i++) {
      final a = i / pieces, b = (i + 1) / pieces;
      final alpha = b * b;
      final start = head - tail * (1 - a), end = head - tail * (1 - b);
      final seg = Path();
      for (final (s0, s1) in _wrap(start, end, len)) {
        seg.addPath(metric.extractPath(s0, s1), Offset.zero);
      }
      canvas
        ..drawPath(
          seg,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = stroke * 3
            ..strokeCap = StrokeCap.round
            ..color = Color.fromRGBO(98, 0, 238, 0.16 * alpha)
            ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 6),
        )
        ..drawPath(
          seg,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = stroke
            ..strokeCap = StrokeCap.round
            ..color = Color.fromRGBO(98, 0, 238, 0.9 * alpha),
        );
    }
  }

  /// 一段可能跨过起点：拆成首尾两段。
  static Iterable<(double, double)> _wrap(double start, double end, double len) sync* {
    var s0 = start % len, s1 = end % len;
    if (s0 < 0) s0 += len;
    if (s1 < 0) s1 += len;
    if (s0 <= s1) {
      yield (s0, s1);
    } else {
      yield (s0, len);
      yield (0, s1);
    }
  }

  @override
  bool shouldRepaint(_WorkPainter old) => old.t != t;
}

/// 松手时的涟漪：三圈紫色的环从落点一圈接一圈泛开、变淡，最里面带一点白光。
class _RipplePainter extends CustomPainter {
  _RipplePainter(this.center, this.t);

  final Offset center;
  final double t;

  @override
  void paint(Canvas canvas, Size size) {
    final reach = size.longestSide * 0.7;
    for (var k = 0; k < 3; k++) {
      final p = ((t - k * 0.14) / 0.72).clamp(0.0, 1.0);
      if (p <= 0 || p >= 1) continue;
      final r = reach * Curves.easeOutCubic.transform(p);
      final fade = 1 - p;
      if (k == 0) {
        canvas.drawCircle(
          center,
          r,
          Paint()
            ..shader = RadialGradient(colors: [Color.fromRGBO(255, 255, 255, 0.28 * fade), const Color(0x00FFFFFF)])
                .createShader(Rect.fromCircle(center: center, radius: math.max(r, 1))),
        );
      }
      canvas.drawCircle(
        center,
        r,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3.2 * fade + 0.8
          ..color = Color.fromRGBO(98, 0, 238, 0.5 * fade),
      );
    }
  }

  @override
  bool shouldRepaint(_RipplePainter old) => old.t != t || old.center != center;
}

/// 海报顶部的模式切换条：白底细边胶囊，当前模式为紫底白字。
/// 几格一样宽，紫色底块在格子之间滑过去（不是这格褪色、那格变色），字色跟着渐变。
class ModeSwitch extends StatelessWidget {
  const ModeSwitch({super.key, required this.modes, required this.index, this.onSelected});

  final List<String> modes;
  final int index;
  final ValueChanged<int>? onSelected;

  static const _duration = Duration(milliseconds: 260);

  @override
  Widget build(BuildContext context) {
    final n = modes.length;
    return GlassPill(
      child: IntrinsicWidth(
        child: Stack(
          children: [
            Positioned.fill(
              child: AnimatedAlign(
                duration: _duration,
                curve: Curves.easeOutCubic,
                alignment: Alignment(n == 1 ? 0 : -1 + 2 * index / (n - 1), 0),
                child: FractionallySizedBox(
                  widthFactor: 1 / n,
                  heightFactor: 1,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: FjColors.purple,
                      borderRadius: BorderRadius.circular(16),
                      boxShadow: const [BoxShadow(color: Color(0x336200EE), blurRadius: 6, offset: Offset(0, 2))],
                    ),
                  ),
                ),
              ),
            ),
            Row(
              children: [
                for (var i = 0; i < n; i++)
                  Expanded(
                    child: MouseRegion(
                      cursor: i == index || onSelected == null ? MouseCursor.defer : SystemMouseCursors.click,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: i == index || onSelected == null ? null : () => onSelected!(i),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 5),
                          child: AnimatedDefaultTextStyle(
                            duration: _duration,
                            curve: Curves.easeOutCubic,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: pt(7),
                              fontWeight: FontWeight.w600,
                              color: i == index ? Colors.white : FjColors.text,
                            ),
                            child: Text(modes[i]),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _Veil extends StatelessWidget {
  const _Veil({required this.text, this.icon, this.spinner = false});

  final String text;
  final IconData? icon;
  final bool spinner;

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: const Color(0xE6FAF9FE),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (spinner)
            const SizedBox(
              width: 34,
              height: 34,
              child: CircularProgressIndicator(strokeWidth: 3, color: FjColors.purple),
            )
          else if (icon != null)
            Icon(icon, size: 40, color: FjColors.purple),
          const SizedBox(height: 12),
          Text(
            text,
            textAlign: TextAlign.center,
            style: const TextStyle(color: FjColors.purple, fontSize: 16, fontWeight: FontWeight.bold),
          ),
        ],
      ),
    );
  }
}

/// 叠在海报上的白色胶囊，用于模式切换、停止等。里面的文字用深色（[FjColors.text]）。
class GlassPill extends StatelessWidget {
  const GlassPill({super.key, required this.child, this.padding = const EdgeInsets.all(3)});

  final Widget child;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: const Color(0xEBFFFFFF),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: FjColors.posterBorder),
        boxShadow: const [BoxShadow(color: Color(0x0F301A60), blurRadius: 8, offset: Offset(0, 2))],
      ),
      child: child,
    );
  }
}
