#!/bin/sh
# Summarise MP4 and MKV videos in the current directory.
export LC_ALL=C

for tool in ffprobe awk; do
    command -v "$tool" >/dev/null 2>&1 || {
        printf 'Missing command: %s\n' "$tool" >&2
        exit 1
    }
done

for file in ./*; do
    case "$file" in
        *.mp4|*.MP4|*.mkv) ;;
        *) continue ;;
    esac
    [ -f "$file" ] && [ ! -L "$file" ] || continue

    info=$(ffprobe -v error -select_streams V:0 \
        -show_entries stream=width,height,pix_fmt,avg_frame_rate \
        -of csv=p=0 "$file" 2>/dev/null) || continue
    [ -n "$info" ] || continue

    IFS=, read -r width height fmt rate rest <<EOF_INFO
$info
EOF_INFO
    fps=$(awk -v rate="$rate" 'BEGIN {
        split(rate, r, "/")
        if (r[2] + 0 > 0) printf "%.3f", r[1] / r[2]
        else printf "N/A"
    }')
    printf '%-16s %-14s %7s fps   %s\n' \
        "$fmt" "${width}x${height}" "$fps" "${file#./}"
done

