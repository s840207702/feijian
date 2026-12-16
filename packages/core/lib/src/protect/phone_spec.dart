/// 自己画的手机壳：每个机型只记尺寸和几样特征，壳图由程序按这些数字画出来（不用别人的壳图，开源没有版权顾虑，
/// 加新机型只是加一条数据）。
///
/// 尺寸按真机：机身长宽（毫米，取官方规格）、屏幕分辨率和像素密度。画出来的壳按屏幕的原始像素大小，
/// 1 毫米 = ppi / 25.4 像素。按键位置、屏幕圆角、开孔大小是照产品图估的，看着像就行。
library;

/// 屏幕上方的开孔。
enum PhoneCutout {
  /// 药丸形：iPhone 的灵动岛，华为、荣耀的前摄 + 3D 人脸识别。
  pill,

  /// 圆形挖孔。
  punchHole,
}

/// 侧边按键：在机身哪一边、上沿离机身顶部多少毫米、多长。
class PhoneButton {
  const PhoneButton({required this.right, required this.top, required this.length, this.flush = false});

  final bool right;
  final double top;
  final double length;

  /// 和边框齐平的按键（iPhone 16 起的相机控制）：只画一道深色的嵌入面，不凸出来。
  final bool flush;
}

/// 一种配色：边框的主色，亮面和暗面按主色算出来。颜色是 0xAARRGGBB。
class PhoneFinish {
  const PhoneFinish(this.name, this.metal);

  final String name;
  final int metal;

  int get highlight => _mix(metal, 0xFFFFFFFF, _luma(metal) < 0.3 ? 0.42 : 0.62);
  int get shadow => _mix(metal, 0xFF000000, _luma(metal) < 0.3 ? 0.55 : 0.45);

  @override
  bool operator ==(Object other) => other is PhoneFinish && other.name == name && other.metal == metal;

  @override
  int get hashCode => Object.hash(name, metal);
}

double _luma(int c) => (0.299 * ((c >> 16) & 0xFF) + 0.587 * ((c >> 8) & 0xFF) + 0.114 * (c & 0xFF)) / 255;

int _mix(int a, int b, double t) {
  int ch(int shift) => (((a >> shift) & 0xFF) * (1 - t) + ((b >> shift) & 0xFF) * t).round();
  return 0xFF000000 | (ch(16) << 16) | (ch(8) << 8) | ch(0);
}

class PhoneSpec {
  const PhoneSpec({
    required this.id,
    required this.brand,
    required this.label,
    required this.bodyWidth,
    required this.bodyHeight,
    required this.screenPixelWidth,
    required this.screenPixelHeight,
    required this.ppi,
    required this.screenRadius,
    required this.cutout,
    required this.cutoutWidth,
    required this.cutoutHeight,
    required this.cutoutTop,
    required this.buttons,
    required this.finishes,
    this.cutoutLeft,
    this.metal = 0.9,
    this.buttonDepth = 0.55,
    this.curved = false,
    this.antennaLines = false,
  });

  /// 存设置用，改了用户记住的机型会找不到（找不到时退回第一个）。
  final String id;
  final String brand;
  final String label;

  /// 机身外形，毫米。
  final double bodyWidth;
  final double bodyHeight;

  /// 屏幕分辨率（像素）和像素密度。
  final int screenPixelWidth;
  final int screenPixelHeight;
  final int ppi;

  /// 屏幕圆角，像素。
  final double screenRadius;

  final PhoneCutout cutout;

  /// 开孔的宽、高（挖孔时宽高相同）、离屏幕顶部的距离，像素。
  final double cutoutWidth;
  final double cutoutHeight;
  final double cutoutTop;

  /// 开孔离屏幕左边的距离（像素）；null 是居中。
  final double? cutoutLeft;

  final List<PhoneButton> buttons;
  final List<PhoneFinish> finishes;

  /// 正面看得到的金属边框宽度，毫米（剩下的是黑边）。曲面屏的边框从正面看很窄。
  final double metal;

  /// 按键凸出机身多少毫米。
  final double buttonDepth;

  /// 曲面屏：边框反光更宽更柔。
  final bool curved;

