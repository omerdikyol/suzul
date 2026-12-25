#!/bin/zsh
# Builds the app and runs every self-check that needs no capture card, network or window. Exit 0 = all passed.
# Left out: check-tiles.sh (needs footage), check-update (asks GitHub), Suzul --selftest (opens a window),
# check-hdr (does not compile: it still tests the HDR path from before SUZ-1, see SUZ-7).
cd "$(dirname "$0")/.."
OUT="$(mktemp -d)"; trap 'rm -rf "$OUT"' EXIT

check() {   # name, source file under test (or -), swiftc flags, arguments
  local src=(); [ "$2" = - ] || src=("Sources/Suzul/$2.swift")
  if swiftc ${=3} $src "scripts/check-$1/main.swift" -o "$OUT/$1" >"$OUT/$1.log" 2>&1 && "$OUT/$1" ${=4} >>"$OUT/$1.log" 2>&1
  then echo "ok    $1"; else echo "FAIL  $1"; tail -20 "$OUT/$1.log"; touch "$OUT/failed"; fi
}

swift build || touch "$OUT/failed"
check audio-clicks -              -O --selftest &
check audio-sync   AudioSync      "" "" &
check pace         FramePace      "" "" &
wait
check repeats      RepeatDetector "" "" &
check usb          UsbLink        "" "" &
check volume       OutputVolume   "" "" &
check still        StillGuard     -O "" &
wait
[ ! -e "$OUT/failed" ]
