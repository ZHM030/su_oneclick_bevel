# -*- coding: utf-8 -*-
"""生成 SketchUp 工具栏图标（纯标准库，无第三方依赖）。

输出 24px（small）与 32px（large）两种尺寸：
  chamfer_*.png  倒角：方块被 45° 斜面切掉一个角
  fillet_*.png   圆角：方块的一个角被圆弧代替
  settings_*.png 设置：三条滑块

用 4x4 超采样做抗锯齿，SDF 判定形状，zlib 手写 PNG。
运行：python tools/make_icons.py
"""
import math
import os
import struct
import zlib

BG = (62, 90, 118)        # 石板蓝底
BG_DARK = (48, 72, 96)    # 底部暗调
BLOCK = (255, 255, 255)   # 实体块
ACCENT = (242, 160, 61)   # 倒角 / 圆弧高亮
SHADOW = (30, 48, 66)

SS = 4                    # 每像素超采样边长
HALF = 0.62               # 方块半边长（归一化坐标 -1..1）
CUT = 0.46                # 倒角切去量
R = 0.46                  # 圆角半径


def rounded_rect(x, y, r=0.22):
    ax, ay = abs(x), abs(y)
    if ax > 1.0 or ay > 1.0:
        return False
    if ax <= 1.0 - r or ay <= 1.0 - r:
        return True
    return (ax - (1.0 - r)) ** 2 + (ay - (1.0 - r)) ** 2 <= r * r


def block_chamfer(x, y):
    if abs(x) > HALF or abs(y) > HALF:
        return False
    limit = HALF + (HALF - CUT)
    return x + y <= limit


def chamfer_line_dist(x, y):
    limit = HALF + (HALF - CUT)
    return abs(x + y - limit) / math.sqrt(2.0)


def block_fillet(x, y):
    if abs(x) > HALF or abs(y) > HALF:
        return False
    cx = HALF - R
    cy = HALF - R
    if x > cx and y > cy:
        return (x - cx) ** 2 + (y - cy) ** 2 <= R * R
    return True


def fillet_arc_dist(x, y):
    cx = HALF - R
    cy = HALF - R
    if x < cx or y < cy:
        return 9.0
    d = math.sqrt((x - cx) ** 2 + (y - cy) ** 2)
    return abs(d - R)


def draw_chamfer(x, y):
    if block_chamfer(x, y):
        if chamfer_line_dist(x, y) < 0.075:
            return ACCENT
        return BLOCK
    return None


def draw_fillet(x, y):
    if block_fillet(x, y):
        if fillet_arc_dist(x, y) < 0.075:
            return ACCENT
        return BLOCK
    return None


def draw_settings(x, y):
    """三条滑轨 + 滑块"""
    tracks = [(-0.46, 0.34), (0.0, -0.28), (0.46, 0.05)]
    for ty, knob in tracks:
        if abs(y - ty) < 0.075 and abs(x) < 0.86:
            if abs(x - knob) < 0.17 and abs(y - ty) < 0.20:
                return ACCENT
            return BLOCK
    return None


def seg_dist(x, y, x1, y1, x2, y2):
    dx = x2 - x1
    dy = y2 - y1
    length2 = dx * dx + dy * dy
    if length2 <= 1e-9:
        return math.hypot(x - x1, y - y1)
    t = ((x - x1) * dx + (y - y1) * dy) / length2
    t = 0.0 if t < 0.0 else (1.0 if t > 1.0 else t)
    return math.hypot(x - (x1 + dx * t), y - (y1 + dy * t))


def draw_inspect(x, y):
    """实体体检：白色方块上的对勾（✅ 验证通过）"""
    if abs(x) <= 0.58 and abs(y) <= 0.58:
        d = min(seg_dist(x, y, -0.32, 0.02, -0.10, -0.22),
                seg_dist(x, y, -0.10, -0.22, 0.32, 0.24))
        if d < 0.105:
            return ACCENT
        return BLOCK
    return None


def star_dist(x, y, cx, cy, radius):
    """四角星（星形线）的内部距离判定，返回 (是否在内, 边缘距离近似)"""
    ax = abs(x - cx)
    ay = abs(y - cy)
    s = math.sqrt(ax) + math.sqrt(ay)
    edge = math.sqrt(radius) - s
    return edge


def draw_clean(x, y):
    """模型清理：星芒（一大两小）"""
    if star_dist(x, y, -0.16, -0.12, 0.62) > 0.0:
        return ACCENT
    if star_dist(x, y, 0.44, 0.46, 0.30) > 0.0:
        return BLOCK
    if star_dist(x, y, 0.36, -0.46, 0.24) > 0.0:
        return BLOCK
    return None


def shade(base, factor):
    return tuple(min(255, max(0, int(c * factor))) for c in base)


def render(draw, size):
    pixels = bytearray(size * size * 3)
    inv = 1.0 / size
    for py in range(size):
        for px in range(size):
            acc_r = acc_g = acc_b = 0.0
            covered = 0.0
            for sy in range(SS):
                for sx in range(SS):
                    x = ((px + (sx + 0.5) / SS) * inv) * 2.0 - 1.0
                    y = 1.0 - ((py + (sy + 0.5) / SS) * inv) * 2.0
                    if not rounded_rect(x, y):
                        continue
                    color = draw(x, y)
                    if color is None:
                        # 底：竖直渐变
                        t = (y + 1.0) * 0.5
                        color = tuple(
                            int(BG[i] + (BG_DARK[i] - BG[i]) * (1.0 - t))
                            for i in range(3)
                        )
                        # 方块外缘投影
                        if 0.60 < abs(x) < 0.66 and abs(y) < 0.66:
                            color = shade(color, 0.92)
                    acc_r += color[0]
                    acc_g += color[1]
                    acc_b += color[2]
                    covered += 1.0
            idx = (py * size + px) * 3
            if covered > 0.0:
                pixels[idx] = int(acc_r / covered)
                pixels[idx + 1] = int(acc_g / covered)
                pixels[idx + 2] = int(acc_b / covered)
            else:
                pixels[idx] = BG_DARK[0]
                pixels[idx + 1] = BG_DARK[1]
                pixels[idx + 2] = BG_DARK[2]
    return bytes(pixels)


def write_png(path, size, rgb):
    raw = b''.join(b'\x00' + rgb[y * size * 3:(y + 1) * size * 3] for y in range(size))

    def chunk(tag, data):
        return (struct.pack('>I', len(data)) + tag + data +
                struct.pack('>I', zlib.crc32(tag + data) & 0xffffffff))

    png = (b'\x89PNG\r\n\x1a\n' +
           chunk(b'IHDR', struct.pack('>IIBBBBB', size, size, 8, 2, 0, 0, 0)) +
           chunk(b'IDAT', zlib.compress(raw, 9)) +
           chunk(b'IEND', b''))
    with open(path, 'wb') as handle:
        handle.write(png)
    return len(png)


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    out = os.path.join(os.path.dirname(here), 'su_oneclick_bevel', 'icons')
    if not os.path.isdir(out):
        os.makedirs(out)
    jobs = [
        ('chamfer', draw_chamfer),
        ('fillet', draw_fillet),
        ('settings', draw_settings),
        ('inspect', draw_inspect),
        ('clean', draw_clean),
    ]
    for name, draw in jobs:
        for size, tag in ((24, 'small'), (32, 'large')):
            path = os.path.join(out, '%s_%s.png' % (name, tag))
            written = write_png(path, size, render(draw, size))
            print('  %-28s %dpx %5d bytes' % (os.path.basename(path), size, written))


if __name__ == '__main__':
    print('生成图标：')
    main()
