import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:feijian_online/feijian_online.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../services/model_settings.dart';
import 'tidy_scanner.dart';

/// 要挪的一个文件。[name] 是想叫的名字（重名时才加“ 2”）。
/// 进待删的：[keep] 是留着的那份；[exact] 为 true 时是因为和它一模一样才自动进待删的，为 false 时是你挑的。
typedef TidyTask = ({String from, String to, String name, bool trash, String? keep, bool exact});

/// 没挪成的一个和原因。
typedef TidyFailure = ({TidyTask task, String reason});

/// 理完一批的结果：用来撤销、显示放到哪了。
class TidyResult {
  TidyResult({
    required this.root,
    required this.folder,
    required this.moves,
    this.trash = const {},
    this.trashBytes = 0,
    this.created = const [],
    this.failed = const [],
    this.restored = 0,
    Set<String>? cleared,
  }) : cleared = cleared ?? {};

  /// 那个“整理”文件夹（待删在它下面）。
  final String root;

  /// 理进的文件夹（全部整理时就是 [root]）。
  final String folder;

  /// 实际挪了的（撤销时倒着挪回去）。
  final List<TidyMove> moves;

  /// [moves] 里进了待删的（挪到的位置）。
  final Set<String> trash;
  final int trashBytes;

  /// 这次理的时候新建的文件夹（撤销时只删这些，而且只在真的空了时删）。
  final List<String> created;

  /// 没挪成的：都还在原处，可以再试（复审 B09）。
  final List<TidyFailure> failed;

  /// 前几次撤销已经回到原处的有几个（撤了一半又撤一次时累计，复审 B10）。
  final int restored;

  /// “清空待删”时进了废纸篓的（挪到的位置）：撤销时说清楚是清空的，不是丢了。
  final Set<String> cleared;

  int get trashCount => moves.where((m) => trash.contains(m.to)).length;

  int get keptCount => moves.length - trashCount;

  /// 理好的第一个文件（完成面板里给你看一眼）。
  TidyMove? get firstKept => moves.where((m) => !trash.contains(m.to)).firstOrNull;
}

/// 撤销的结果：一共回到原处几个（含前几次撤的）；哪些原位置已经有了同名文件、哪些清空进了废纸篓、
/// 哪些在整理文件夹里找不到了、哪些挪不回去。
/// 能再撤的还记在 [TidyController.last] 里，腾出位置后可以再撤一次。
class TidyUndoResult {
  const TidyUndoResult({
    this.restored = 0,
    this.occupied = const [],
    this.cleared = const [],
    this.missing = const [],
    this.failed = const [],
  });

  final int restored;
  final List<TidyMove> occupied, cleared, missing, failed;

  bool get complete => occupied.isEmpty && cleared.isEmpty && missing.isEmpty && failed.isEmpty;
}

/// 整理：打开页面就看下载、桌面里新到的；点开一批先给方案（AI 在这时复核），确认了才挪文件。
class TidyController extends ChangeNotifier {
  TidyController(
    this.scanner, {
    ModelSettings? models,
    Future<LlmClient?> Function()? client,
    Future<void> Function(List<String> paths)? toTrash,
  }) : models = models ?? ModelSettings(),
       _clientOverride = client,
       _toTrash = toTrash ?? moveToTrash;

  final TidyScanner scanner;

  /// 用哪个 AI（和字幕校对共用的“AI 模型”设置；整理面板上的入口打开的就是它）。
  final ModelSettings models;
  final Future<LlmClient?> Function()? _clientOverride;

  /// 设了 AI 却连不上（缺 key、本机找不到命令）时的原因，面板上的入口照实写；连上了或没设是 null。
  String? aiProblem;

  /// 放进废纸篓（测试里换成假的，不动系统的废纸篓）。
  final Future<void> Function(List<String> paths) _toTrash;

  /// 扫到的所有文件（散放的 + 子文件夹里的）。
  List<TidyFile> files = const [];

  /// 散放的，分好批，最近的在前。
  List<TidyBatch> batches = const [];

  bool scanning = false;
  bool scannedOnce = false;
  int scanDone = 0, scanTotal = 0;

  /// 正在挪文件。
  bool moving = false;

