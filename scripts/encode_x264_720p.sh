#!/usr/bin/env bash
# Make sharing copies of lowercase .mp4 files in the current directory.
# Filenames and visible content remain. No source tags, chapters or reports.
set -euo pipefail
shopt -s nullglob

crf=24
preset=slow
audio_bitrate=128k
output_dir=compressed_x264_720p/share
profile=main
timing=(-fps_mode passthrough -enc_time_base:v demux)
limits=()

case "$*" in
  ''|--share) ;;
  --share-lite)
    # Older players get Baseline video at a constant rate up to 30 fps.
    output_dir=compressed_x264_720p/share-lite
    profile=baseline
    timing=(-fps_mode cfr -enc_time_base:v filter)
    limits=(-level:v 3.1 -refs:v 3 -maxrate:v 4M -bufsize:v 8M)
    ;;
  *) printf 'Usage: %s [--share | --share-lite]\n' "$0" >&2; exit 2 ;;
esac

# Fit 1280×720 or 720×1280 with square pixels and even dimensions.
scale="scale=w='2*round(min(if(gte(dar,1),1280,720),if(gte(dar,1),720,1280)*dar)/2)'"
scale+=":h='2*round(min(if(gte(dar,1),720,1280),if(gte(dar,1),1280,720)/dar)/2)'"
scale+=":flags=lanczos,setsar=1"

mkdir -p -- "$output_dir"
tmp=$(mktemp -d "$output_dir/.encode.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

for src in ./*.mp4; do
  [[ -f $src ]] || continue
  dst="$output_dir/${src#./}"
  if [[ -e $dst || -L $dst ]]; then
    printf 'Skipping existing file: %s\n' "$dst"
    continue
  fi

  # Two-second GOP. In lite mode halve 50/60 fps to 25/30 and
  # preserve fractional rates such as 60000/1001 → 30000/1001.
  rate=$(ffprobe -v error -select_streams V:0 -show_entries stream=avg_frame_rate \
    -of default=nw=1:nk=1 "$src")
  if ! timing_info=$(LC_ALL=C awk -F/ -v profile="$profile" '
    $1 > 0 && $2 > 0 {
      n=$1; d=$2
      if (profile=="baseline") {
        while (n/d >= 48) d*=2
        if (n/d > 30) { n=30; d=1 }
      }
      g=int(2*n/d+0.5)
      printf "%.0f/%.0f %d", n,d,(g<1 ? 1 : g)
      exit
    }
    { exit 1 }
  ' <<< "$rate"); then
    printf 'Invalid frame rate in %s\n' "$src" >&2
    exit 1
  fi
  read -r fps gop <<< "$timing_info"
  filter=$scale
  if [[ $profile == baseline ]]; then filter="fps=$fps,$scale"; fi

  # Only picture and audio. Drop H.264 SEI, including x264's settings string.
  printf 'Encoding %s → %s\n' "$src" "$dst"
  ffmpeg -hide_banner -loglevel error -stats -nostdin -n -i "$src" \
    -map 0:V:0 -map '0:a?' -map_metadata -1 -map_metadata:s -1 -map_chapters -1 \
    -c:v libx264 -crf "$crf" -preset "$preset" -g "$gop" -profile:v "$profile" \
    "${limits[@]}" -vf "$filter" -pix_fmt yuv420p "${timing[@]}" \
    -bsf:v filter_units=remove_types=6 \
    -c:a aac -profile:a aac_low -b:a "$audio_bitrate" -ac 2 -ar 48000 \
    -fflags +bitexact -flags:a +bitexact -max_interleave_delta 0 -movflags +faststart \
    "$tmp/video.mp4"
  mv -n -- "$tmp/video.mp4" "$dst"
  if [[ -e $tmp/video.mp4 ]]; then rm -- "$tmp/video.mp4"; fi
done