  /// 金属边框上的天线隔断（iPhone 有）。
  final bool antennaLines;

  double get pxPerMm => ppi / 25.4;

  PhoneLayout get layout {
    int even(double v) => (v / 2).round() * 2;
    final bodyW = even(bodyWidth * pxPerMm);
    final bodyH = even(bodyHeight * pxPerMm);
    // 曲面屏的屏幕绕到侧面，正面看屏幕比分辨率算出来的窄：至少留出边框和一点黑边。
    final minBorder = (metal + 0.35) * pxPerMm;
    final screenW = (bodyW - 2 * minBorder).clamp(0, screenPixelWidth).toDouble();
    final screenH = (bodyH - 2 * minBorder).clamp(0, screenPixelHeight).toDouble();
    // 四周留出按键凸出的位置，再多留几像素给抗锯齿。
    final margin = (buttonDepth * pxPerMm).ceil() + 6;
    return PhoneLayout(
      frameWidth: bodyW + 2 * margin,
      frameHeight: bodyH + 2 * margin,
      bodyX: margin.toDouble(),
      bodyY: margin.toDouble(),
      bodyWidth: bodyW.toDouble(),
      bodyHeight: bodyH.toDouble(),
      screenX: margin + (bodyW - screenW) / 2,
      screenY: margin + (bodyH - screenH) / 2,
      screenWidth: screenW,
      screenHeight: screenH,
      screenRadius: screenRadius,
      metal: metal * pxPerMm,
      pxPerMm: pxPerMm,
    );
  }
}

/// 壳图里各部分的位置，像素。
class PhoneLayout {
  const PhoneLayout({
    required this.frameWidth,
    required this.frameHeight,
    required this.bodyX,
    required this.bodyY,
    required this.bodyWidth,
    required this.bodyHeight,
    required this.screenX,
    required this.screenY,
    required this.screenWidth,
    required this.screenHeight,
    required this.screenRadius,
    required this.metal,
    required this.pxPerMm,
  });

  final int frameWidth;
  final int frameHeight;
  final double bodyX;
  final double bodyY;
  final double bodyWidth;
  final double bodyHeight;
  final double screenX;
  final double screenY;
  final double screenWidth;
  final double screenHeight;
  final double screenRadius;
  final double metal;
  final double pxPerMm;

  /// 屏幕左右两边（金属 + 黑边）的宽度。
  double get border => (bodyWidth - screenWidth) / 2;

  /// 机身外圈的圆角：和屏幕圆角同心。
  double get bodyRadius => screenRadius + border;
}

// ---------------------------------------------------------------------------
// 机型
// ---------------------------------------------------------------------------

/// iPhone 的按键：左边操作按钮（或静音拨片）和两个音量键，右边电源键，16 起右下有相机控制。
/// 位置按 6.1/6.3 英寸机身（约 147～150 毫米）估，大机身按长度等比放。
List<PhoneButton> _appleButtons(double height, {bool cameraControl = true}) {
  final k = height / 149.6;
  return [
    PhoneButton(right: false, top: 28.5 * k, length: 7),
    PhoneButton(right: false, top: 41 * k, length: 10.5),
    PhoneButton(right: false, top: 55 * k, length: 10.5),
    PhoneButton(right: true, top: 45 * k, length: 17),
    if (cameraControl) PhoneButton(right: true, top: 97 * k, length: 18, flush: true),
  ];
}

/// 安卓旗舰常见的按键：右边上面音量、下面电源。[slider]：一加的三段式提示键在左边。
List<PhoneButton> _androidButtons(double height, {bool slider = false}) => [
  PhoneButton(right: true, top: height * 0.22, length: height * 0.11),
  PhoneButton(right: true, top: height * 0.37, length: height * 0.065),
  if (slider) PhoneButton(right: false, top: height * 0.2, length: height * 0.06),
];

const _black = PhoneFinish('黑色', 0xFF2E2F33);
const _white = PhoneFinish('白色', 0xFFE4E4E2);

