#ifndef RUNNER_UPDATE_APPLY_H_
#define RUNNER_UPDATE_APPLY_H_

// 一键更新的最后一步（见 app/lib/src/services/app_updater.dart）。
//
// 旧版退出前启动新版的 feijian.exe，带上
//   --feijian-apply-update <旧版进程号> <软件文件夹> <放新版的文件夹> <1 = 换好就打开>
// 命令行是这个样子时在这里换好并返回 true（主程序直接退出，不开窗口）；否则返回 false，照常启动。
bool RunUpdateApply();

#endif  // RUNNER_UPDATE_APPLY_H_
