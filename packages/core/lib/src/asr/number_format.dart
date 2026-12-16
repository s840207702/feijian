import 'asr_transcript.dart';

/// 识别结果里的汉字数字 → 阿拉伯数字，只转“明确是数量”的：
///
/// * 带十百千万的数：`二十分钟`→`20 分钟`、`一千六百`→`1600`、`三十万`→`30万`；
/// * 单个数字后面跟量词：`六条`→`6 条`、`第三期`→`第 3 期`（“一”和“两”不转：`一条条`、`两周`照旧）；
/// * 年份 `二零二五年`→`2025 年`，四位以上的数字串；百分数 `百分之三十`→`30%`；
/// * 小数只在前面是英文（版本号 `V四点一`→`V4.1`）或后面是倍、万、秒这类单位时转。
///
/// 成语和固定说法不转：`十分重要`、`千万别`、`万一`、`三心二意`、`十几个`、`二三十个`。
/// 官方的数字规则（itn_zh_number.fst）会把“一套”“演示一下”也改成“1套”“演示1下”，所以自己写。
List<AsrWord> formatChineseNumbers(List<AsrWord> words) {
  final out = <AsrWord>[];
  var i = 0;
  while (i < words.length) {
    final m = _match(words, i);
    if (m == null) {
      out.add(words[i]);
      i++;
      continue;
    }
    final first = words[i], last = words[m.end - 1];
    out.add(AsrWord(m.text, first.start, last.end, punct: last.punct, breakAfter: last.breakAfter));
    i = m.end;
  }
  return out;
}

const _digits = {'零': 0, '〇': 0, '一': 1, '二': 2, '两': 2, '三': 3, '四': 4, '五': 5, '六': 6, '七': 7, '八': 8, '九': 9};
const _units = {'十': 10, '百': 100, '千': 1000};
const _big = {'万': 10000, '亿': 100000000};

bool _isNumeral(String s) => _digits.containsKey(s) || _units.containsKey(s) || _big.containsKey(s);

/// 量词和单位：单个数字后面跟着这些才转。
const _measures = {
  '个',
  '条',
  '位',
  '款',
  '种',
  '次',
  '遍',
  '张',
  '页',
  '篇',
  '本',
  '部',
  '集',
  '期',
  '段',
  '句',
  '行',
  '字',
  '秒',
  '分',
  '小',
  '天',
  '日',
  '周',
  '月',
  '年',
  '岁',
  '倍',
  '元',
  '块',
  '台',
  '件',
  '套',
  '家',
  '名',
  '号',
  '帧',
  '层',
  '步',
  '章',
  '节',
  '轮',
  '场',
  '首',
  '项',
  '题',
  '颗',
  '份',
  '组',
  '批',
  '届',
  '代',
  '级',
  '度',
  '点',
  '米',
  '斤',
  '克',
  '寸',
  '万',
  '亿',
  '成',
  '折',
  '辆',
  '只',
  '支',
  '把',
  '根',
  '间',
  '座',
  '道',
  '门',
  '关',
  '幅',
};

/// 小数后面跟这些单位时才转（“三点半”这种时间不转）。
const _decimalUnits = {'倍', '万', '亿', '秒', '米', '元', '块', '分', '公', '%'};