PhoneSpec _iphone({
  required String id,
  required String label,
  required double width,
  required double height,
  required int screenWidth,
  required int screenHeight,
  required double radius,
  required List<PhoneFinish> finishes,
  bool cameraControl = true,
}) => PhoneSpec(
  id: id,
  brand: '苹果',
  label: label,
  bodyWidth: width,
  bodyHeight: height,
  screenPixelWidth: screenWidth,
  screenPixelHeight: screenHeight,
  ppi: 460,
  screenRadius: radius,
  // 灵动岛 126 × 37.33 点（@3x），离顶 11 点。
  cutout: PhoneCutout.pill,
  cutoutWidth: 378,
  cutoutHeight: 112,
  cutoutTop: 33,
  buttons: _appleButtons(height, cameraControl: cameraControl),
  finishes: finishes,
  antennaLines: true,
);

const _iphone17Pro = [PhoneFinish('宇宙橙色', 0xFFD7743C), PhoneFinish('深蓝色', 0xFF2F3C57), PhoneFinish('银色', 0xFFD9DADC)];

const _iphone16Pro = [
  PhoneFinish('沙漠色钛金属', 0xFFBFA48F),
  PhoneFinish('原色钛金属', 0xFFB9B6AE),
  PhoneFinish('黑色钛金属', 0xFF46474A),
  PhoneFinish('白色钛金属', 0xFFDCDAD5),
];

