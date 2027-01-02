<div align="center">

<img src="docs/图标.webp" width="104" alt="非丨剪的图标">

# 非丨剪

**简体中文** · [English](README.en.md)

**剪辑以外的活，交给非剪。**

去停顿、对机位、配字幕、加水印、理素材，把文件拖进来就开始。<br>
全在你自己的电脑上处理，素材不上传。

[![最新版](https://img.shields.io/github/v/release/s840207702/feijian?label=%E6%9C%80%E6%96%B0%E7%89%88&color=6200EE)](https://github.com/s840207702/feijian/releases/latest)
[![累计下载](https://img.shields.io/github/downloads/s840207702/feijian/total?label=%E7%B4%AF%E8%AE%A1%E4%B8%8B%E8%BD%BD&color=6200EE)](https://github.com/s840207702/feijian/releases)
[![平台](https://img.shields.io/badge/%E5%B9%B3%E5%8F%B0-macOS%20%7C%20Windows-6200EE)](#下载)
[![许可证](https://img.shields.io/badge/%E8%AE%B8%E5%8F%AF%E8%AF%81-MIT-6200EE)](LICENSE)

[下载](#下载) · [能做什么](#能做什么) · [常见问题](#常见问题) · [自己编译](#自己编译) · [反馈和参与](#反馈和参与)

<img src="docs/演示.webp" width="100%" alt="把截图、口播、一堆素材分别拖进非剪，拿到装进手机外框的图、去掉停顿的口播、理好的文件夹">

</div>

## 为什么做它

剪辑软件管剪，可剪之前要理素材、去停顿、对机位，剪完还要配字幕、加水印、查一遍再发。非剪把这些活收进一个小窗口：

- **拖进来就开始**：一个文件、一批文件、整个文件夹都行，不用建工程。
- **素材不上传**：视频、声音、图片都在你的电脑上处理，没网也能用。
- **原文件不动**：成品另存一份。只有“整理”会挪文件，挪之前先给你看，挪完能撤销。

## 能做什么

### 剪辑：剪之前，粗活先干完

<p align="center">
<img src="docs/过滤.webp" width="49%" alt="过滤：8.3 秒的口播去掉停顿，剩 6.1 秒">
<img src="docs/机位.webp" width="49%" alt="机位：三台机器录的声音按同一声拍手对齐">
</p>

| 功能 | 拖进去 | 拿到 |
| :--- | :--- | :--- |
| **分割** | 长视频 | 按镜头或按时长切成的一段段 |
| **混剪** | 素材文件夹 | 一次拼出的一批成片 |
| **过滤** | 口播 | 没有停顿的一条，三档可选；说错重说的也能一起剪掉；哪句录错了能补录，自动接回原片 |
| **机位** | 同一场的几台视频和录音 | 按现场声音对齐，每台一条 |

### 包装：画面从里到外包装好

<p align="center">
<img src="docs/加壳.webp" width="49%" alt="加壳：照片装进不同品牌的手机外框">
<img src="docs/运镜.webp" width="49%" alt="运镜：一张后台截图做成会推镜头的视频">
</p>

| 功能 | 拖进去 | 拿到 |
| :--- | :--- | :--- |
| **字幕** | 视频、音频 | SRT 和 TXT，能照着口播稿改错字；Mac 上能再出一份 Final Cut 直接能改的字幕 |
| **水印** | 视频 | 铺满、固定或随机位置的文字、logo |
| **加壳** | 截图、录屏 | 装进手机外框，背景透明，能直接叠到片子上 |
| **运镜** | 截图、录屏 | 自动找重点的 3D 运镜，十种镜头 |

### 文件：素材进来理好，成片出去查好

<p align="center">
<img src="docs/整理.webp" width="49%" alt="整理：一堆乱名字的文件按类型起好名字">
<img src="docs/审片.webp" width="49%" alt="审片：查出声音偏小、开头黑屏、带着拍摄地点，修好另存">
</p>

| 功能 | 拖进去 | 拿到 |
| :--- | :--- | :--- |
| **整理** | 下载、桌面、任意文件夹 | 按类型和内容起好名字（听开头说了什么、读截图上的字），重复的挑出来，能撤销 |
| **转换** | 视频、音频、图片、PDF | 换格式、压小、改尺寸 |
| **觅音** | 视频、音频 | 人声伴奏分离、降噪、统一音量、提取音频，也能直接录一段 |
| **审片** | 要发的视频 | 查声音、黑屏、拍摄地点、敏感说法，能修的一键修 |

<details>
<summary><b>软件界面长什么样</b></summary>
<br>
<img src="docs/界面.webp" width="100%" alt="过滤、机位、字幕、加壳四个页面">
</details>

## 下载

到[发布页](https://github.com/s840207702/feijian/releases/latest)，按你的电脑选一个：

| 你的电脑 | 下载哪个 | 系统要求 |
| :--- | :--- | :--- |
| Mac，M1 到最新的 M 系列芯片 | 名字带 `macos-arm64` 的 | macOS 12 或更新 |
| Mac，Intel 芯片 | 名字带 `macos-intel` 的 | macOS 12 或更新 |
| Windows | 名字带 `windows-x64` 的 | Windows 11，64 位 |

分不清 Mac 是哪种：点左上角苹果菜单 →“关于本机”，写着“芯片 Apple M…”的是 M 系列，写着“处理器 Intel…”的是 Intel。

<details>
<summary><b>第一次打开，被系统拦住了</b></summary>

软件没有买苹果和微软的付费签名，第一次打开会拦一下，之后就不拦了。

- **Mac**：解压后把 `feijian.app` 拖进“应用程序”再打开。被拦住时，到“系统设置 → 隐私与安全性”，往下翻，点“仍要打开”。
  - 只弹“应用程序 feijian 无法打开”、设置里也找不到“仍要打开”时：打开“终端”（在启动台搜“终端”），粘贴下面这行，按回车，再双击打开。
    ```
    xattr -cr /Applications/feijian.app
    ```
    这行只是去掉“从网上下载”的标记，不改软件本身。
- **Windows**：解压整个文件夹，双击 `feijian.exe`。弹出“Windows 已保护你的电脑”时，点“更多信息 → 仍要运行”。

</details>

<details>
<summary><b>装过旧版，怎么更新</b></summary>

软件里点“更新”就行，自己下载、换好、重新打开。想手动换：退出软件，用新的盖掉旧的，设置都在。

</details>

## 常见问题

**有剪辑软件了，还用得上吗？**

用得上。非剪管剪之前和剪之后，做好的文件直接拖进剪辑软件接着剪。

**什么时候会联网？**

- 启动时查一下有没有新版，点了更新才下载。
- 字幕、降噪、人声分离第一次用时下载模型，之后断网也能用。
- 在字幕页贴分享链接下载视频时。请只处理你自己的或有权使用的内容。
- 你自己填了 AI 的 key，用它校对字幕、给文件起名时，文字会发给你选的那家。整理只发本机听出来、读出来的字，原文件不上传。key 加密存在你的电脑上。

**要自己接 AI 吗？**

不用。识别字幕、降噪、人声分离都在本机跑。只有校对字幕、给文件起名想更准时，才需要填你自己的 key（整理面板底下、字幕校对里都能填）。

**能让 AI 来用非剪吗？**

能。非剪内置 MCP 服务，装好就能接，不用另外开启，12 个功能都能调。它跟着你的 AI 工具启动和退出，不监听端口，也不用开非剪的窗口；活都在你电脑上干，只有让它处理视频链接时才联网下载。只要告诉你的 AI 工具非剪装在哪，接一次就行，以后更新软件不用重接。

Mac（Claude Code、Codex 各一条，用哪个跑哪条）：

```bash
claude mcp add --scope user feijian -- /Applications/feijian.app/Contents/MacOS/feijian --mcp
codex mcp add feijian -- /Applications/feijian.app/Contents/MacOS/feijian --mcp
```

Windows 把中间那段换成你解压的位置，例如 `"D:\非丨剪\feijian.exe"`。别的支持 MCP 的工具，启动命令填软件的位置，参数填 `--mcp`。

接好后新开一个对话，跟它说“用非剪把这条口播的停顿和口误剪了，再出一份字幕”。

**有 Linux、手机版吗？**

暂时没有。仓库里有 iOS、Android 的工程，但还没适配，不能用。

## 自己编译

需要 [Flutter](https://flutter.dev) 3.50 或更新；Mac 上要 Xcode，Windows 上要 Visual Studio 的 C++ 桌面开发组件。

```bash
git clone https://github.com/s840207702/feijian.git
cd feijian
flutter pub get
```

再准备一份不依赖其他库的 ffmpeg、ffprobe（要求见 [third_party/ffmpeg](third_party/ffmpeg/README.md)），然后运行。

Mac：

```bash
tools/prepare_ffmpeg_macos.sh <ffmpeg 所在文件夹>
cd app && flutter run -d macos
```

Windows（PowerShell）：

```powershell
tools\prepare_ffmpeg_windows.ps1 -Source <ffmpeg 所在文件夹>
cd app; flutter run -d windows
```

打安装包用 `tools/package_macos.sh --build` 和 `tools\package_windows.ps1`，怎么用写在脚本开头。

<details>
<summary><b>代码怎么分的</b></summary>

```text
app/               界面，每个功能一个文件夹（lib/src/features/）
packages/core/     规则：参数怎么变成 FFmpeg 命令、文件怎么起名，纯 Dart
packages/engine/   执行：调用 ffmpeg、读进度、任务队列
packages/online/   联网：分享链接解析、调用 AI 模型
native/            运镜小程序，Mac（Swift + SceneKit）和 Windows（C++ + Direct3D 11）各一份
tools/             准备 ffmpeg、打包、发版
```

每一版改了什么、为什么这么做、试过哪些不行，都在[开发记录](开发记录.md)里。

</details>

## 反馈和参与

- **用着有问题**：[提一个 Issue](https://github.com/s840207702/feijian/issues/new/choose)，照着模板填就行。
- **想要什么功能**：也提 Issue，说说你平时怎么做、卡在哪一步。
- **想改代码**：先看[参与指南](CONTRIBUTING.md)。

也可以从软件欢迎页上的抖音、视频号、公众号、B 站、小红书找到我。

## 致谢

非剪站在这些开源项目上：[FFmpeg](https://ffmpeg.org)、[Flutter](https://flutter.dev)、[sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx)、[PDFium](https://pdfium.googlesource.com/pdfium/)。完整名单和各自的许可证见[第三方软件说明](third_party/第三方软件说明.md)。

## 许可证

代码按 [MIT](LICENSE) 开源：可以用、可以改、可以再发布，也可以商用，保留版权声明和许可证就行。5.56.4 及更早的版本仍按 GPL-3.0。

安装包里带的 FFmpeg 是单独的程序，按它自己的 GPL-3.0 授权；连同安装包再发布时，也要遵守它的许可证，见[第三方软件说明](third_party/第三方软件说明.md)。

“非丨剪”的名字、软件图标和小人形象不在许可范围内，改版再发布请换成你自己的。抖音、视频号、微信、B 站、小红书的图标属于各自的公司。
