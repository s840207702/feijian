import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart' show extractFileToDisk;
import 'package:feijian_core/feijian_core.dart' show compareVersions;
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../agent/agent_presence.dart';
import 'app_update.dart';
import 'model_fetch.dart';
import 'update_patch.dart';

/// 一键更新走到哪一步。
enum UpdatePhase { idle, downloading, ready, failed }

/// 新版换到哪：[path] 是正在用的这份软件（Windows 是整个文件夹，macOS 是 .app）。
class InstallTarget {
  const InstallTarget(this.path, {this.moved = false, String? running}) : running = running ?? path;

  final String path;

  /// 正在跑的这份在哪；[moved] 时和 [path] 不一样。用小包更新时，没改动的文件从这里拷。
  final String running;

  /// 正在用的这份换不了（还在“下载”里没挪出来、所在的地方写不进去），新版改放进“应用程序”文件夹。
  final bool moved;

  /// 找出该换哪里；换不了返回 null（只能去网页下载）。
  static InstallTarget? find({String? executable, List<String>? applications}) {
    final exe = executable ?? Platform.resolvedExecutable;
    if (Platform.isWindows) {
      final dir = p.dirname(exe);
      // 认准是非剪自己的文件夹才动。
      if (!File(p.join(dir, 'data', 'app.so')).existsSync() || !_writable(dir)) return null;
      return InstallTarget(dir);
    }
    if (!Platform.isMacOS) return null;
    final app = p.dirname(p.dirname(p.dirname(exe)));
    if (p.extension(app) != '.app') return null;
    // 从网上下载、没挪过地方就直接打开的软件，系统会放在一个只读的临时位置里跑。
    if (!app.contains('/AppTranslocation/') && _writable(p.dirname(app))) return InstallTarget(app);
    for (final dir in applications ?? ['/Applications', p.join(Platform.environment['HOME'] ?? '', 'Applications')]) {
      final to = p.join(dir, p.basename(app));
      // 那里已经有个同名的别的软件：不碰它。
      final free = !Directory(to).existsSync() || File(p.join(to, 'Contents', 'MacOS', 'feijian')).existsSync();
      if (free && _writable(dir)) return InstallTarget(to, moved: true, running: app);
    }
    return null;
  }

  static bool _writable(String dir) {
    final probe = File(p.join(dir, '.feijian-write-test-$pid'));
    try {
      probe
        ..writeAsStringSync('')
        ..deleteSync();
      return true;
    } on FileSystemException {
      return false;
    }
  }
}

/// 一键更新：下载新版 → 核对 → 解开放好 → 退出软件时换上（或者马上重新打开）。
///
/// - 先下小包（只有改动过的文件，Windows 约 5 MB），没改动的从正在用的这份拷，拼成完整的新版；
///   拼不出来（文件被改过、小包没了）或者放小包的地方连不上，就自动改下 GitHub 上的整个安装包。整包走付费加速每千次要几十块，小包一两块。
/// - 下载、解开都在旁边的文件夹里做，正在用的这份一点不碰；换的动作在软件退出以后才做，几次改名就完成。
/// - 换到一半出错会把旧的放回去，并记下来，下次打开时说“没换成”。
/// - Windows 由新版的 feijian.exe 自己来换（`windows/runner/update_apply.cpp`）：新版要是在这台电脑上打不开，
///   旧版不会动。macOS 用系统自带的 sh。
class AppUpdater extends ChangeNotifier {
  AppUpdater(this.update, {this.target, Directory? staging, this._httpClient})
    : staging = staging ?? Directory(defaultStaging(target)) {
    update.addListener(_onInfo);
  }

  static AppUpdater? instance;

  final AppUpdate update;

  /// 换不了时为 null。
  final InstallTarget? target;

  /// 下载、解开新版的地方。
  final Directory staging;
  final HttpClient Function()? _httpClient;

  /// 等哪个进程退出后再换；测试里换成别的。
  @visibleForTesting
  int oldPid = pid;

