<div align="center">

<img src="app/assets/brand/app_icon.png" width="96" alt="非丨剪">

# 非丨剪

剪辑以外的活，交给非剪。

去停顿、对机位、配字幕、加水印、理素材，把文件拖进来就开始。<br>
全在你自己的电脑上处理，素材不上传。

**[下载最新版](https://github.com/s840207702/feijian/releases/latest)** · Mac（Apple 芯片，macOS 12 或更新）· Windows 11（64 位）

</div>

![过滤、机位、字幕、加壳四个页面](docs/界面.webp)

## 能做什么

| | 功能 | 拖进去 → 拿到 |
| --- | --- | --- |
| **剪辑** | 分割 | 长视频 → 按镜头或时长切成一段段 |
| | 混剪 | 素材文件夹 → 一次拼出一批成片 |
| | 过滤 | 口播 → 没有停顿的一条，三档可选 |
| | 机位 | 同一场的几台视频和录音 → 按现场声音对齐，每台一条 |
| **包装** | 字幕 | 视频、音频 → SRT 和 TXT，能照着口播稿改错字 |
| | 水印 | 视频 → 铺满、固定或随机位置的文字、logo |
| | 加壳 | 截图、录屏 → 装进手机外框，背景透明 |
| | 运镜 | 截图、录屏 → 自动找重点的 3D 运镜 |
| **文件** | 整理 | 下载、桌面 → 按类型起好名字，重复的挑出来，能撤销 |
| | 转换 | 视频、音频、图片、PDF → 换格式、压小、改尺寸 |
| | 觅音 | 视频、音频 → 人声伴奏分离、降噪、统一音量、提取音频 |
| | 审片 | 要发的视频 → 查声音、黑屏、拍摄地点、敏感说法，能修的一键修 |

原文件不动，成品另存一份。只有“整理”会挪文件，挪之前先给你看，挪完能撤销。

## 安装

- **Mac**：解压后把 `feijian.app` 拖进“应用程序”。软件没有做苹果的付费公证，第一次打开会被拦住：到“系统设置 → 隐私与安全性”，往下翻，点“仍要打开”。
- **Windows**：解压后双击 `feijian.exe`，整个文件夹放哪里都行。弹出“Windows 已保护你的电脑”时，点“更多信息 → 仍要运行”。
- **装过旧版**：退出软件，用新的盖掉旧的，设置都在。

## 哪些时候会联网

- 启动时查一下有没有新版，点了更新才下载。
- 字幕、降噪、人声分离第一次用时下载模型，之后断网也能用。
- 在字幕页贴分享链接下载视频时。请只处理你自己的或有权使用的内容。
- 你自己填了 AI 的 key，用它校对字幕、给文件起名时，文字会发给你选的那家。不填也能用。key 加密存在你的电脑上（Mac 是系统钥匙串）。

## 自己编译

需要 [Flutter](https://flutter.dev) 3.50 或更新；Mac 上要 Xcode，Windows 上要 Visual Studio 的 C++ 桌面开发组件。

```bash
git clone https://github.com/s840207702/feijian.git
cd feijian
flutter pub get
```

再准备一份不依赖其他库的 ffmpeg、ffprobe（要求见 [third_party/ffmpeg](third_party/ffmpeg/README.md)）：

```bash
tools/prepare_ffmpeg_macos.sh <ffmpeg 所在文件夹>
```

```bash
cd app && flutter run -d macos
```

Windows 用 `tools\prepare_ffmpeg_windows.ps1 -Source <文件夹>` 和 `flutter run -d windows`。打安装包见 `tools/package_macos.sh`、`tools/package_windows.ps1`。

```text
app/               界面，每个功能一个文件夹（lib/src/features/）
packages/core/     规则：参数怎么变成 FFmpeg 命令、文件怎么起名，纯 Dart
packages/engine/   执行：调用 ffmpeg、读进度、任务队列
packages/online/   联网：分享链接解析、调用 AI 模型
native/            运镜小程序，Mac（Swift + SceneKit）和 Windows（C++ + Direct3D 11）各一份
tools/             准备 ffmpeg、打包、发版
```

每一版改了什么、为什么这么做，都在[开发记录](开发记录.md)里。仓库里有 iOS、Android 工程，但还没有适配，暂时不能用。

## 反馈

用着有问题、想要什么功能，提 [Issue](https://github.com/s840207702/feijian/issues)，或者到软件欢迎页上的那几个账号找我。说清楚系统版本、哪个功能、拖了什么文件，最好带一张截图。

## 许可证

代码按 [GPL-3.0](LICENSE) 开源：可以用、可以改、可以再发布；改过再发布的，也要按 GPL-3.0 公开源码。

“非丨剪”的名字、软件图标和小人形象不在许可范围内，改版再发布请换成你自己的。抖音、视频号、微信、B 站、小红书的图标属于各自的公司。

用到的第三方软件和模型见[第三方软件说明](third_party/第三方软件说明.md)。
