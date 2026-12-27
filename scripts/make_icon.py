#!/usr/bin/env python3
"""生成 App 图标 PNG(纯标准库,CI 里不用装 Pillow)。
深色底 + 青色圆环 + 白色声波条,和手动优化版 IPA 的图标一致。
用法: python3 scripts/make_icon.py <LosslessPlayer.app 目录>
"""
import struct, sys, zlib, math, pathlib

BG = (11, 22, 38)
DISC = (16, 34, 52)
RING = (45, 212, 191)
INNER = (38, 70, 96)
CENTER = (20, 184, 166)
BAR = (240, 253, 250)

def pixel(x, y, s):
    # 以 1024 设计坐标计算,再映射到实际尺寸
    dx = x / s * 1024 - 512
    dy = y / s * 1024 - 512
    r = math.hypot(dx, dy)
    color = BG
    if r <= 340:
        color = DISC
    if 326 <= r <= 340:
        color = RING
    if 247 <= r <= 253:
        color = INNER
    if r <= 100:
        color = CENTER
    # 声波条:7 根,居中
    heights = [80, 150, 240, 340, 240, 150, 80]
    bw, gap = 36, 28
    total = len(heights) * bw + (len(heights) - 1) * gap
    px = dx + total / 2
    if 0 <= px < total:
        i = int(px // (bw + gap))
        local = px - i * (bw + gap)
        if local < bw and abs(dy) <= heights[i] / 2:
            # 圆角端头
            if abs(dy) > heights[i] / 2 - bw / 2:
                cy = (heights[i] / 2 - bw / 2) * (1 if dy > 0 else -1)
                if math.hypot(local - bw / 2, dy - cy) > bw / 2:
                    return color
            color = BAR
    return color

def write_png(path, size):
    # 4x 超采样后盒式降采样,边缘抗锯齿
    ss = 4
    big = [[pixel(x, y, size * ss) for x in range(size * ss)]
           for y in range(size * ss)]
    raw = b""
    for y in range(size):
        row = b""
        for x in range(size):
            r = g = b = 0
            for dy in range(ss):
                for dx in range(ss):
                    pr, pg, pb = big[y * ss + dy][x * ss + dx]
                    r += pr; g += pg; b += pb
            n = ss * ss
            row += bytes((r // n, g // n, b // n))
        raw += b"\x00" + row
    def chunk(tag, data):
        c = struct.pack(">I", len(data)) + tag + data
        return c + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
    png = (b"\x89PNG\r\n\x1a\n"
           + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0))
           + chunk(b"IDAT", zlib.compress(raw, 9))
           + chunk(b"IEND", b""))
    pathlib.Path(path).write_bytes(png)
    print(path, size, len(png))

if __name__ == "__main__":
    app = pathlib.Path(sys.argv[1])
    for name, size in [("AppIcon60x60@2x.png", 120), ("AppIcon60x60@3x.png", 180),
                       ("AppIcon76x76@2x.png", 152), ("AppIcon83.5x83.5@2x.png", 167)]:
        write_png(app / name, size)
