#!/usr/bin/env python3
"""生成 FlowLight 的 AppIcon.iconset（P5 打包用）。
深色圆角底 + 青色流光条：不依赖外部素材，纯 PIL 画。"""
import os
import sys
from PIL import Image, ImageDraw, ImageFilter

OUT = sys.argv[1] if len(sys.argv) > 1 else "/tmp/FlowLight.iconset"
os.makedirs(OUT, exist_ok=True)
S = 1024

img = Image.new("RGBA", (S, S), (0, 0, 0, 0))
d = ImageDraw.Draw(img)

# 圆角底（macOS 图标留边距）
pad = 64
radius = 180
d.rounded_rectangle([pad, pad, S - pad, S - pad], radius=radius, fill=(12, 18, 32, 255))

# 竖向渐变（用半透明叠加模拟）
grad = Image.new("RGBA", (S, S), (0, 0, 0, 0))
gd = ImageDraw.Draw(grad)
for y in range(pad, S - pad):
    t = (y - pad) / float(S - 2 * pad)
    c = (int(18 + 22 * t), int(32 + 60 * t), int(56 + 96 * t), 255)
    gd.line([(pad, y), (S - pad, y)], fill=c)
mask = Image.new("L", (S, S), 0)
ImageDraw.Draw(mask).rounded_rectangle([pad, pad, S - pad, S - pad], radius=radius, fill=255)
img.paste(grad, (0, 0), mask)

# 三条「流光」条（越往上越快 → 越亮）
d = ImageDraw.Draw(img)
streaks = [(300, 380, 220, (60, 200, 255, 235)),
           (300, 500, 380, (120, 225, 255, 220)),
           (300, 620, 500, (235, 250, 255, 235))]
for x, y, w, col in streaks:
    d.rounded_rectangle([x, y, x + w, y + 70], radius=35, fill=col)
# 光晕
glow = img.filter(ImageFilter.GaussianBlur(26))
img = Image.blend(img, glow, 0.35)
d = ImageDraw.Draw(img)
for x, y, w, col in streaks:
    d.rounded_rectangle([x, y, x + w, y + 70], radius=35, fill=col)
# 前景圆点（「帧」）
d.ellipse([690, 360, 790, 460], fill=(255, 255, 255, 255))

sizes = [(16, "16x16"), (32, "16x16@2x"), (32, "32x32"), (64, "32x32@2x"),
         (128, "128x128"), (256, "128x128@2x"), (256, "256x256"),
         (512, "256x256@2x"), (512, "512x512"), (1024, "512x512@2x")]
for px, name in sizes:
    img.resize((px, px), Image.LANCZOS).save(os.path.join(OUT, f"icon_{name}.png"))
print("iconset →", OUT)