  /// 换之前让后台给 AI 用的、闲着的那几份先退出，不然会当成还有窗口开着；测试里换成不动真的。
  @visibleForTesting
  Future<void> Function() dismissAgents = AgentPresence.dismissIdle;

  UpdatePhase _phase = UpdatePhase.idle;
  int _received = 0;
  String _error = '';
  bool _applyFailed = false;
  bool _cancel = false;
  bool _reopen = false;
  bool _launched = false;

  /// 小包用不了（拼不出来、下不到）：这次运行里都下整个的。
  bool _patchBad = false;

  /// 正在下的那个有多大。
  int _size = 0;
  bool _usingFull = false;

  /// 从开始下到现在；没在下时为 null。
  Stopwatch? _clock;
  bool _slow = false;

  /// 下了这么久，照现在的速度还要 [slowLeft] 以上，就算太慢（整包放在 GitHub，国内网络不稳时会这样）。
  @visibleForTesting
  static Duration slowAfter = const Duration(seconds: 15);
  @visibleForTesting
  static Duration slowLeft = const Duration(minutes: 5);

  /// 解好、等着换的那个版本和它的位置。
  ({String version, String root})? _staged;

  UpdatePhase get phase => _phase;
  int get received => _received;
  int get total => _phase == UpdatePhase.downloading ? _size : (_patch ?? update.info?.package)?.size ?? 0;
  int get percent => total == 0 ? 0 : (_received * 100 ~/ total).clamp(0, 100);

  /// 下完了，正在拼、核对。
  bool get finishing => _phase == UpdatePhase.downloading && _size > 0 && _received >= _size;

  /// 本来下小包，没成，正在改下整个的：窗口里说一声，不然大小突然从 5 MB 变成 80 MB 看不懂。
  bool get usingFull => _phase == UpdatePhase.downloading && _usingFull;

  /// 下得太慢：窗口里提示可以去网页从网盘下。
  bool get slow => _phase == UpdatePhase.downloading && _slow;

  bool _tooSlow() {
    final spent = _clock?.elapsed;
    if (spent == null || spent < slowAfter || _received >= _size) return false;
    return _received == 0 || spent * ((_size - _received) / _received) > slowLeft;
  }

  /// 这个版本能用的小包。
  UpdatePackage? get _patch {
    final patch = update.info?.patch;
    return !_patchBad && patch != null && patch.from.contains(update.currentVersion) ? patch : null;
  }

  /// 没成的原因，一句话。
  String get error => _error;

  /// 没成的是“换”这一步（上次退出时），不是下载。
  bool get applyFailed => _applyFailed;

  /// 下好的是哪个版本。
  String? get stagedVersion => _staged?.version;

  /// 能不能在软件里一键更新；不能时只给“去网页下载”。
  bool get canInstall => target != null && (update.info?.package != null || _patch != null);

  /// Windows 放在软件自己的文件夹里：和软件在同一个盘，换的时候改个名就行，不用再拷一遍。
  static String defaultStaging(InstallTarget? target) {
    if (Platform.isWindows && target != null) return p.join(target.path, '.feijian-update');
    final home = Platform.environment['HOME'];
    return Platform.isMacOS && home != null
        ? p.join(home, 'Library', 'Caches', 'com.feige177.feijian', 'update')
        : p.join(Directory.systemTemp.path, 'feijian_update');
  }

  File get _readyFile => File(p.join(staging.path, 'ready.json'));
  File get _failedFile => File(p.join(staging.path, 'failed.txt'));

