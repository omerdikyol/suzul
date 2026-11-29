#!/bin/zsh
# Checks tiled 1080p frame generation on real footage from the capture card.
#   scripts/check-tiles.sh            record 15 s from the card (keep the game moving), then check it
#   scripts/check-tiles.sh clip.mov   check an existing 1080p60 recording
# For each three real frames r0 r1 r2 it generates the middle from r0 and r2 and compares it with r1, for tiled
# 1080p and for 720p scaled back up. It also scores the error right at the tile seams against the error 24-40 px
# away (1.0 = the seam adds nothing; the 720p run has no seams and is the control). Crops of one generated frame
# are written as tiled.png, small.png and truth.png. Quit MacFrameGen first so the card is free.
set -e
cd "$(dirname "$0")/.."
OUT="${TMPDIR:-/tmp}/macframegen-check-tiles"; mkdir -p "$OUT"
CLIP="$1"
if [ -z "$CLIP" ]; then
  CLIP="$OUT/card.mov"
  echo "recording 15 s from the card into $CLIP: move the camera or drive now"
  ffmpeg -hide_banner -loglevel error -y -f avfoundation -framerate 60 -video_size 1920x1080 -pixel_format nv12 \
    -i "USB3.0 Video:none" -t 15 -c:v prores_ks -profile:v 3 "$CLIP"
fi
swiftc -O Sources/MacFrameGen/FrameGenerator.swift Sources/MacFrameGen/RepeatDetector.swift scripts/check-tiles/main.swift -o "$OUT/check-tiles"
"$OUT/check-tiles" "$CLIP" "$OUT" 2>&1 | grep -v -E 'compile flags|^ *"|SpatialSplit|^ *\)$'
echo "crops: $OUT/tiled.png $OUT/small.png $OUT/truth.png"