({int end, String text})? _match(List<AsrWord> ws, int i) {
  String at(int k) => k >= 0 && k < ws.length ? ws[k].text : '';

  // 百分之 + 数
  if (at(i) == '百' && at(i + 1) == '分' && at(i + 2) == '之') {
    final run = _run(ws, i + 3);
    if (run.isNotEmpty) {
      final v = _parseNumber(run.map((w) => w.text).join());
      if (v != null) return (end: i + 3 + run.length, text: '$v%');
    }
    return null;
  }
  if (!_isNumeral(at(i))) return null;
  // 前面紧挨着的也是数字字（比如“二三十”里的“三”）：整串在更前面已经判断过了。
  if (_isNumeral(at(i - 1))) return null;

  final run = _run(ws, i);
  final s = run.map((w) => w.text).join();
  final end = i + run.length;
  final next = at(end);
  final prev = at(i - 1);

  // 小数：数 + 点 + 数
  if (next == '点' && _isNumeral(at(end + 1))) {
    final frac = _run(ws, end + 1);
    final fracText = frac.map((w) => w.text).join();
    final after = at(end + 1 + frac.length);
    final prevLatin = i > 0 && ws[i - 1].isLatin;
    final intPart = _parseNumber(s);
    if (intPart != null &&
        fracText.split('').every((c) => _digits.containsKey(c) && c != '两') &&
        (prevLatin || _decimalUnits.contains(after))) {
      final f = fracText.split('').map((c) => _digits[c]).join();
      return (end: end + 1 + frac.length, text: '$intPart.$f');
    }
    return null;
  }

  // 成语、固定说法、约数
  if (s == '十' && next == '分' && at(end + 1) != '钟') return null; // 十分重要
  if (s.startsWith('千万') || s.startsWith('万') || s == '亿') return null; // 千万别、万一
  // 十几个、三十来岁、二十多个、一百余人 —— 约数保留汉字。
  if (next == '几' || next == '来' || next == '余' || next == '多') return null;
  final allDigits = s.split('').every(_digits.containsKey);
  // 年份、长数字串
  if (allDigits && s.length >= 4 && !s.contains('两')) {
    return (end: end, text: s.split('').map((c) => _digits[c]).join());
  }
  if (_isApprox(s)) return null; // 二三十、三五个
  if (allDigits) {
    if (s.length > 1) return null; // 二三、五六这类两三位的数字串多半是约数或成语
    if (s == '一' || s == '两' || s == '零' || s == '〇') return null;
    // “第二”“第三”保持汉字，和“第一”一致
    if (prev == '第' || !_measures.contains(next)) return null;
    return (end: end, text: '${_digits[s]}');
  }

  // 带十百千万亿的数
  final v = _parseNumber(s);
  if (v == null) return null;
  if (s == '十' && !_measures.contains(next)) return null; // 单独一个“十”只有带量词才转
  // 以万、亿结尾的大数写成“30万”“2亿”
  for (final big in _big.entries) {
    if (s.endsWith(big.key) && s.length > 1) {
      final head = _parseNumber(s.substring(0, s.length - 1));
      if (head != null && v == head * big.value) return (end: end, text: '$head${big.key}');
    }
  }
  if (prev == '第' || _measures.contains(next) || v >= 10) return (end: end, text: '$v');
  return null;
}

/// 从 [i] 开始连续的数字字（零到九、十百千万亿）。
List<AsrWord> _run(List<AsrWord> ws, int i) {
  final out = <AsrWord>[];
  for (var k = i; k < ws.length && _isNumeral(ws[k].text); k++) {
    out.add(ws[k]);
  }
  return out;
}

/// 两个相邻的个位数（不隔单位）表示约数：二三十、三五个、七八百。“零”除外（一千零五）。
bool _isApprox(String s) {
  for (var k = 0; k + 1 < s.length; k++) {
    final a = s[k], b = s[k + 1];
    if (_digits.containsKey(a) && _digits.containsKey(b) && a != '零' && b != '零' && a != '〇' && b != '〇') {
      return true;
    }
  }
  return false;
}

/// 规范的中文整数 → 数值；写法不规范（如“十十”“百”开头）返回 null。
int? _parseNumber(String s) {
  if (s.isEmpty) return null;
  var total = 0;
  var section = 0;
  int? digit;
  var lastUnit = 100000;
  var lastBig = 1000000000;
  for (var k = 0; k < s.length; k++) {
    final c = s[k];
    if (_digits.containsKey(c)) {
      if (digit != null && _digits[c] != 0 && digit != 0) return null; // 两个数字挨着
      digit = _digits[c];
    } else if (_units.containsKey(c)) {
      final u = _units[c]!;
      if (u >= lastUnit) return null;
      if (digit == null) {
        // 只有开头或万、亿后面的“十”可以省掉“一”：十五、三万十二
        if (c != '十' || !(k == 0 || _big.containsKey(s[k - 1]))) return null;
        digit = 1;
      }
      section += digit * u;
      digit = null;
      lastUnit = u;
    } else if (_big.containsKey(c)) {
      final b = _big[c]!;
      if (b >= lastBig) return null;
      section += digit ?? 0;
      if (section == 0) return null;
      total += section * b;
      section = 0;
      digit = null;
      lastUnit = 100000;
      lastBig = b;
    } else {
      return null;
    }
  }
  section += digit ?? 0;
  return total + section;
}
