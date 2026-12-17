import 'dart:io';

import 'package:path/path.dart' as p;

import 'agent_job.dart';

/// 一个参数的说明，既写进给 AI 看的参数表，也用来检查它给的值。
class AgentParam {
  const AgentParam._(this.schema, {this.required = false});

  /// 文件或文件夹的完整路径，可以给几个。
  factory AgentParam.paths(String about, {bool required = true}) => AgentParam._({
    'type': 'array',
    'items': {'type': 'string'},
    'description': about,
  }, required: required);

  factory AgentParam.text(String about, {bool required = false}) =>
      AgentParam._({'type': 'string', 'description': about}, required: required);

  factory AgentParam.pick(List<String> choices, String about, {bool required = false}) =>
      AgentParam._({'type': 'string', 'enum': choices, 'description': about}, required: required);

  factory AgentParam.number(String about, {num? min, num? max, bool required = false}) =>
      AgentParam._({'type': 'number', 'minimum': ?min, 'maximum': ?max, 'description': about}, required: required);

  factory AgentParam.flag(String about) => AgentParam._({'type': 'boolean', 'description': about});

  /// 画面里的几块：每块是 `[左, 上, 宽, 高]`，0～1。
  factory AgentParam.boxes(String about) => AgentParam._({
    'type': 'array',
    'items': {
      'type': 'array',
      'items': {'type': 'number'},
    },
    'description': about,
  });

  /// 一组“键 → 文字”，例如原文件路径 → 新标题。
  factory AgentParam.texts(String about) => AgentParam._({
    'type': 'object',
    'additionalProperties': {'type': 'string'},
    'description': about,
  });

  final Map<String, Object?> schema;
  final bool required;
}

/// AI 给的参数。写错了的在这里就说清楚错在哪、能填什么。
class AgentArgs {
  AgentArgs(this._params, Object? raw) : _values = raw is Map ? raw.cast<String, Object?>() : const {} {
    if (raw != null && raw is! Map) throw const AgentProblem('参数要是一个对象');
    for (final k in _values.keys) {
      if (!_params.containsKey(k)) throw AgentProblem('没有“$k”这个参数，能用的有：${_params.keys.join('、')}');
    }
    for (final MapEntry(key: k, value: v) in _params.entries) {
      if (v.required && !has(k)) throw AgentProblem('缺参数“$k”：${v.schema['description']}');
    }
  }

  final Map<String, AgentParam> _params;
  final Map<String, Object?> _values;

  bool has(String key) {
    final v = _values[key];
    return v != null && !(v is String && v.trim().isEmpty) && !(v is List && v.isEmpty);
  }

  String? text(String key) {
    if (!has(key)) return null;
    final v = _values[key];
    if (v is! String && v is! num) throw AgentProblem('“$key”要是文字');
    return '$v'.trim();
  }

  bool flag(String key, {bool or = false}) {
    if (!has(key)) return or;
    return switch (_values[key]) {
      final bool b => b,
      'true' => true,
      'false' => false,
      _ => throw AgentProblem('“$key”要是 true 或 false'),
    };
  }

  double? number(String key) {
    if (!has(key)) return null;
    final raw = _values[key], schema = _params[key]!.schema;
    final v = raw is num ? raw.toDouble() : double.tryParse('$raw');
    if (v == null || !v.isFinite) throw AgentProblem('“$key”要是数字');
    final min = schema['minimum'] as num?, max = schema['maximum'] as num?;
    if ((min != null && v < min) || (max != null && v > max)) {
      throw AgentProblem(
        '“$key”${min != null ? '最小 $min' : ''}${min != null && max != null ? '，' : ''}${max != null ? '最大 $max' : ''}，给的是 $v',
      );
    }
    return v;
  }

  /// 从固定的几样里选；不给时是 null。
  String? pick(String key) {
    final v = text(key);
    if (v == null) return null;
    final choices = (_params[key]!.schema['enum'] as List).cast<String>();
    final hit = choices.where((c) => c.toLowerCase() == v.toLowerCase()).firstOrNull;
    if (hit == null) throw AgentProblem('“$key”没有“$v”，能选的有：${choices.join('、')}');
    return hit;
  }