  /// 启动时调用：上次下好没换的接着等换，换失败的说一声，其余剩下的清掉。
  Future<void> restore() async {
    if (!staging.existsSync()) return;
    if (_failedFile.existsSync()) {
      await _clean();
      _set(UpdatePhase.failed, error: '上次没换成', applyFailed: true);
      return;
    }
    try {
      final json = jsonDecode(await _readyFile.readAsString()) as Map;
      // 记的是相对位置：软件的文件夹挪了地方也找得到。
      final version = json['version'] as String, root = p.normalize(p.join(staging.path, json['root'] as String));
      final latest = update.info?.latest;
      if (compareVersions(version, update.currentVersion) > 0 &&
          (latest == null || compareVersions(latest, version) <= 0) &&
          p.isWithin(staging.path, root) &&
          _complete(root)) {
        _staged = (version: version, root: root);
        _set(UpdatePhase.ready);
        return;
      }
      await _clean();
    } catch (_) {
      // 没下完的、看不懂的：可能是另一个窗口正在下，十分钟没动过才清。
      if (_idleFor(const Duration(minutes: 10))) await _clean();
    }
  }

  bool _idleFor(Duration time) {
    try {
      final since = DateTime.now().subtract(time);
      return staging.listSync().every((f) => f.statSync().modified.isBefore(since));
    } on FileSystemException {
      return false;
    }
  }

  /// 又查到更新的版本：下好的旧一点的不要了。
  void _onInfo() {
    final latest = update.info?.latest, staged = _staged?.version;
    if (_phase != UpdatePhase.ready || latest == null || staged == null || _launched) return;
    if (compareVersions(latest, staged) <= 0) return;
    _staged = null;
    _set(UpdatePhase.idle);
    unawaited(_clean());
  }

  void _set(UpdatePhase phase, {String error = '', bool applyFailed = false}) {
    _phase = phase;
    _error = error;
    _applyFailed = applyFailed;
    notifyListeners();
  }

  /// 下载、核对、解开。失败时 [phase] 是 failed，取消时回到 idle。
  Future<void> start() async {
    final info = update.info;
    if (info == null || !canInstall || _phase == UpdatePhase.downloading) return;
    _cancel = false;
    _received = 0;
    _size = total;
    _usingFull = false;
    _set(UpdatePhase.downloading);
    try {
      final root = await _download(info);
      if (_cancel) throw const AsrDownloadCancelled();
      await _readyFile.writeAsString(
        jsonEncode({'version': info.latest, 'root': p.relative(root, from: staging.path)}),
      );
      _staged = (version: info.latest, root: root);
      _set(UpdatePhase.ready);
    } on AsrDownloadCancelled {
      await _clean();
      _set(UpdatePhase.idle);
    } catch (e) {
      await _clean();
      _set(UpdatePhase.failed, error: _reason(e));
    }
  }

  /// 小包连不上时，隔这么久再试一次。
  @visibleForTesting
  static Duration retryAfter = const Duration(seconds: 1);

  /// 先小包，小包不行再整个的；返回解好的新版的位置。
  Future<String> _download(UpdateInfo info) async {
    final full = info.package, version = info.latest;
    if (_patch case final patch?) {
      Future<String> small() => _fetch(patch, version, (zip, dir) => _assemble(zip, target!.running, dir, version));
      try {
        try {
          return await small();
        } catch (e) {
          // 闪断一下就换成大十几倍的整包不划算，再试一次；等到超时的已经等够久了，不再等。
          if (!_offline(e) || e is TimeoutException) rethrow;
          await Future<void>.delayed(retryAfter);
          if (_cancel) throw const AsrDownloadCancelled();
          return await small();
        }
      } catch (e) {
        // 磁盘满了，换成整个的也一样不行。
        if (e is AsrDownloadCancelled || _diskFull(e)) rethrow;
        // 只是连不上的话，小包本身没问题：整包也没下成时，重试还是先下小包。
        if (!_offline(e)) _patchBad = true;
        if (full == null) rethrow;
      }
      _usingFull = true;
    }
    return _fetch(full!, version, _unpack);
  }

