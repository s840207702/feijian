"""把生成的透明底图标（1024×1024 PNG）按不透明部分裁成正方形，缩小后导出带透明通道的 webp。

用法：python3 tools/posters/finish_icon.py <源 png> <输出 webp> [边长，默认 192]
需要 Pillow 和 numpy。源图必须带透明通道（生成时要求 transparent background）。
"""
import sys

import numpy as np
from PIL import Image

src, dst = sys.argv[1], sys.argv[2]
size = int(sys.argv[3]) if len(sys.argv) > 3 else 192

img = Image.open(src).convert('RGBA')
alpha = np.asarray(img.getchannel('A'))
if alpha.min() == 255:
    sys.exit(f'{src} 没有透明背景')
ys, xs = np.where(alpha > 8)
top, bottom, left, right = ys.min(), ys.max(), xs.min(), xs.max()
side = int(max(bottom - top, right - left) * 1.06)  # 四周留一点边，阴影不贴边
cx, cy = (left + right) / 2, (top + bottom) / 2
box = (int(cx - side / 2), int(cy - side / 2), int(cx - side / 2) + side, int(cy - side / 2) + side)
canvas = Image.new('RGBA', (side, side), (0, 0, 0, 0))
canvas.paste(img.crop(box), (0, 0))
canvas.resize((size, size), Image.LANCZOS).save(dst, 'WEBP', quality=88, method=6)
print(f'{dst}: 主体 {right - left}×{bottom - top}，边长 {side}')