  /// [pick] 到的名字换成对应的那一项。
  T choose<T extends Object>(String key, List<T> from, String Function(T) name, T or) {
    final v = pick(key);
    return v == null ? or : from.firstWhere((e) => name(e) == v);
  }

  List<String> paths([String key = 'paths']) {
    final raw = _values[key];
    final list = raw is List ? raw : [?raw];
    return [for (final v in list) _path('$v')];
  }

  String? path(String key) => has(key) ? _path('${_values[key]}') : null;

  /// 一组“键 → 文字”。
  Map<String, String> texts(String key) {
    if (!has(key)) return const {};
    final raw = _values[key];
    if (raw is! Map) throw AgentProblem('“$key”要写成 {"键": "文字", …}');
    return {
      for (final MapEntry(:key, :value) in raw.entries)
        if (value is String && value.trim().isNotEmpty) '$key': value.trim(),
    };
  }

  /// 画面里的几块。
  List<List<double>> boxes(String key) {
    if (!has(key)) return const [];
    final raw = _values[key];
    Never bad() => throw AgentProblem('“$key”要写成 [[左, 上, 宽, 高], …]，四个数都在 0～1 之间，不超出画面');
    if (raw is! List) bad();
    return [
      for (final b in raw)
        if (b case [final num x, final num y, final num w, final num h]
            when x >= 0 && y >= 0 && w > 0 && h > 0 && x + w <= 1.001 && y + h <= 1.001)
          [x.toDouble(), y.toDouble(), w.toDouble(), h.toDouble()]
        else
          bad(),
    ];
  }

  /// 成品放哪：AI 指定的（没有就新建），不给时是软件里设的存放位置。
  String outputDir(String Function() base) {
    final v = text('output_dir');
    if (v == null) return base();
    final dir = expandPath(v);
    if (!p.isAbsolute(dir)) throw AgentProblem('“output_dir”要写完整路径，给的是 $v');
    try {
      if (FileSystemEntity.isFileSync(dir)) throw AgentProblem('“output_dir”是一个文件，不是文件夹：$dir');
      Directory(dir).createSync(recursive: true);
    } on FileSystemException catch (e) {
      throw AgentProblem('输出文件夹用不了：$dir（${e.osError?.message ?? e.message}）');
    }
    return p.normalize(dir);
  }

  static String _path(String raw) {
    final v = expandPath(raw.trim());
    if (!p.isAbsolute(v)) throw AgentProblem('要写完整路径，给的是 $raw');
    if (FileSystemEntity.typeSync(v) == FileSystemEntityType.notFound) throw AgentProblem('找不到：$v');
    return p.normalize(v);
  }

  /// `~/桌面` 换成真正的路径。
  static String expandPath(String v) {
    if (v != '~' && !v.startsWith('~/')) return v;
    final home = Platform.environment[Platform.isWindows ? 'USERPROFILE' : 'HOME'];
    return home == null ? v : p.join(home, v.length > 2 ? v.substring(2) : '');
  }
}

/// 一个工具：名字、给 AI 看的说明、参数、怎么做。
class AgentTool {
  const AgentTool({
    required this.name,
    required this.title,
    required this.about,
    required this.params,
    required this.run,
    this.readOnly = false,
    this.online = false,
  });

  /// 英文名，只有字母和下划线（各家 AI 都认）。
  final String name;

  /// 中文名，和软件里的页名一样。
  final String title;
  final String about;
  final Map<String, AgentParam> params;
  final Future<AgentResult> Function(AgentArgs args, AgentJob job) run;

  /// 只看不动文件。
  final bool readOnly;

  /// 会联网（下载链接里的视频）。
  final bool online;

  Map<String, Object?> toJson() => {
    'name': name,
    'title': title,
    'description': about,
    'inputSchema': {
      'type': 'object',
      'properties': {for (final e in params.entries) e.key: e.value.schema},
      'required': [
        for (final e in params.entries)
          if (e.value.required) e.key,
      ],
      'additionalProperties': false,
    },
    'annotations': {'title': title, 'readOnlyHint': readOnly, 'destructiveHint': false, 'openWorldHint': online},
  };
}
