# 随包分发的 FFmpeg

这里放桌面端打包用的 ffmpeg / ffprobe，二进制不进 git。

| 平台 | 目录 | 准备方式 |
| --- | --- | --- |
| macOS | `macos/ffmpeg`、`macos/ffprobe` | `tools/prepare_ffmpeg_macos.sh [目录] [另一种芯片的目录]` |
| Windows | `windows/ffmpeg.exe`、`windows/ffprobe.exe` | `tools\prepare_ffmpeg_windows.ps1 -Source <目录>` |

Mac 的安装包分 Apple 芯片和 Intel 两个，打包时两种芯片的 ffmpeg 都要有（脚本会把两份合成一个文件）；只在自己电脑上跑，有自己那种就行。

构建时：macOS 由 Xcode 构建阶段调用 `tools/embed_ffmpeg_macos.sh` 放进 `.app/Contents/MacOS` 并签名；Windows 由 `app/windows/CMakeLists.txt` 装到 `feijian.exe` 旁边。

许可证提醒：带 x264/x265 的构建是 GPL。桌面端以独立进程调用、不链接，是目前 4.0 的做法；对外分发时需要附上 FFmpeg 的许可证说明和源码获取方式。iOS / Android 要把 FFmpeg 链接进 App，必须换成不带 GPL 组件的 LGPL 构建。
