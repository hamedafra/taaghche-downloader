#!/usr/bin/env python3
"""Turn a Kindle framebuffer dump into a PNG.

    screenshot.py <fb.raw> <stride> <x_off> <panel_w> <panel_h> <out.png>

The Kindle's framebuffer is a **virtual** buffer, not the panel: on an Oasis 9th
gen it is 1280×3584 at 8 bpp while the panel is 1264×1680, centred in the stride
at x = (1280 − 1264) / 2 = 8.  So the crop is the panel and nothing else — no
bounding-box hunting, no guessing the background.  Every number comes from the
device's own sysfs, so nothing here is specific to one model.

Two things that look like they need detecting and do not:

  * the rows below the panel are zeroed, which is why the search must stop at
    `panel_h` and not run to the end of the buffer;
  * the first row of the panel is black at both ends on this device, which makes
    any "find the content" scheme include it and report the whole stride.

8 bpp grayscale only: one byte per pixel.  A real PNG, written with `zlib` — no
ImageMagick, no Pillow, nothing to install.
"""

import struct
import sys
import zlib


def chunk(tag, data):
    return (struct.pack(">I", len(data)) + tag + data
            + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF))


def main():
    a = sys.argv[1:]
    if len(a) < 6:
        sys.exit(__doc__)
    src = a[0]
    stride, x_off, panel_w, panel_h = (int(v) for v in a[1:5])
    dst = a[5]

    raw = open(src, "rb").read()
    if len(raw) < (panel_h) * stride + x_off + panel_w:
        sys.exit(f"the dump is {len(raw)} bytes — too small for {panel_w}×{panel_h}")

    rows = bytearray()
    for y in range(panel_h):
        at = y * stride + x_off
        rows.append(0)                              # filter type: none
        rows += raw[at:at + panel_w]

    png = (b"\x89PNG\r\n\x1a\n"
           + chunk(b"IHDR", struct.pack(">IIBBBBB", panel_w, panel_h, 8, 0, 0, 0, 0))
           + chunk(b"IDAT", zlib.compress(bytes(rows), 6))
           + chunk(b"IEND", b""))
    open(dst, "wb").write(png)
    print(f"{panel_w}×{panel_h} from a {stride}-wide buffer at x {x_off} → {dst} "
          f"({len(png)} bytes)")


if __name__ == "__main__":
    main()