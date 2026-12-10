#!/bin/sh
# A screenshot of the Kindle, read out of its framebuffer.
#
#   ./screenshot.sh                  kindle-screenshot.png
#   ./screenshot.sh list.png
#
# Two SSH calls: one for the geometry, one `dd` for the pixels.  `/dev/fb0` is a
# **virtual** buffer, not the panel — 1280×3584 at 8 bpp on an Oasis 9th gen,
# with a 1264×1680 panel centred in it at x = 8 — so the geometry is read from
# sysfs every time and nothing here is model-specific.
#
# KOReader does not have to know, and nothing on the device is written.  E-ink
# holds its image, so there is no tearing to worry about.
set -eu
cd "$(dirname "$0")"
HOST="${TQ_KINDLE_HOST:-192.168.0.151}"
PORT="${TQ_KINDLE_PORT:-2222}"
OUT="${1:-kindle-screenshot.png}"
RAW="$(mktemp -t tq_fb)"
SSH="ssh -p $PORT -o StrictHostKeyChecking=no -o ConnectTimeout=10 root@$HOST"

# stride, virtual height, panel WxH — in one round trip
read -r STRIDE VHEIGHT MODE <<EOF
$($SSH 'printf "%s %s %s\n" \
    "$(cat /sys/class/graphics/fb0/stride)" \
    "$(cat /sys/class/graphics/fb0/virtual_size | tr "," " " | cut -d" " -f2)" \
    "$(head -1 /sys/class/graphics/fb0/modes)"')
EOF

# `U:1264x1680p-0`
REST=${MODE#*:}
PANEL_W=${REST%%x*}
PANEL_H=${REST#*x}; PANEL_H=${PANEL_H%%[!0-9]*}
X_OFF=$(( (STRIDE - PANEL_W) / 2 ))
BPP=$($SSH 'cat /sys/class/graphics/fb0/bits_per_pixel')

$SSH "dd if=/dev/fb0 bs=$STRIDE count=$VHEIGHT 2>/dev/null" > "$RAW"
python3 screenshot.py "$RAW" "$STRIDE" "$X_OFF" "$PANEL_W" "$PANEL_H" "$OUT"
rm -f "$RAW"

[ "$BPP" = "8" ] || echo "note: ${BPP} bpp — only 8 bpp grayscale is decoded" >&2