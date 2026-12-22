#!/usr/bin/env bash

set -euo pipefail

shopt -s nullglob

for video in *.MP4; do
  stem="${video%.*}"
  xml="${stem}M01.XML"

  if [[ ! -f "$xml" ]]; then
    echo "No XML found for: $video"
    continue
  fi

  creation_date=$(
    sed -n \
      's/.*<CreationDate value="\([^"]*\)".*/\1/p' \
      "$xml"
  )

  if [[ -z "$creation_date" ]]; then
    echo "No CreationDate found in: $xml"
    continue
  fi

  timestamp=$(
    date -d "$creation_date" '+%Y_%m_%d__%H_%M_%S'
  )

  base="$timestamp"
  counter=0

  while [[ -e "${base}.mp4" ||
           -e "${base}M01.xml" ||
           -e "${base}M01.XML" ]]; do
    counter=$((counter + 1))
    base="${timestamp}-${counter}"
  done

  new_video="${base}.mp4"
  new_xml="${base}M01.xml"

  echo "$video -> $new_video"
  echo "$xml   -> $new_xml"

  mv -- "$video" "$new_video"
  mv -- "$xml" "$new_xml"
done
