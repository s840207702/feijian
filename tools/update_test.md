# 试一键更新（发版前走一遍）

自动测试管不到的是最后一步：软件真的退出、文件真的换掉、新版真的打开。要用两个打好的包试，下载地址是本机的。

1. 打两个连本机的包，旧的用现在的版本号，新的把 `app/pubspec.yaml` 临时改大一号（在单独的 `git worktree` 里做，别覆盖正在用的那份）：
   `flutter build macos --release --build-name=… --build-number=… --dart-define=FEIJIAN_UPDATE_URL=http://127.0.0.1:8123/version.json`
   （Windows 换成 `flutter build windows`）。
2. 打包：Mac `APP=…/feijian.app tools/package_macos.sh`，Windows `tools\package_windows.ps1 -Test`。
3. 备齐要发的东西，放到一个文件夹里开假网站（整包、小包、version.json 都在同一层；只试一个平台时加 `--keep`）：
   `python3 tools/version_json.py --full-url http://127.0.0.1:8123 --patch-url http://127.0.0.1:8123 --note '试一下' --base 旧版.zip --out 发版 新版.zip`，
   `mkdir web && cp 发版/*/*.zip 发版/version.json web/ && cd web && python3 -m http.server 8123 --bind 127.0.0.1`。
4. 旧版解压到一个带空格和中文的文件夹里打开，看这几种：
   - 更新 → 重新打开：几秒后自己打开新版，标题上的版本号变了，设置还在，旁边没有剩下的文件夹；
   - 假网站的记录里只下了小包（`…-update.zip`），没下整包；换好的新版和新版 zip 解开的逐个文件一样；
   - 把旧版里随便一个文件改掉再更新：自动改下整包，照样换得成；
   - 更新 → 退出时再换 → 关掉软件：再打开就是新版；
   - 换的时候有文件被占着：旧版原样还在、能打开，并说“没换成新版”；
   - 同时开着两个窗口：关掉一个时不换，两个都关了才换。
   - Windows 上再看一眼系统日志（事件查看器 → Windows 日志 → 应用程序），没有 feijian.exe 的 Application Error：
     退出时崩了照样换得成，只是会慢几秒，光看结果看不出来。

Mac 上试的时候，`app_settings.dart`、`app_updater.dart` 和 `AppInfo.xcconfig` 里的 `com.feige177.feijian` 要在 worktree 里换个名字，
免得把试出来的更新信息写进自己正在用的设置。Windows 启动旧版前把 `APPDATA` 指到临时文件夹就行。

正式包里没有本机地址：两个打包脚本都会检查，不连正式网站的包打不出来。
