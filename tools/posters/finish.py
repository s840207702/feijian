"""把生成的 1536×1024 海报裁成各页需要的比例，背景统一校正到 #FAF9FE，导出 webp。

用法：python3 tools/posters/finish.py <源 png> <输出 webp> <宽> <高> [主体中心的纵向位置，默认 0.44] [缩小倍数，默认 1]
缩小倍数大于 1 时四周补背景色，主体相应变小（小尺寸海报给切换条和提示文字留地方）。
需要 Pillow 和 numpy。
"""
import sys

import numpy as np
from PIL import Image

BG = np.array([0xFA, 0xF9, 0xFE], dtype=np.float32)

src, dst, out_w, out_h = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
target_cy = float(sys.argv[5]) if len(sys.argv) > 5 else 0.44
zoom = float(sys.argv[6]) if len(sys.argv) > 6 else 1.0

img = np.asarray(Image.open(src).convert('RGB')).astype(np.float32)
h, w, _ = img.shape

# 1. 背景校正：四角 40×40 的平均色按通道增益拉到 #FAF9FE（只影响亮部，主体颜色基本不变）。
corners = np.concatenate([
    img[:40, :40].reshape(-1, 3), img[:40, -40:].reshape(-1, 3),
    img[-40:, :40].reshape(-1, 3), img[-40:, -40:].reshape(-1, 3),
])
measured = corners.mean(axis=0)
img = np.clip(img * (BG / measured), 0, 255)

# 2. 主体范围：与背景差异明显的像素（阴影很淡，阈值取 18）。
diff = np.abs(img - BG).max(axis=2)
ys, xs = np.where(diff > 18)
top, bottom, left, right = ys.min(), ys.max(), xs.min(), xs.max()

# 3. 裁切：目标比例下尽量保留宽度；主体水平居中，纵向中心放在 target_cy。
aspect = out_w / out_h
crop_w = min(w, int(round(h * aspect)))
crop_h = int(round(crop_w / aspect))
if crop_h > h:
    crop_h = h
    crop_w = int(round(h * aspect))
if zoom > 1:
    crop_w, crop_h = int(round(crop_w * zoom)), int(round(crop_h * zoom))
    pad_y, pad_x = crop_h, crop_w
    img = np.concatenate([np.broadcast_to(BG, (pad_y, w, 3)), img, np.broadcast_to(BG, (pad_y, w, 3))], axis=0)
    img = np.concatenate([np.broadcast_to(BG, (img.shape[0], pad_x, 3)), img, np.broadcast_to(BG, (img.shape[0], pad_x, 3))], axis=1)
    top, bottom, left, right = top + pad_y, bottom + pad_y, left + pad_x, right + pad_x
    h, w = img.shape[:2]
cx = (left + right) / 2
cy = (top + bottom) / 2
x0 = int(round(min(max(cx - crop_w / 2, 0), w - crop_w)))
y0 = int(round(min(max(cy - crop_h * target_cy, 0), h - crop_h)))
crop = img[y0:y0 + crop_h, x0:x0 + crop_w]

# 4. 裁切后边缘仍是纯背景则把背景像素精确填成 #FAF9FE，避免各张之间有细微色差。
d = np.abs(crop - BG).max(axis=2)
crop[d < 3] = BG

out = Image.fromarray(crop.astype(np.uint8)).resize((out_w, out_h), Image.LANCZOS)
out.save(dst, 'WEBP', quality=86, method=6)

sub_top = (top - y0) / crop_h
sub_bottom = (bottom - y0) / crop_h
sub_left = (left - x0) / crop_w
sub_right = (right - x0) / crop_w
print(f'{dst}: 角落均色 {measured.round(1)}，主体 上{sub_top:.0%} 下{sub_bottom:.0%} 左{sub_left:.0%} 右{sub_right:.0%}')
