/// 功能按钮，三行四列（也是滚轮切换的顺序）。三排是三件事，每排从左到右各有方向：
/// 剪，从粗到细（分割、混剪成批粗加工 → 过滤去停顿 → 机位：几台机位按声音对齐，准备多机位剪）；
/// 包装，从里到外（字幕在画面里 → 水印压在画面上 → 加壳套在画面外 → 运镜连壳一起动起来）；
/// 文件，从进到出（整理刚进来的素材 → 转换、觅音处理格式和声音 → 审片发出去前查）。
/// 5.23.3 起分三排；5.35.1 抠像下线；5.36.0 加审片；5.38.0 加整理，12 格满了；5.38.2 第三排改成“文件”，按进到出排；
/// 5.41.1 剪辑、封面下线，前两排的第 4 格先空着；5.42.0 包装排第 4 格加运镜；5.45.0 剪排第 4 格加画质，12 格又满了；
/// 5.46.0 画质下线（轻量模型变清晰不明显），这一格换成同步，5.46.1 改名叫机位。
class FeatureModule {
  const FeatureModule(this.id, this.name, this.tagline, this.description);

  final String id;
  final String name;
  final String tagline;
  final String description;
}

/// 按排列出；一排不满 4 个时，后面的格子空着（按钮位置照留，不往前挤）。
const moduleRows = <List<FeatureModule>>[
  // 剪：从粗到细
  [
    FeatureModule('split', '分割', '拆素材', '按随机时长或镜头变化分割视频，支持随机变速、批量处理'),
    FeatureModule('montage', '混剪', '拼成片', '从素材目录生成指定时长成片，支持顺序/乱序、静音导出'),
    FeatureModule('filter', '过滤', '去空白', '自动去除静音片段，提供稳健、精炼、紧凑三种模式'),
    FeatureModule('tongbu', '机位', '按声音对齐', '几台手机、相机、无线麦同时录同一场：按现场声音自动对齐，每台出一条对齐好的文件，拖进剪辑软件就能多机位剪'),
  ],
  // 包装：从里到外
  [
    FeatureModule('subtitle', '字幕', '提文案', '本地音视频转写，导出 SRT/TXT；支持链接下载和文案提取'),
    FeatureModule('watermark', '水印', '加保护', '给视频添加随机位置、倾斜、半透明文字水印'),
    FeatureModule('protect', '加壳', '做展示', '图片/视频套 iOS 或 Android 手机壳，支持单个、批量、拼贴'),
    FeatureModule('yunjing', '运镜', '动起来', '截图、录屏做成 3D 运镜视频：自动找重点，十种镜头风格，可出透明背景'),
  ],
  // 文件：从进到出
  [
    FeatureModule('tidy', '整理', '理素材', '下载、桌面上刚传来的一批视频、照片、录音：按类型起好名字、放进一个文件夹，重复的挑出来；先给你看，确认了才挪'),
    FeatureModule('convert', '转换', '转格式', '视频、音频、图片、PDF 转格式、改尺寸、压缩；视频还能做 GIF'),
    FeatureModule('miyin', '觅音', '处理声音', '视频、音频拖进来：提取音频、统一音量、降噪、分离人声和伴奏'),
    FeatureModule('review', '审片', '发前查', '要发的视频先查一遍：声音、开头结尾、画质、文件信息、口播里的敏感说法，能修的一键修好'),
  ],
];

/// 全部功能，按滚轮切换的顺序（一排一排往下）。
final modules = [for (final row in moduleRows) ...row];

/// 第 [index] 个功能在第几排、第几列。
(int, int) moduleCell(int index) {
  var rest = index;
  for (final (r, row) in moduleRows.indexed) {
    if (rest < row.length) return (r, rest);
    rest -= row.length;
  }
  throw RangeError.index(index, modules);
}

/// 第 [row] 排第 [col] 列是第几个功能；空格子返回 null。
int? moduleAt(int row, int col) {
  if (row >= moduleRows.length || col >= moduleRows[row].length) return null;
  return [for (final r in moduleRows.take(row)) r.length].fold<int>(0, (a, b) => a + b) + col;
}