  /// 下载 [pkg]、核对，交给 [unpack] 放进文件夹，再看新版是不是完整。
  Future<String> _fetch(UpdatePackage pkg, String version, Future<void> Function(String zip, String dir) unpack) async {
    await _clean();
    await staging.create(recursive: true);
    final zip = p.join(staging.path, '$version.zip'), dir = p.join(staging.path, version);
    _size = pkg.size;
    _received = 0;
    _slow = false;
    _clock = Stopwatch()..start();
    notifyListeners();
    // 一点数据都不来时也要能发现：每秒看一眼，快慢变了才通知界面。
    final watch = Timer.periodic(const Duration(seconds: 1), (_) {
      final slow = _tooSlow();
      if (slow == _slow) return;
      _slow = slow;
      notifyListeners();
    });
    final String sha;
    try {
      sha = await fetchWithSha256(
        pkg.url,
        zip,
        cancel: () => _cancel,
        httpClient: _httpClient,
        report: (got) {
          if (got > pkg.size) throw const UpdateException('下到的文件不对');
          final before = percent, mb = _received >> 20;
          _received = got;
          if (percent != before || _received >> 20 != mb) notifyListeners();
        },
      );
    } finally {
      watch.cancel();
      _clock = null;
      _slow = false;
    }
    if (sha != pkg.sha256) throw const UpdateException('下到的文件不完整');
    await unpack(zip, dir);
    await File(zip).delete();
    return _checked(dir);
  }

  /// 不下了（正在下的丢掉）。
  void cancel() => _cancel = true;

  /// 28、112：macOS、Windows 的“没有空间了”。
  static bool _diskFull(Object e) => e is FileSystemException && const {28, 112}.contains(e.osError?.errorCode);

  /// 连不上、传到一半断了（服务器回了 404 一类的不算）。
  static bool _offline(Object e) => switch (e) {
    HttpException(:final message) => !message.startsWith('HTTP '),
    TimeoutException() || SocketException() || TlsException() => true,
    _ => false,
  };

  static String _reason(Object e) => switch (e) {
    UpdateException() => e.message,
    TimeoutException() => '网络太慢，断开了',
    FileSystemException() => _diskFull(e) ? '磁盘满了，存不下' : '新版存不下来',
    // fetchWithSha256 收到 404 一类时是 “HTTP 404”；别的是传到一半断了。
    HttpException(:final message) when message.startsWith('HTTP ') => '新版暂时下不了',
    IOException() => '网络断了',
    _ => '新版解不开',
  };

  /// 用小包和正在用的这份拼出新版。
  static Future<void> _assemble(String zip, String current, String dir, String version) {
    final to = p.join(dir, Platform.isMacOS ? 'feijian.app' : 'feijian');
    return Isolate.run(() => assembleFromPatch(zip: zip, current: current, to: to, version: version));
  }

  /// 解开整个安装包。
  Future<void> _unpack(String zip, String dir) async {
    await Directory(dir).create(recursive: true);
    if (Platform.isMacOS) {
      // 系统自带的 ditto 保得住签名和快捷方式。
      final r = await Process.run('/usr/bin/ditto', ['-x', '-k', zip, dir]);
      if (r.exitCode != 0) {
        throw UpdateException('${r.stderr}'.contains('No space left') ? '磁盘满了，存不下' : '新版解不开');
      }
    } else {
      await Isolate.run(() => extractFileToDisk(zip, dir));
    }
  }

  /// [dir] 里的新版是完整的，返回它的位置（Windows 是带 feijian.exe 的文件夹，macOS 是 .app）。
  Future<String> _checked(String dir) async {
    final root = [dir, for (final d in Directory(dir).listSync().whereType<Directory>()) d.path].where(_complete);
    if (root.isEmpty) throw const UpdateException('新版里缺东西');
    if (Platform.isMacOS) {
      final r = await Process.run('/usr/bin/codesign', ['--verify', '--deep', '--strict', root.first]);
      if (r.exitCode != 0) throw const UpdateException('新版不完整');
    }
    return root.first;
  }

  /// [root] 里该有的都有。
  static bool _complete(String root) => Platform.isWindows
      ? File(p.join(root, 'feijian.exe')).existsSync() && File(p.join(root, 'data', 'app.so')).existsSync()
      : File(p.join(root, 'Contents', 'MacOS', 'feijian')).existsSync();

