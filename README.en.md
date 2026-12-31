<div align="center">

<img src="docs/图标.webp" width="104" alt="Feijian icon">

# Feijian · 非丨剪

[简体中文](README.md) · **English**

**Local video tools for macOS and Windows, with a built-in MCP server for Codex.**

Trim pauses, sync cameras by sound, and catch black frames before you publish.<br>
Drop files into the app or ask Codex to run the same tools on your computer.

[![downloads](https://img.shields.io/github/downloads/s840207702/feijian/total?label=downloads&color=6200EE)](https://github.com/s840207702/feijian/releases)

[Download](#download) · [Try it](#try-it) · [All 12 tools](#all-12-tools) · [MCP and CLI](#mcp-and-cli) · [Build from source](#build-from-source)

</div>

## Try it with Codex

Before trimming an interview, compare how much time each preset would save. [Connect Feijian to Codex](#mcp-and-cli), start a new chat and replace the path below with your own.

> Use Feijian to preview all three pause-trimming presets on `/Users/me/Movies/interview.mp4`. Compare the resulting durations and wait for me to choose before exporting.

Feijian’s `trim_pauses` tool runs locally with `preview: true`. For example, on a 3.0-second test clip, it reported **1.1 s** for Gentle (稳健), **1.2 s** for Balanced (精炼) and **1.0 s** for Tight (紧凑). The preview creates no video files.

<div align="center">

<img src="docs/演示.webp" width="100%" alt="Feijian frames a screenshot, trims pauses from a recording and organizes a folder of files.">

</div>

**The app interface is in Chinese.** This guide pairs each task with the label you’ll see on screen. The built-in speech recognizer is designed for Mandarin Chinese. Tools such as camera sync and silence detection work from the audio signal.

## Download

Open the [latest release](https://github.com/s840207702/feijian/releases/latest) and choose a ZIP under **Assets**.

| Computer | Filename ends in | System |
| --- | --- | --- |
| Mac with Apple silicon | `macos-arm64.zip` | macOS 12 or later |
| Intel Mac | `macos-intel.zip` | macOS 12 or later |
| Windows PC | `windows-x64.zip` | 64-bit Windows 11 |

- **Mac** — Check Apple menu → About This Mac for your chip. Unzip the download and move `feijian.app` to Applications.
- **Windows** — Extract the entire ZIP. Keep the files together and launch `feijian.exe`.

The builds may trigger an operating system warning on first launch. Verify that the archive came from this repository’s Releases page. To update, choose **更新** in the app or replace the previous installation after quitting.

## Try it

**Shorten a talking-head recording.** Open **过滤** and drop in a clip with a few long pauses. Pick a preset based on how much breathing room you want to keep.

| Preset | Targets pauses longer than | Try it for |
| --- | --- | --- |
| 稳健 · Gentle | 0.80 s | Tutorials with deliberate pauses |
| 精炼 · Balanced | 0.25 s | Interviews and vlogs |
| 紧凑 · Tight | 0.15 s | Fast-paced shorts |

Feijian saves a separate cut. In the example below, an 8.3-second recording becomes 6.1 seconds. You can bring the result straight into your editor.

**Sync a multicamera shoot.** Open **机位** and drop in the camera clips and a separate audio recording from the same take. A clap audible on every track makes a good reference. Feijian matches the shared sound and exports aligned files so you can still switch angles in your editor.

<p align="center">
<img src="docs/过滤.webp" width="49%" alt="Trim pauses from an 8.3-second recording to get a 6.1-second cut.">
<img src="docs/机位.webp" width="49%" alt="Three camera tracks aligned to the same clap.">
</p>

## All 12 tools

| Tab | Task | What you get |
| --- | --- | --- |
| 分割 | Split footage | Separate clips at scene changes or fixed intervals. |
| 混剪 | Assemble montages | Multiple edits from a folder of clips. |
| 过滤 | Trim speech | A tighter cut with optional retake removal or a replacement line you record. |
| 机位 | Sync cameras | Separate files aligned by their audio. |
| 字幕 | Transcribe speech | SRT captions and a TXT transcript, with optional corrections against a script. On Mac, also an FCPXML that opens in Final Cut Pro as editable titles. |
| 水印 | Add a watermark | Text or a logo in a fixed, tiled or random position. |
| 加壳 | Frame a screen capture | A screenshot or recording inside a phone frame with a transparent background. |
| 运镜 | Animate a screen capture | A video with 3D camera moves that draw attention to details. |
| 整理 | Organize files | A preview of suggested names, folders and duplicates, with an undo option for moves. |
| 转换 | Convert files | Converted, compressed or resized media, plus PDF tools. |
| 觅音 | Clean up audio | Isolated vocals, reduced noise, normalized levels, extracted audio or a new recording. |
| 审片 | Check an export | A report on audio levels, black frames, location metadata and flagged wording, with fixes for supported issues. |

<details>
<summary>See the tools in action</summary>

<img src="docs/加壳.webp" width="49%" alt="Phone frames for screenshots">
<img src="docs/运镜.webp" width="49%" alt="A camera move across a dashboard screenshot">
<img src="docs/整理.webp" width="49%" alt="A preview of proposed file names">
<img src="docs/审片.webp" width="49%" alt="Checks for quiet audio, a black opening and location data">
<img src="docs/界面.webp" width="100%" alt="The Chinese interface for trimming, camera sync, captions and phone frames">

</details>

## Files and privacy

Media processing runs locally. Exports leave the originals in place. **整理** can rename and move originals, so review its plan before applying it.

- The app checks for updates at launch. Speech recognition, noise reduction and vocal separation download models on first use and can then run offline.
- Pasting a video link into **字幕** downloads the linked media. Only use content you have permission to process.
- Local tools require no API key. If you enable cloud proofreading or AI file naming, Feijian sends text such as transcripts or text extracted from images to your chosen provider. The source media stays on your computer.

## MCP and CLI

The desktop app includes a [Model Context Protocol server](app/lib/src/agent/agent_server.dart). Your client starts Feijian in the background and communicates over standard input and output. There is no listening port.

On macOS, run the command for your client.

**Codex**

```bash
codex mcp add feijian -- /Applications/feijian.app/Contents/MacOS/feijian --mcp
```

**Claude Code**

```bash
claude mcp add --scope user feijian -- /Applications/feijian.app/Contents/MacOS/feijian --mcp
```

On Windows, replace the executable path with the full path to your extracted app, for example `"D:\Feijian\feijian.exe"`. For other MCP clients, set the executable as the command and pass `--mcp` as its argument.

You can also preview the same operation directly from a macOS terminal. Replace the sample path with an absolute file path. The preview writes no edited clip.

```bash
FEIJIAN=/Applications/feijian.app/Contents/MacOS/feijian
"$FEIJIAN" --tools
"$FEIJIAN" --call trim_pauses '{"paths":["/Users/me/Movies/take.mp4"],"preview":true}'
```

See the [tool definitions](app/lib/src/agent/agent_tools.dart) for parameters. Your MCP client’s own data policy applies to the prompts, paths and tool results it receives.

## Build from source

Install [Flutter](https://flutter.dev) 3.50 or later, plus Xcode on macOS or Visual Studio with the Desktop development with C++ workload on Windows.

```bash
git clone https://github.com/s840207702/feijian.git
cd feijian
flutter pub get
```

Put standalone builds of `ffmpeg` and `ffprobe` for your architecture in one folder. Substitute that folder in the commands below. See [FFmpeg packaging notes](third_party/ffmpeg/README.md) for details in Chinese.

**macOS**

```bash
tools/prepare_ffmpeg_macos.sh "/path/to/ffmpeg/bin"
cd app
flutter run -d macos
```

**Windows PowerShell**

```powershell
.\tools\prepare_ffmpeg_windows.ps1 -Source "C:\ffmpeg\bin"
cd app
flutter run -d windows
```

### Where to start in the code

| Directory | Responsibility |
| --- | --- |
| [app/lib/src/features](app/lib/src/features) | Flutter UI and controllers for each tool |
| [app/lib/src/agent](app/lib/src/agent) | CLI and MCP entry points that reuse the same controllers |
| [packages/core](packages/core) | Pure Dart rules for timing, file names and FFmpeg commands |
| [packages/engine](packages/engine) | Process execution, progress and job queues |
| [packages/online](packages/online) | Link resolution and optional AI services |
| [native](native) | Camera rendering with SceneKit on macOS and Direct3D 11 on Windows |
| [tools](tools) | Dependency setup, packaging and releases |

## Contributing

[Open an issue](https://github.com/s840207702/feijian/issues/new/choose) with your OS, Feijian version, tool, input format and steps to reproduce. Remove private details from screenshots and sample files.

For larger changes, discuss the workflow in an issue first. Branch from `main`, run `flutter analyze` at the root, `flutter test` in `app` and `dart test` in each of the three packages. Mention which platforms you tested and include before-and-after screenshots for UI changes.

The public repository receives snapshots at release time. The maintainer tests contributions in the development repository before including them in a release. See the [contributing guide](CONTRIBUTING.md) and [development log](开发记录.md) in Chinese.

## Credits and license

Feijian uses [FFmpeg](https://ffmpeg.org/), [Flutter](https://flutter.dev/), [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) and [PDFium](https://pdfium.googlesource.com/pdfium/). See [third-party notices](third_party/第三方软件说明.md) for the full list.

The code is licensed under [MIT](LICENSE). Versions up to and including 5.56.4 remain under GPL-3.0. The bundled FFmpeg is a separate program under its own GPL-3.0 license; see the [third-party notices](third_party/第三方软件说明.md) before redistributing the installers. The 非丨剪 name, app icon and mascot are excluded. Use your own branding when redistributing a modified build. Third-party logos belong to their respective owners.
