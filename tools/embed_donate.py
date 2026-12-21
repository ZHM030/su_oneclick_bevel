#!/usr/bin/env python3
"""把压缩后的收款码 PNG 以 data URI 内嵌进 settings.html。

用法：python tools/embed_donate.py [png 路径]（默认 tools/donate.png）
- HTML 自包含：不依赖相对路径、不依赖 Ruby 注入，浏览器预览与 HtmlDialog 都能直接显示。
- 可重复执行（替换 img#donate-qr 上已有的 src）。
"""
import base64
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
png_path = sys.argv[1] if len(sys.argv) > 1 else os.path.join(ROOT, 'tools', 'donate.png')
html_path = os.path.join(ROOT, 'su_oneclick_bevel', 'html', 'settings.html')

with open(png_path, 'rb') as f:
    png = f.read()
assert png[:8] == b'\x89PNG\r\n\x1a\n', 'not a PNG: ' + png_path
uri = 'data:image/png;base64,' + base64.b64encode(png).decode('ascii')

with open(html_path, 'r', encoding='utf-8', newline='') as f:
    html = f.read()

m = re.search(r'<img\b[^>]*\bid="donate-qr"[^>]*>', html)
assert m, 'img#donate-qr not found in settings.html'
tag = m.group(0)
new_tag, n = re.subn(r'\bsrc="[^"]*"', lambda _m: 'src="' + uri + '"', tag)
assert n == 1, 'src attribute not found on img#donate-qr'
html = html[:m.start()] + new_tag + html[m.end():]

with open(html_path, 'w', encoding='utf-8', newline='') as f:
    f.write(html)
print('embedded %s (%d bytes) -> data URI %d chars; settings.html now %d bytes'
      % (os.path.basename(png_path), len(png), len(uri), os.path.getsize(html_path)))