/// 全部机型，按品牌排好（加壳页按这个顺序列）。机身尺寸、分辨率、像素密度取官方规格。
final List<PhoneSpec> phoneSpecs = [
  _iphone(
    id: 'iphone17promax',
    label: 'iPhone 17 Pro Max',
    width: 78.0,
    height: 163.4,
    screenWidth: 1320,
    screenHeight: 2868,
    radius: 186,
    finishes: _iphone17Pro,
  ),
  _iphone(
    id: 'iphone17pro',
    label: 'iPhone 17 Pro',
    width: 71.9,
    height: 150.0,
    screenWidth: 1206,
    screenHeight: 2622,
    radius: 186,
    finishes: _iphone17Pro,
  ),
  _iphone(
    id: 'iphoneair',
    label: 'iPhone Air',
    width: 74.7,
    height: 156.2,
    screenWidth: 1260,
    screenHeight: 2736,
    radius: 186,
    cameraControl: true,
    finishes: const [
      PhoneFinish('天蓝色', 0xFFC6D7E6),
      PhoneFinish('浅金色', 0xFFE3CFAE),
      PhoneFinish('云白色', 0xFFE6E6E3),
      PhoneFinish('深空黑色', 0xFF2B2C2F),
    ],
  ),
  _iphone(
    id: 'iphone17',
    label: 'iPhone 17',
    width: 71.5,
    height: 149.6,
    screenWidth: 1206,
    screenHeight: 2622,
    radius: 186,
    finishes: const [
      PhoneFinish('薰衣草紫色', 0xFFC7B8DA),
      PhoneFinish('鼠尾草绿色', 0xFFB7C3A5),
      PhoneFinish('青雾蓝色', 0xFFA8BDD0),
      PhoneFinish('白色', 0xFFE6E5E2),
      PhoneFinish('黑色', 0xFF333437),
    ],
  ),
  _iphone(
    id: 'iphone16promax',
    label: 'iPhone 16 Pro Max',
    width: 77.6,
    height: 163.0,
    screenWidth: 1320,
    screenHeight: 2868,
    radius: 186,
    finishes: _iphone16Pro,
  ),
  _iphone(
    id: 'iphone16pro',
    label: 'iPhone 16 Pro',
    width: 71.5,
    height: 149.6,
    screenWidth: 1206,
    screenHeight: 2622,
    radius: 186,
    finishes: _iphone16Pro,
  ),
  _iphone(
    id: 'iphone16',
    label: 'iPhone 16',
    width: 71.6,
    height: 147.6,
    screenWidth: 1179,
    screenHeight: 2556,
    radius: 165,
    finishes: const [
      PhoneFinish('群青色', 0xFF6577C6),
      PhoneFinish('深青色', 0xFF7DA7A4),
      PhoneFinish('粉色', 0xFFE8B6CA),
      PhoneFinish('白色', 0xFFE6E5E2),
      PhoneFinish('黑色', 0xFF333437),
    ],
  ),
  _iphone(
    id: 'iphone15pro',
    label: 'iPhone 15 Pro',
    width: 70.6,
    height: 146.6,
    screenWidth: 1179,
    screenHeight: 2556,
    radius: 165,
    cameraControl: false,
    finishes: const [
      PhoneFinish('原色钛金属', 0xFFB9B6AE),
      PhoneFinish('蓝色钛金属', 0xFF4B5563),
      PhoneFinish('白色钛金属', 0xFFDCDAD5),
      PhoneFinish('黑色钛金属', 0xFF46474A),
    ],
  ),
  _iphone(
    id: 'iphone15',
    label: 'iPhone 15',
    width: 71.6,
    height: 147.6,
    screenWidth: 1179,
    screenHeight: 2556,
    radius: 165,
    cameraControl: false,
    finishes: const [
      PhoneFinish('粉色', 0xFFEFD2D6),
      PhoneFinish('黄色', 0xFFECE5BF),
      PhoneFinish('绿色', 0xFFCEDBCA),
      PhoneFinish('蓝色', 0xFFCDD7E0),
      PhoneFinish('黑色', 0xFF3A3C3E),
    ],
  ),
  // 小米 17：71.8 × 151.1 毫米，6.3 英寸 2656 × 1220、460 ppi；居中挖孔，四边等宽窄边。
  PhoneSpec(
    id: 'xiaomi17',
    brand: '小米',
    label: '小米 17',
    bodyWidth: 71.8,
    bodyHeight: 151.1,
    screenPixelWidth: 1220,
    screenPixelHeight: 2656,
    ppi: 460,
    screenRadius: 160,
    metal: 1.0,
    cutout: PhoneCutout.punchHole,
    cutoutWidth: 48,
    cutoutHeight: 48,
    cutoutTop: 40,
    buttons: _androidButtons(151.1),
    finishes: const [_black, _white, PhoneFinish('冰川蓝', 0xFFB9CEDF)],
  ),
  // 小米 15：71.2 × 152.3 毫米，6.36 英寸 2670 × 1200、460 ppi。
  PhoneSpec(
    id: 'xiaomi15',
    brand: '小米',
    label: '小米 15',
    bodyWidth: 71.2,
    bodyHeight: 152.3,
    screenPixelWidth: 1200,
    screenPixelHeight: 2670,
    ppi: 460,
    screenRadius: 150,
    metal: 1.0,
    cutout: PhoneCutout.punchHole,
    cutoutWidth: 50,
    cutoutHeight: 50,
    cutoutTop: 40,
    buttons: _androidButtons(152.3),
    finishes: const [_black, _white, PhoneFinish('浅绿色', 0xFFB9CDBF)],
  ),
  // 华为 Mate 70 Pro：75.3 × 164.6 毫米，6.9 英寸 2832 × 1316、453 ppi；四曲屏，居中药丸形开孔。
  PhoneSpec(
    id: 'mate70pro',
    brand: '华为',
    label: '华为 Mate 70 Pro',
    bodyWidth: 75.3,
    bodyHeight: 164.6,
    screenPixelWidth: 1316,
    screenPixelHeight: 2832,
    ppi: 453,
    screenRadius: 150,
    metal: 0.75,
    curved: true,
    cutout: PhoneCutout.pill,
    cutoutWidth: 250,
    cutoutHeight: 78,
    cutoutTop: 30,
    buttons: _androidButtons(164.6),
    finishes: const [
      PhoneFinish('曜石黑', 0xFF2A2B2E),
      PhoneFinish('雪域白', 0xFFE6E6E3),
      PhoneFinish('云杉绿', 0xFF425E50),
      PhoneFinish('风信紫', 0xFFB8A8CC),
    ],
  ),
  // 华为 Pura 80 Pro：76.1 × 163 毫米，6.8 英寸 2848 × 1276、460 ppi；居中挖孔。
  PhoneSpec(
    id: 'pura80pro',
    brand: '华为',
    label: '华为 Pura 80 Pro',
    bodyWidth: 76.1,
    bodyHeight: 163.0,
    screenPixelWidth: 1276,
    screenPixelHeight: 2848,
    ppi: 460,
    screenRadius: 150,
    metal: 0.8,
    curved: true,
    cutout: PhoneCutout.punchHole,
    cutoutWidth: 46,
    cutoutHeight: 46,
    cutoutTop: 40,
    buttons: _androidButtons(163.0),
    finishes: const [PhoneFinish('曜石黑', 0xFF2A2B2E), PhoneFinish('雪域白', 0xFFE6E6E3), PhoneFinish('金砂', 0xFFD9C59F)],
  ),
  // vivo X300 Pro：75.5 × 161.2 毫米，6.78 英寸 2800 × 1260、452 ppi；直屏居中挖孔。
  PhoneSpec(
    id: 'vivox300pro',
    brand: 'vivo',
    label: 'vivo X300 Pro',
    bodyWidth: 75.5,
    bodyHeight: 161.2,
    screenPixelWidth: 1260,
    screenPixelHeight: 2800,
    ppi: 452,
    screenRadius: 150,
    metal: 1.0,
    cutout: PhoneCutout.punchHole,
    cutoutWidth: 46,
    cutoutHeight: 46,
    cutoutTop: 38,
    buttons: _androidButtons(161.2),
    finishes: const [_black, _white, PhoneFinish('沙丘', 0xFFCDBFA6)],
  ),
  // OPPO Find X9 Pro：76.46 × 161.26 毫米，6.78 英寸 2772 × 1272、450 ppi；直屏居中挖孔。
  PhoneSpec(
    id: 'findx9pro',
    brand: 'OPPO',
    label: 'OPPO Find X9 Pro',
    bodyWidth: 76.46,
    bodyHeight: 161.26,
    screenPixelWidth: 1272,
    screenPixelHeight: 2772,
    ppi: 450,
    screenRadius: 150,
    metal: 1.0,
    cutout: PhoneCutout.punchHole,
    cutoutWidth: 46,
    cutoutHeight: 46,
    cutoutTop: 40,
    buttons: _androidButtons(161.26),
    finishes: const [_black, _white, PhoneFinish('霜雾灰', 0xFFA9ABAE)],
  ),
  // 荣耀 Magic7 Pro：77.1 × 162.7 毫米，6.8 英寸 2800 × 1280、453 ppi；四曲屏，居中药丸形开孔。
  PhoneSpec(
    id: 'magic7pro',
    brand: '荣耀',
    label: '荣耀 Magic7 Pro',
    bodyWidth: 77.1,
    bodyHeight: 162.7,
    screenPixelWidth: 1280,
    screenPixelHeight: 2800,
    ppi: 453,
    screenRadius: 150,
    metal: 0.75,
    curved: true,
    cutout: PhoneCutout.pill,
    cutoutWidth: 250,
    cutoutHeight: 76,
    cutoutTop: 30,
    buttons: _androidButtons(162.7),
    finishes: const [_black, _white, PhoneFinish('月影灰', 0xFF8E9094)],
  ),
  // 一加 13：76.5 × 162.9 毫米，6.82 英寸 3168 × 1440、510 ppi；挖孔在左上角，左边有三段式提示键。
  PhoneSpec(
    id: 'oneplus13',
    brand: '一加',
    label: '一加 13',
    bodyWidth: 76.5,
    bodyHeight: 162.9,
    screenPixelWidth: 1440,
    screenPixelHeight: 3168,
    ppi: 510,
    screenRadius: 180,
    metal: 1.0,
    cutout: PhoneCutout.punchHole,
    cutoutWidth: 52,
    cutoutHeight: 52,
    cutoutTop: 44,
    cutoutLeft: 110,
    buttons: _androidButtons(162.9, slider: true),
    finishes: const [_black, _white, PhoneFinish('蓝调时刻', 0xFF2A3D5E)],
  ),
];

/// 按 id 找机型，找不到（旧设置、删掉的机型）返回 null。
PhoneSpec? phoneSpecById(String? id) {
  for (final s in phoneSpecs) {
    if (s.id == id) return s;
  }
  return null;
}

/// 品牌按清单里第一次出现的顺序。
List<String> get phoneBrands => [
  for (final (i, s) in phoneSpecs.indexed)
    if (phoneSpecs.indexWhere((x) => x.brand == s.brand) == i) s.brand,
];
