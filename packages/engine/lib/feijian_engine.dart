/// 非丨剪执行层。
///
/// [MediaExecutor] 是唯一的平台边界：桌面端用 [ProcessMediaExecutor] 调随包的
/// ffmpeg 可执行文件；iOS / Android 不能起子进程，以后接入 FFmpeg 库时再写一个实现，
/// 上面的 core 和界面不用改。
library;

export 'src/binaries.dart';
export 'src/child_guard.dart';
export 'src/encoder_probe.dart';
export 'src/file_collector.dart';
export 'src/file_ops.dart';
export 'src/job_queue.dart';
export 'src/keyframes.dart';
export 'src/media_executor.dart';
export 'src/pdf_tool.dart';
export 'src/probe_problem.dart';
export 'src/process_executor.dart';
export 'src/progress_parser.dart';
export 'src/windows_args.dart';
