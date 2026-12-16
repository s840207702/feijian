# 海报生成（5.1）

觅音、改画、字幕、加壳页的海报用 Codex CLI 的图像生成做出来，再裁切压缩成 `app/assets/posters/` 里的 WebP。

风格：浅色底 `#FAF9FE` 上的立体小物件，哑光白瓷 + 深灰点缀 + `#6200EE` 紫色磨砂玻璃；一张图只讲一件事；不放人物、文字、假按钮（提示文字和模式切换条由程序绘制）。主体放在画面中上部，上下留白给切换条和提示文字。

| 海报 | 页面 | 输出尺寸 | 主体中心 |
| --- | --- | --- | --- |
| miyin_1（母版） | 觅音 · 提取音频 | 960×720 | 0.44 |
| miyin_2 | 觅音 · 格式转换 | 960×720 | 0.44 |
| gaihua_1 | 改画 · 改尺寸 | 960×720 | 0.44 |
| gaihua_2 | 改画 · 转格式 | 960×720 | 0.44 |
| filter_1 | 过滤（5.34.0） | 960×720 | 0.44 |
| review_1 | 审片（5.36.0） | 960×720 | 0.44 |
| tongbu_1 | 同步（5.46.0）：左边手机、相机、无线麦，各拉出一条分段的轨道，一根紫色竖条穿过三条轨道，声波在那儿对齐 | 960×720 | 0.44 |
| tidy_1 | 整理（5.38.0）：下面压着“刚到的一批”卡片，主体放高、缩小 | 960×720 | 0.38，缩小 1.3 |
| subtitle_bg | 字幕 | 960×593（450:278） | 0.42 |
| image_single | 加壳 · 图片单个（竖版） | 600×800 | 0.54，缩小 1.4 |
| image_collage | 加壳 · 图片拼贴（竖版） | 600×800 | 0.54，缩小 1.4 |
| video_single | 加壳 · 视频单个（竖版） | 600×800 | 0.54，缩小 1.4 |
| video_collage | 加壳 · 视频拼贴（竖版） | 600×800 | 0.54，缩小 1.4 |

加壳的 4 张是竖版：生成时设 `SIZE="竖向 1024×1536"`，构图用 `subjects/<名>.composition.txt`（主体占得更满，因为海报在屏幕上只有约 180×240）；先出 image_single，另外 3 张拿它作参考图，手机才是同一款。

步骤：

```bash
W=~/Scratch/$(date +%Y%m%d)-posters
tools/posters/gen.sh $W miyin_1                      # 先出母版，不满意就重出，挑一张
tools/posters/gen.sh $W gaihua_1 $W/miyin_1.png      # 其余都以母版为参考，可并行
python3 tools/posters/finish.py $W/gaihua_1.png app/assets/posters/gaihua_1.webp 960 720
```

图标（拖放方块等用，`app/assets/icons/`）：方形、透明背景，主体描述在 `subjects/icon_*.txt`，构图统一用 `icon_composition.txt`（已复制成各自的 `.composition.txt`）。生成时设 `SIZE="方形 1024×1024"`、以 miyin_1 母版为参考，再用 `finish_icon.py` 按不透明部分裁成正方形、导出 192×192 的透明 WebP：

```bash
SIZE="方形 1024×1024" tools/posters/gen.sh $W icon_video $W/miyin_1.png
python3 tools/posters/finish_icon.py $W/icon_video.png app/assets/icons/video.webp
```

`finish.py` 会把背景校正到 `#FAF9FE`、按主体位置裁成目标比例、导出 WebP（每张 10～15 KB），并打印主体在画面里的范围。改完用 `integration_test/gallery_e2e_test.dart` 截图检查：主体不要压到顶部切换条和底部提示文字。