  /// 上一次理的结果（撤销用）。
  TidyResult? last;

  bool _disposed = false;
  bool _again = false;

  Future<LlmClient?> _defaultClient() async {
    aiProblem = null;
    if (models.load() == null) return null;
    try {
      return await models.createClient();
    } on LlmException catch (e) {
      aiProblem = e.message;
      return null;
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// 整理放到哪：下载（或第一个看的文件夹）里的“整理”。
  String get dest => p.join(scanner.roots.first, TidyScanner.destName);

  /// 下载、桌面上的都理进“下载/整理”；拖进来的文件夹理进它自己里面的“整理”（不跨盘搬）。
  String _rootFor(TidyPlan plan) => scanner.roots.any((r) => pathKey(r) == pathKey(plan.batch.root))
      ? dest
      : p.join(plan.batch.root, TidyScanner.destName);

  /// 这一批会理进的文件夹。
  String destFor(TidyPlan plan) {
    final root = _rootFor(plan), clean = tidyCleanFolder(plan.folder);
    final name = clean.isEmpty ? tidyDefaultFolder(plan.batch) : clean;
    // 名字不同但其实就是待删那个文件夹（指过去的链接之类）：换个名字，理好的不和待删的混在一起。
    final folder = p.join(root, name);
    return isSameFile(folder, p.join(root, tidyTrashFolder)) ? '$folder 2' : folder;
  }

  /// 你建好的子文件夹有几个（扫到的文件所在的、下载和桌面下第一层的文件夹，不算“整理”）。
  int get keptFolders => {
    for (final f in files)
      if (!f.loose)
        if (p.split(p.relative(f.path, from: f.root)).first case final top when top != TidyScanner.destName)
          '${f.root}/$top',
  }.length;

  /// 全部整理：点开看过的批照你看到的方案理（起的名、挑的留哪个都算），没点开的照默认方案理（不等 AI）。
  /// 合成一个结果，撤销时一起撤。没挪成的也合在一起。
  Future<TidyResult> runAll() async {
    await _stopReview();
    final all = TidyResult(root: dest, folder: dest, moves: const []);
    var sum = all;
    for (final b in [...batches]) {
      final seen = _opened[_batchKey(b)];
      sum = _merge(sum, await run(seen ?? tidyPlan(b, files), refreshAfter: false));
      last = sum;
    }
    last = sum;
    _notify();
    unawaited(refresh());
    return sum;
  }

  /// [b] 接在 [a] 后面，合成一个记录；位置照 [a] 的说。
  static TidyResult _merge(TidyResult a, TidyResult b) => TidyResult(
    root: a.root,
    folder: a.folder,
    moves: [...a.moves, ...b.moves],
    trash: {...a.trash, ...b.trash},
    trashBytes: a.trashBytes + b.trashBytes,
    created: [...a.created, ...b.created],
    failed: [...a.failed, ...b.failed],
    restored: a.restored,
    cleared: {...a.cleared, ...b.cleared},
  );

  /// 重新看一遍下载、桌面（读过的有缓存，很快）。正在看时再叫一次，看完会再看一遍。
  Future<void> refresh() async {
    if (scanning) {
      _again = true;
      return;
    }
    scanning = true;
    _notify();
    try {
      do {
        _again = false;
        final found = await scanner.scan(
          onProgress: (d, t) {
            scanDone = d;
            scanTotal = t;
            _notify();
          },
          cancelled: () => _disposed,
        );
        if (_disposed) return;
        await scanner.confirmSame(found);
        if (_disposed) return;
        files = found;
        batches = tidyBatches(found);
      } while (_again && !_disposed);
    } finally {
      scanning = false;
      scannedOnce = true;
      scanDone = scanTotal = 0;
      _notify();
    }
  }

  /// 拖进来的文件、文件夹：当成一批。没有视频、照片、录音时返回 null。
  Future<TidyPlan?> planDropped(List<String> paths) async {
    final got = await scanner.scanDropped(paths);
    if (got.isEmpty) return null;
    got.sort((a, b) => a.added.compareTo(b.added));
    // 扫到过的同一个文件（路径写法可能不一样，比如只差大小写）不算“别处的另一份”，不然唯一的原件会被当成重复（复审 W05）。
    final others = [
      for (final f in files)
        if (!got.any((g) => f.size == g.size && f.quick == g.quick && isSameFile(f.path, g.path))) f,
    ];
    await scanner.confirmSame([...others, ...got]);
    final batch = TidyBatch(got);
    return tidyPlan(batch, [...others, ...got]);
  }

  /// 点开看过的批的方案（按这批有哪些文件记）：全部整理时照你看到的理。
  final _opened = <String, TidyPlan>{};
  static String _batchKey(TidyBatch b) => ([for (final f in b.files) f.path]..sort()).join('\n');

  /// 正在看的那批：只有它在读内容、问 AI。点开别的、返回列表、关掉、开始挪时换掉，原来的那次停下。
  TidyPlan? _active;

  /// 正在读内容、问 AI 的方案，和这次的结束（挪文件前等它停下，免得 Windows 上文件还被占着）。
  final _reviewing = <TidyPlan, Future<void>>{};

  /// 复核时又要求重来的（读内容时接上了 AI）：这次完了再来一遍。
  final _reviewAgain = <TidyPlan>{};
  LlmCancelToken? _aiCancel;

  /// 点开一批：定出方案，然后在本机读内容、让 AI 复核（没设置 AI 就只读内容）。
  TidyPlan open(TidyBatch batch) {
    final plan = tidyPlan(batch, files);
    _opened[_batchKey(batch)] = plan;
    _active = plan;
    unawaited(review(plan));
    return plan;
  }

  /// 不看这批了（返回列表、关掉面板）：它的读内容、问 AI 停下。
  void close() {
    _active = null;
    _aiCancel?.cancel();
  }

  /// 停下正在做的复核，等它真停了（正在读的那个文件读完）。
  Future<void> _stopReview() async {
    close();
    await Future.wait([..._reviewing.values]);
  }

  /// 有没有接 AI（整理面板上的入口写“接上 AI”还是用的哪家）。
  Future<LlmClient?> client() async {
    try {
      return await (_clientOverride ?? _defaultClient)();
    } catch (_) {
      return null;
    }
  }

  /// 读内容读到第几个、一共几个（面板上写“在看内容 3/8”）。只算正在看的那批。
  int readDone = 0, readTotal = 0;

  /// 先在本机读内容（有人说话的听开头，接了 AI 时再读截图、录屏上的字），再让 AI 复核：
  /// 按内容给每个文件起短标题、起文件夹名、挑出规则漏掉的。没接 AI 时按听到的第一句起名。出错不影响整理。
  /// 正在复核的这批时再叫（读内容时接上了 AI），等这次完了再来一遍。
  Future<void> review(TidyPlan plan) {
    if (_reviewing[plan] case final running?) {
      _reviewAgain.add(plan);
      return running;
    }
    _active ??= plan;
    return _reviewing[plan] = _reviewLoop(plan);
  }

  Future<void> _reviewLoop(TidyPlan plan) async {
    try {
      do {
        _reviewAgain.remove(plan);
        await _review(plan);
      } while (_reviewAgain.contains(plan) && _live(plan));
    } finally {
      _reviewAgain.remove(plan);
      _reviewing.remove(plan);
    }
  }

  bool _live(TidyPlan plan) => !_disposed && _active == plan;

  Future<void> _review(TidyPlan plan) async {
    final ai = await client();
    if (!_live(plan)) return;
    plan.review = TidyReviewState.reading;
    readDone = readTotal = 0;
    _notify();
    try {
      await scanner.readContent(
        plan.batch.files,
        see: ai != null,
        cancelled: () => !_live(plan),
        onProgress: (d, t) {
          if (!_live(plan)) return;
          readDone = d;
          readTotal = t;
          _notify();
        },
      );
    } catch (_) {
      // 读不了内容就照原来的名字理。
    }
    if (!_live(plan) || ai == null) {
      // 没接 AI 或者不看这批了：名字按听到的起，标签收掉。
      if (plan.review == TidyReviewState.reading) plan.review = TidyReviewState.none;
      _notify();
      return;
    }
    plan.review = TidyReviewState.running;
    _notify();
    final cancel = _aiCancel = LlmCancelToken();
    try {
      final (system, user) = tidyReviewPrompt(plan);
      final text = await ai.chat(
        [LlmMessage('system', system), LlmMessage('user', user)],
        jsonOutput: true,
        cancel: cancel,
      );
      if (cancel.isCancelled || !_live(plan)) throw const LlmCancelled();
      final advice = parseTidyAdvice(text);
      if (advice == null) throw const FormatException();
      // 复核时你已经改了文件夹名的，不盖掉（AI 上一次起的名字不算你改的）。
      final typed = plan.folder;
      final userEdited = !plan.folderFromAi && typed != tidyDefaultFolder(plan.batch);
      tidyApplyAdvice(plan, advice);
      if (userEdited) {
        plan
          ..folder = typed
          ..folderFromAi = false;
      }
      plan.review = TidyReviewState.done;
    } on LlmCancelled {
      // 不看这批了、开始挪了：照现在的名字。
      plan.review = plan.folderFromAi ? TidyReviewState.done : TidyReviewState.none;
    } catch (_) {
      plan.review = TidyReviewState.failed;
    } finally {
      if (identical(_aiCancel, cancel)) _aiCancel = null;
    }
    _notify();
  }

  /// 照方案挪文件：理好的进 `整理/<文件夹>/`，待删的进 `整理/待删/`。原地改名（同一个盘），不复制。
  /// 有挪不成的不停下：别的照样挪，没挪成的留在原处，连原因一起记在结果里（复审 B09）。
  Future<TidyResult> run(TidyPlan plan, {bool refreshAfter = true}) async {
    // 先停下读内容、问 AI，等正在读的那个读完（Windows 上读着的文件挪不动），照这一刻的名字挪。
    if (_reviewing.isNotEmpty) {
      moving = true;
      _notify();
      await _stopReview();
    }
    final root = _rootFor(plan), folder = destFor(plan);
    final trash = {for (final f in plan.trashed) f.path};
    final exact = {for (final d in plan.dups) d.file.path: d.same.path};
    final picked = {
      for (final pr in plan.pairs)
        if (pr.drop case final d?) d.path: pr.keep!.path,
    };
    final names = {for (final f in plan.trashed) f.path: f.name, ...plan.names};
    final tasks = <TidyTask>[
      for (final m in tidyMoves(plan, root, exists: _exists, folder: folder))
        (
          from: m.from,
          to: m.to,
          name: names[m.from]!,
          trash: trash.contains(m.from),
          keep: exact[m.from] ?? picked[m.from],
          exact: exact.containsKey(m.from),
        ),
    ];
    final r = last = await _perform(tasks, root);
    _notify();
    if (refreshAfter) unawaited(refresh());
    return r;
  }

  /// 没挪成的再挪一次，结果接在上次后面（撤销时一起撤）。
  Future<TidyResult?> retryFailed() async {
    final r = last;
    if (r == null || r.failed.isEmpty || moving) return r;
    final again = await _perform([for (final f in r.failed) f.task], r.root);
    final done = TidyResult(
      root: r.root,
      // 上次一个都没挪成时，位置以这次的为准。
      folder: r.moves.isEmpty ? again.folder : r.folder,
      moves: r.moves,
      trash: r.trash,
      trashBytes: r.trashBytes,
      created: r.created,
      restored: r.restored,
      cleared: r.cleared,
    );
    last = _merge(done, again);
    _notify();
    unawaited(refresh());
    return last;
  }

  static bool _exists(String path) =>
      FileSystemEntity.typeSync(path, followLinks: false) != FileSystemEntityType.notFound;

  Future<TidyResult> _perform(List<TidyTask> tasks, String root) async {
    moving = true;
    _notify();
    final done = <TidyMove>[];
    final trash = <String>{};
    final created = <String>[];
    final failed = <TidyFailure>[];
    final now = <String, String>{}; // 已经挪走的：原来在哪 → 现在在哪
    var trashBytes = 0;
    try {
      for (final t in tasks) {
        try {
          // 进待删的，临挪之前再核一次：留着的那份还在、不是它自己；自动进待删的还要内容一样（复审 B02、W05）。
          if (t.keep case final k?) {
            final kept = now[k] ?? k;
            if (!_exists(t.from)) throw PathNotFoundException(t.from, const OSError());
            final ok = t.exact
                ? await scanner.sameContent(t.from, kept)
                : File(kept).existsSync() && !isSameFile(t.from, kept);
            if (!ok) {
              failed.add((task: t, reason: '要留的那份不见了或改过了，这份没动'));
              continue;
            }
          }
          final to = await _place(t, created);
          done.add((from: t.from, to: to));
          now[t.from] = to;
          scanner.moved(t.from, to);
          if (t.trash) {
            trash.add(to);
            trashBytes += File(to).lengthSync();
          }
        } on FileSystemException catch (e) {
          failed.add((task: t, reason: fileProblem(e)));
        }
      }
      if (done.isEmpty) {
        _removeCreated(created);
        created.clear();
      }
    } finally {
      files = files.where((f) => !now.containsKey(f.path)).toList();
      batches = tidyBatches(files);
      moving = false;
      _notify();
    }
    final first = done.where((m) => !trash.contains(m.to)).firstOrNull ?? done.firstOrNull;
    return TidyResult(
      root: root,
      folder: first == null ? root : p.dirname(first.to),
      moves: done,
      trash: trash,
      trashBytes: trashBytes,
      created: created,
      failed: failed,
    );
  }

  /// 挪过去，返回真正放到的位置。定好的位置后来被别的文件占了就换个序号，绝不覆盖（复审 B04）。
  Future<String> _place(TidyTask t, List<String> created) async {
    final dir = p.dirname(t.to);
    // 记下这次新建了哪几层文件夹（撤销时只删这些）。
    for (var d = dir; !Directory(d).existsSync(); d = p.dirname(d)) {
      created.add(d);
      if (p.equals(d, p.dirname(d))) break;
    }
    await Directory(dir).create(recursive: true);
    var to = t.to;
    while (true) {
      try {
        await moveFile(t.from, to);
        return to;
      } on PathExistsException {
        to = tidyFreePath(dir, t.name, _exists);
      }
    }
  }

  /// 撤销上一次：倒着挪回原处、名字改回来。原位置已经有同名文件的不动（不覆盖），如实报告，记录留着可以再撤。
  /// 再撤一次时，上次就找不到的仍然算没回来（复审 B10）。
  /// 只删这次理的时候新建、而且真的空了的文件夹（隐藏文件也算内容，只有 Finder 自动生成的 .DS_Store 不算），不递归删。
  Future<TidyUndoResult> undo() async {
    final r = last;
    if (r == null) return const TidyUndoResult();
    moving = true;
    _notify();
    var restored = r.restored;
    final occupied = <TidyMove>[], cleared = <TidyMove>[], missing = <TidyMove>[], failed = <TidyMove>[];
    try {
      for (final m in r.moves.reversed) {
        if (!_exists(m.to)) {
          (r.cleared.contains(m.to) ? cleared : missing).add(m);
          continue;
        }
        try {
          await Directory(p.dirname(m.from)).create(recursive: true);
          await moveFile(m.to, m.from);
          restored++;
        } on PathExistsException {
          occupied.add(m);
        } on FileSystemException {
          failed.add(m);
        }
      }
      _removeCreated(r.created);
      final left = {...occupied, ...cleared, ...missing, ...failed};
      last = occupied.isEmpty && failed.isEmpty
          ? null
          : TidyResult(
              root: r.root,
              folder: r.folder,
              moves: [
                for (final m in r.moves)
                  if (left.contains(m)) m,
              ],
              trash: r.trash,
              created: r.created,
              restored: restored,
              cleared: r.cleared,
            );
    } finally {
      moving = false;
      _notify();
    }
    await refresh();
    return TidyUndoResult(restored: restored, occupied: occupied, cleared: cleared, missing: missing, failed: failed);
  }

  /// 删掉这次新建、现在空着的文件夹（深的先删；还有东西的，包括隐藏文件，都留着）。
  static void _removeCreated(Iterable<String> created) {
    final dirs = {...created}.toList()..sort((x, y) => y.length.compareTo(x.length));
    for (final d in dirs) {
      _removeIfEmpty(Directory(d));
    }
  }

  /// 文件夹里什么都没有（只剩 Finder 的 .DS_Store 也算空）才删，不递归。
  static void _removeIfEmpty(Directory d) {
    try {
      if (!d.existsSync()) return;
      final items = d.listSync(followLinks: false);
      if (items.any((e) => p.basename(e.path) != '.DS_Store' || e is! File)) return;
      for (final e in items) {
        e.deleteSync();
      }
      d.deleteSync();
    } on FileSystemException {
      // 删不掉就留着。
    }
  }

  /// 待删文件夹（上一次理到的那个“整理”下面）。
  String get trashDir => p.join(last?.root ?? dest, tidyTrashFolder);

  /// 待删里能清的：普通文件（不含隐藏文件、子文件夹和快捷方式），数个数和清空用同一份。
  /// Windows 上的“隐藏”“系统”文件也不算（复审 W07）；刚理好要留的更不会算进去。
  List<File> _trashFiles() {
    final d = Directory(trashDir);
    if (!d.existsSync()) return const [];
    final keep = {
      for (final m in last?.moves ?? const <TidyMove>[])
        if (!last!.trash.contains(m.to)) pathKey(m.to),
    };
    return [
      for (final e in d.listSync(followLinks: false))
        if (e is File &&
            p.extension(e.path).toLowerCase() != '.lnk' &&
            !isHiddenPath(e.path) &&
            !keep.contains(pathKey(e.path)))
          e,
    ];
  }

  /// 待删里有几个、多大。
  (int, int) trashInfo() {
    final items = _trashFiles();
    return (items.length, items.fold(0, (s, f) => s + f.lengthSync()));
  }

  /// 清空待删：上面数到的那些文件进废纸篓（回收站），还能捡回来。别的东西（文件夹、隐藏文件）不动。返回挪了几个。
  Future<int> clearTrash() async {
    final items = [for (final f in _trashFiles()) f.path];
    if (items.isEmpty) return 0;
    await _toTrash(items);
    _removeIfEmpty(Directory(trashDir));
    // 撤销时这些已经不在了：只撤销理好的那部分，并说清楚这几个是清空的。
    if (last case final r?) {
      final gone = {for (final f in items) pathKey(f)};
      r.cleared.addAll(r.moves.map((m) => m.to).where((to) => gone.contains(pathKey(to))));
    }
    _notify();
    return items.length;
  }

  /// 挪进系统的废纸篓 / 回收站。
  static Future<void> moveToTrash(List<String> paths) async {
    if (Platform.isMacOS) {
      if (File('/usr/bin/trash').existsSync()) {
        final r = await Process.run('/usr/bin/trash', paths);
        if (r.exitCode == 0) return;
      }
      final list = paths.map((x) => 'POSIX file "${x.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}"').join(', ');
      final r = await Process.run('/usr/bin/osascript', ['-e', 'tell application "Finder" to delete {$list}']);
      if (r.exitCode != 0) throw FileSystemException('没能放进废纸篓', paths.first);
      return;
    }
    if (Platform.isWindows) {
      // 路径从标准输入传进去（一行一个），不拼进命令：文件名里有引号也不怕，几百个也只开一次 PowerShell。
      final process = await Process.start('powershell', [
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        r"$ErrorActionPreference='Stop'; [Console]::InputEncoding=[Text.Encoding]::UTF8; "
            r"Add-Type -AssemblyName Microsoft.VisualBasic; $list=[Console]::In.ReadToEnd() -split '\n' | Where-Object { $_ }; "
            // U 盘、网络盘没有回收站，系统会直接永久删除：一个都不动，报没放进去。
            r"foreach ($f in $list) { if (([IO.DriveInfo]$f.Substring(0,2)).DriveType -ne 'Fixed') { exit 3 } }; "
            r"foreach ($f in $list) { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($f,'OnlyErrorDialogs','SendToRecycleBin') }",
      ]);
      process.stdin.add(utf8.encode(paths.join('\n')));
      await process.stdin.close();
      await Future.wait([process.stdout.drain<void>(), process.stderr.drain<void>()]);
      if (await process.exitCode != 0) {
        throw FileSystemException('没能放进回收站', paths.firstWhere((x) => File(x).existsSync(), orElse: () => paths.first));
      }
      return;
    }
    throw const FileSystemException('这个系统上还不能放进废纸篓');
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