  Future<void> _clean() async {
    _staged = null;
    try {
      if (staging.existsSync()) await staging.delete(recursive: true);
    } on FileSystemException {
      // 删不掉的下次启动再清。
    }
  }

  /// “重新打开”：把换的活交出去，成功了返回 true，接着退出软件；换好后会自己打开。
  Future<bool> prepareReopen() async {
    _reopen = true;
    if (await applyOnExit()) return true;
    _reopen = false;
    _set(UpdatePhase.failed, error: '没换成', applyFailed: true);
    return false;
  }

  /// 软件要退出时调用：有下好的新版，就交给一个单独的小程序，等软件完全退出后换上。
  Future<bool> applyOnExit() async {
    final staged = _staged, to = target;
    if (_phase != UpdatePhase.ready || staged == null || to == null) return false;
    if (_launched) return true;
    final reopen = _reopen ? '1' : '0';
    await dismissAgents();
    try {
      if (Platform.isWindows) {
        await Process.start(
          p.join(staged.root, 'feijian.exe'),
          ['--feijian-apply-update', '$oldPid', to.path, staging.path, reopen],
          mode: ProcessStartMode.detached,
          workingDirectory: Directory.systemTemp.path,
        );
      } else {
        // 软件退出时会把自己启动的程序连同它们的子进程全关掉（AppDelegate），系统也会清掉同一组的进程。
        // 所以隔一层再启动：外面这层 sh 马上结束，里面干活的就不再算软件的子进程，也在另一组里。
        final r = await Process.run('/bin/sh', [
          '-c',
          r'set -m; /bin/sh -c "$0" "$@" </dev/null >/dev/null 2>&1 &',
          macApplyScript,
          'feijian-update',
          '$oldPid',
          to.path,
          staged.root,
          staging.path,
          reopen,
        ], workingDirectory: '/');
        if (r.exitCode != 0) return false;
      }
      return _launched = true;
    } on ProcessException {
      return false;
    }
  }

  @override
  void dispose() {
    update.removeListener(_onInfo);
    _cancel = true;
    super.dispose();
  }
}

class UpdateException implements Exception {
  const UpdateException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// macOS 换新版：$1 旧软件的进程号，$2 软件的位置，$3 解好的新版，$4 放新版的文件夹，$5 为 1 时换好就打开。
///
/// 先把新版挪到软件旁边，再两次改名换上；哪一步不成都把旧的放回去。还有别的窗口开着就先不换，下次退出时再来。
@visibleForTesting
const macApplyScript = r'''
pid=$1; app=$2; new=$3; stage=$4; reopen=$5
export LC_ALL=en_US.UTF-8
dir=$(dirname "$app")
case "$app" in /*.app) ;; *) exit 1;; esac
tmp="$dir/.feijian-new.app"; bak="$dir/.feijian-old.app"
n=0
while kill -0 "$pid" 2>/dev/null; do n=$((n+1)); [ $n -gt 300 ] && exit 1; sleep 0.1; done
n=0
while ps -axo comm= | grep -Fq -- "$app/Contents/MacOS/"; do n=$((n+1)); [ $n -le 50 ] || { [ "$reopen" = 1 ] && open -n "$app"; exit 1; }; sleep 0.1; done
back() {
  if [ ! -e "$app" ] && [ -e "$bak" ]; then mv "$bak" "$app"; fi
  rm -rf "$tmp"
  echo "$1" > "$stage/failed.txt"
  if [ "$reopen" = 1 ] && [ -e "$app" ]; then open -n "$app"; fi
  exit 1
}
if [ ! -e "$app" ] && [ -e "$bak" ]; then mv "$bak" "$app"; fi
rm -rf "$tmp" "$bak"
mv "$new" "$tmp" || back move-new
if [ -e "$app" ]; then mv "$app" "$bak" || back move-old; fi
mv "$tmp" "$app" || back rename
rm -rf "$bak" "$stage"
if [ "$reopen" = 1 ]; then open -n "$app"; fi
exit 0
''';
