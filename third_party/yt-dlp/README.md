# 随包分发的 yt-dlp（可选）

字幕页“⚡下载 / 📋提取文案”先用 yt-dlp 下载，失败再按各平台解析出的直链下载（与 4.0 相同）。

| 平台 | 放在这里 | 来源 |
| --- | --- | --- |
| macOS | `macos/yt-dlp` | yt-dlp 官方 Release 的 `yt-dlp_macos`，改名为 `yt-dlp` 并 `chmod +x` |
| Windows | `windows/yt-dlp.exe` | yt-dlp 官方 Release 的 `yt-dlp.exe` |

放好后重新构建即可：macOS 由 `tools/embed_ffmpeg_macos.sh` 一并放进 `.app/Contents/MacOS` 并签名，Windows 由 CMake 装到 `feijian.exe` 旁边。

没有内置时，程序依次查找环境变量 `FEIJIAN_YTDLP`、系统 PATH；都找不到就跳过 yt-dlp，只用直链下载（抖音、B 站、快手、微博、小红书、皮皮搞笑、皮皮虾的解析器仍然可用）。

注意：通过 pip / uv 安装的 yt-dlp 是 Python 脚本，不能直接拷进程序包，必须用官方独立版。
