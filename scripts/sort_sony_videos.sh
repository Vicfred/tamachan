#!/usr/bin/env bash
# Sort MP4 files and Sony M01.xml sidecars in the current directory.
# Usage: bash sort_sony_videos.sh [--dry-run]
set -euo pipefail
shopt -s nullglob nocaseglob

dry=0
if [[ $# == 1 && $1 == --dry-run ]]; then
    dry=1
elif (( $# )); then
    echo "Usage: bash sort_sony_videos.sh [--dry-run]" >&2
    exit 2
fi
command -v ffprobe >/dev/null || { echo "Missing ffprobe" >&2; exit 1; }

# GNU mv -n can report success even when it skipped a file.
move_one() {
    mv -nT -- "$1" "$2" && [[ ! -e $1 && ! -L $1 ]]
}

n422=0 n420=0 skipped=0
skip_pair() {
    printf 'Skipped %s (%s)\n' "$video" "$1" >&2
    (( ++skipped ))
}

for video in ./*.mp4; do
    [[ -f $video && ! -L $video ]] || continue
    # Glob only the extension. Keep the actual filename for moves and rollback.
    stem=${video%.*}
    matches=( "${stem}M01."[xX][mM][lL] )
    case ${#matches[@]} in
        0) skip_pair "missing ${stem}M01.xml or ${stem}M01.XML"; continue ;;
        1) xml=${matches[0]} ;;
        *) skip_pair "multiple XML sidecars for $stem"; continue ;;
    esac
    if [[ ! -f $xml || -L $xml ]]; then
        skip_pair "unsafe $xml"
        continue
    fi
    if ! fmt=$(ffprobe -v error -select_streams V:0 -show_entries stream=pix_fmt \
        -of default=nw=1:nk=1 "$video"); then
        skip_pair "ffprobe failed"
        continue
    fi
    case "$fmt" in
        yuv422p*|yuvj422p) dir=libaom ;;
        yuv420p*|yuvj420p) dir=svt-av1 ;;
        *) skip_pair "unsupported pixel format $fmt"; continue ;;
    esac
    dst_video="$dir/${video##*/}"
    dst_xml="$dir/${xml##*/}"
    if [[ -L $dir || ( -e $dir && ! -d $dir ) ]]; then
        skip_pair "unsafe directory $dir"
        continue
    fi
    # An existing sidecar with different capitalisation also blocks the move.
    existing_xml=( "$dir/${stem##*/}M01."[xX][mM][lL] )
    if [[ -e $dst_video || -L $dst_video ]] || (( ${#existing_xml[@]} )); then
        skip_pair "existing destination in $dir"
        continue
    fi
    printf '%-14s %s + %s -> %s/\n' "$fmt" "$video" "$xml" "$dir"
    if (( ! dry )); then
        mkdir -p -- "$dir"
        move_one "$xml" "$dst_xml" || { skip_pair "XML move failed"; continue; }
        if ! move_one "$video" "$dst_video"; then
            move_one "$dst_xml" "$xml" || {
                echo "Could not restore $dst_xml. Check both directories." >&2
                exit 1
            }
            skip_pair "video move failed, XML restored"
            continue
        fi
    fi
    if [[ $dir == libaom ]]; then (( ++n422 )); else (( ++n420 )); fi
done
if (( dry )); then printf 'Dry run — '; fi
printf 'libaom %d pairs, svt-av1 %d pairs, skipped %d\n' "$n422" "$n420" "$skipped"
exit "$(( skipped > 0 ))"
