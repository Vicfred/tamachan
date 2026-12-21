#!/usr/bin/env bash
set -euo pipefail

shopt -s nullglob nocaseglob

for file in ./*.mp4; do
  [[ -f "$file" ]] || continue

  ffprobe -v error \
    -show_entries format=duration \
    -of default=noprint_wrappers=1:nokey=1 \
    "$file"
done | awk '
  {
    total += $1
    count++
  }
  END {
    hours = int(total / 3600)
    minutes = int(total / 60) % 60
    seconds = int(total) % 60

    printf "Files: %d\n", count
    printf "Total: %02d:%02d:%02d\n",
      hours, minutes, seconds
    printf "Total hours: %.2f\n", total / 3600
  }
'

