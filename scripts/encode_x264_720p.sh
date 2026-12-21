#!/usr/bin/env bash
# encode_x264_720p.sh  •  H.264 / AVC with AAC-LC in MP4
#
# Run in the recordings directory. Each lowercase .mp4 file produces
# a video and a plain-text metadata report under compressed_x264_720p/.
# Originals and existing encodes stay untouched. Missing reports are rebuilt.
# Default MP4s retain GPS and serial numbers when available.
# --share writes a fresh encode under compressed_x264_720p/share/ without
# copying source tags, chapters or timestamps. Filenames and content remain.
# --reports-only supplements local reports without encoding any videos.
# --share-lite writes a separate share-lite/ copy for older decoders.
# All modes keep the detailed reports in the parent output directory.
# Sony RTMD needs Python 3 and sony_rtmd.py beside this script or in your
# home directory. Set SONY_RTMD to override the path.
#
# Requires Bash, GNU coreutils, awk, FFmpeg, FFprobe and ExifTool.
set -euo pipefail
IFS=$'\n\t'
shopt -s nullglob

script_start=$SECONDS
printf 'Video directory: %s\n' "$PWD"

# ── Video ───────────────────────────────────────────────────────────────────

# Lower CRF generally improves fidelity and increases file size.
# Compare values within one encoder. A slower setting spends more time
# searching for efficient ways to encode the same source.
#
# The keyframe interval is measured in frames. A two-second target gives
# 48 frames at 24 fps, 60 at 30 fps, 120 at 60 fps and 240 at 120 fps.
# A variable frame rate makes the elapsed interval approximate.
video_codec="libx264"
crf=24
preset="slow"
gop_seconds=2

# Common presets in order of increasing encoding effort
# fast, medium, slow, slower, veryslow

# The Main profile uses 8-bit 4:2:0. Let x264 choose the level.
video_profile="main"

# ── Pixel format and resolution ─────────────────────────────────────────────

# Planar YUV formats. The suffix le means little-endian storage.
#
# Chroma   8 bits       10 bits         12 bits
# 4:2:0    yuv420p      yuv420p10le     yuv420p12le
# 4:2:2    yuv422p      yuv422p10le     yuv422p12le
# 4:4:4    yuv444p      yuv444p10le     yuv444p12le
#
# 4:2:0 halves both chroma dimensions. 4:2:2 halves only the width.
# 4:4:4 retains both dimensions. Reducing chroma resolution discards
# colour detail. Upsampling cannot recover it.
#
# 8, 10 and 12 bits provide 256, 1024 and 4096 levels per component.
# Higher precision can reduce banding. Reducing bit depth may introduce
# quantisation artefacts. Changing bit depth does not tone-map HDR.
#
# Typical encoder support. Confirm against the installed build and profile
# with ffmpeg -hide_banner -h encoder=NAME.
#
# Encoder      4:2:0 bits      4:2:2 bits      4:4:4 bits
# libx264      8, 10           8, 10           8, 10
# libx265      8, 10, 12       8, 10, 12       8, 10, 12
# libaom-av1   8, 10, 12       8, 10, 12       8, 10, 12
# libsvtav1    8, 10           —               —
#
# 8-bit 4:2:0 offers broad playback support. 10-bit 4:2:2 preserves the
# chroma resolution and bit depth of camera footage recorded in that format.
pixel_format="yuv420p"

# Fit landscape footage within 1280×720 and portrait within 720×1280.
# Use display aspect ratio, even dimensions, square pixels and Lanczos.
# Smaller sources may be upscaled. A 4:3 source becomes 960×720.
video_filter="scale=w='2*round(min(if(gte(dar,1),1280,720),if(gte(dar,1),720,1280)*dar)/2)'"
video_filter+=":h='2*round(min(if(gte(dar,1),720,1280),if(gte(dar,1),1280,720)/dar)/2)'"
video_filter+=":flags=lanczos,setsar=1"

# ── Audio and output ────────────────────────────────────────────────────────

# Target bitrate per audio track. Every available audio track is encoded.
# No audio track is added to silent footage.
#
# Stereo bitrate guide
#    64–96 kbps    speech and compact recordings
#  112–160 kbps    general listening
#  192–256 kbps    music and detailed recordings
#  288–320 kbps    higher bitrate with diminishing returns
#
# AAC-LC converts each track to stereo at 48 kHz.
audio_codec="aac"
audio_bitrate="128k"
audio_opts=(-profile:a aac_low -ac 2 -ar 48000)

# Fast start places the MP4 index before the media data.
container_opts=(-movflags +faststart)
output_dir="compressed_x264_720p"

reports_only=0
share=0
lite=0
video_dir="$output_dir"
case "$*" in
  --reports-only) reports_only=1 ;;
  --share) share=1; video_dir="$output_dir/share" ;;
  --share-lite)
    share=1
    lite=1
    video_dir="$output_dir/share-lite"
    video_profile="baseline"
    ;;
  '') ;;
  *) echo "Usage: $0 [--reports-only | --share | --share-lite]" >&2; exit 2 ;;
esac

# ── Preflight and temporary files ───────────────────────────────────────────

for tool in ffmpeg ffprobe exiftool; do
  if ! command -v "$tool" >/dev/null; then
    printf 'ERROR: %s is required.\n' "$tool" >&2
    exit 1
  fi
done

encoders=$(ffmpeg -hide_banner -encoders)
for encoder in "$video_codec" "$audio_codec"; do
  if ! awk -v name="$encoder" '$2 == name { found=1 } END { exit !found }' \
      <<< "$encoders"; then
    printf 'ERROR: FFmpeg does not support %s.\n' "$encoder" >&2
    exit 1
  fi
done

mkdir -p -- "$video_dir"

# Use a private working directory on the output filesystem. Rename each
# finished file atomically, and clean up any partial work on exit.
work_dir=""
cleanup() {
  if [[ -n $work_dir ]]; then
    rm -rf -- "$work_dir"
    work_dir=""
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Use the existing sony_rtmd.py CLI. Read sample timestamps directly from
# the source. The CSV is private until the report is ready to publish.
script_dir=$(dirname -- "$(realpath -- "${BASH_SOURCE[0]}")")
helper=${SONY_RTMD:-"$script_dir/sony_rtmd.py"}
if [[ ! -f $helper && -z ${SONY_RTMD:-} ]]; then helper="$HOME/sony_rtmd.py"; fi
marker='[SonyRTMD] End lens samples v1'

prepare_lens() {
  local source=$1 streams
  lens_tags="$work_dir/lens.tags"
  : > "$lens_tags"
  streams=$(ffprobe -v error -select_streams d -show_entries stream=codec_tag_string \
    -of default=nw=1:nk=1 "$source")
  grep -Fqx rtmd <<< "$streams" || return 0
  if [[ ! -r $helper ]]; then
    echo "Missing sony_rtmd.py. Set SONY_RTMD to its path." >&2
    exit 1
  fi
  if ! python3 "$helper" --csv "$source" > "$work_dir/lens.csv"; then
    printf 'WARNING: No usable RTMD summary for %s. Keeping ExifTool metadata.\n' "$source" >&2
    return 0
  fi
  # Static tags refer strictly to sample zero. Extrema ignore absent
  # readings. Never replace a missing first or last sample with a neighbour.
  LC_ALL=C awk -F, '
    NR==1 {
      if ($0!="sample,pts_seconds,actual_mm,equivalent_mm,focus_m") exit 1
      key[3]="FOCAL_LENGTH"; key[4]="FOCAL_LENGTH_IN_35MM_FORMAT"; key[5]="FOCUS_DISTANCE"
      next
    }
    {
      for (i=3;i<=5;i++) {
        last[i]=$i
        if ($i=="") continue
        if ($i !~ /^[0-9]+([.][0-9]+)?$/) exit 1
        if (NR==2) print key[i] "=" $i
        if (!count[i] || $i+0 < lo[i]+0) lo[i]=$i
        if (!count[i] || $i+0 > hi[i]+0) hi[i]=$i
        count[i]++
      }
    }
    END {
      if (!count[3]) exit 1
      print "RTMD_SAMPLE_COUNT=" NR-1
      for (i=3;i<=5;i++) if (count[i]) {
        print key[i] "_VALID_COUNT=" count[i]
        print key[i] "_MIN=" lo[i]
        print key[i] "_MAX=" hi[i]
        if (last[i]!="") print key[i] "_END=" last[i]
      }
    }' "$work_dir/lens.csv" > "$lens_tags"
}

save_report() {
  local source=$1 report=$2 tmp="$work_dir/report.txt"
  if [[ -s $report ]]; then
    [[ -s $lens_tags ]] || return 0
    grep -Fxq "$marker" "$report" && return 0
    cp -p -- "$report" "$tmp"
  else
    exiftool -api LargeFileSupport=1 -ee -G1 -a -s "$source" > "$tmp"
  fi
  if [[ -s $lens_tags ]]; then
    {
      printf '\n[SonyRTMD] Lens summary (focal lengths in mm, focus distance in m)\n'
      cat "$lens_tags"
      printf '\n[SonyRTMD] Lens samples v1\n'
      cat "$work_dir/lens.csv"
      printf '%s\n' "$marker"
    } >> "$tmp"
  fi
  mv -- "$tmp" "$report"
  printf 'Metadata saved: %s\n' "$report"
}

print_elapsed() {
  local label=$1 seconds=$2
  printf '%s: %02d:%02d:%02d (HH:MM:SS)\n' "$label" \
    "$((seconds / 3600))" "$((seconds / 60 % 60))" "$((seconds % 60))"
}

# ── Recording time and time zone ────────────────────────────────────────────

# Read the MP4 movie header first. Some cameras date only the video track.
probe_creation_time() {
  local stamp
  stamp=$(ffprobe -v error -show_entries format_tags=creation_time \
    -of default=nw=1:nk=1 "$1") || return 1
  if [[ -z $stamp ]]; then
    stamp=$(ffprobe -v error -select_streams v:0 \
      -show_entries stream_tags=creation_time -of default=nw=1:nk=1 "$1") || return 1
  fi
  printf '%s' "$stamp"
}

# Sony also stores the local recording date in a neighbouring XML file.
# Accept only the matching clip name and the camera's creation date field.
camera_dates() {
  local source=$1 base=${1%.mp4} sidecar
  exiftool -api LargeFileSupport=1 -n -a -s3 \
    -XML:CreationDateValue -Keys:CreationDate -UserData:DateTimeOriginal \
    -SubSecDateTimeOriginal -XMP-exif:DateTimeOriginal -Keys:DateTimeOriginal \
    -ItemList:ContentCreateDate -XMP-xmp:CreateDate -Keys:CreationTime \
    "$source" || return 1
  for sidecar in "$base"{M01.XML,M01.xml,m01.xml,.XML,.xml}; do
    [[ -f $sidecar ]] || continue
    exiftool -n -s3 -NonRealTimeMetaCreationDateValue \
      -CreationDateValue "$sidecar" || continue
  done
  return 0
}

# If the camera stored UTC and a separate offset, combine them. POSIX
# TZ strings reverse the sign of the ISO 8601 offset.
local_from_utc() {
  local source=$1 epoch=$2 offsets offset tz
  offsets=$(exiftool -api LargeFileSupport=1 -s3 \
    -EXIF:OffsetTimeOriginal -QuickTime:TimeZone "$source")
  while IFS= read -r offset; do
    [[ $offset =~ ^([+-])([0-9]{2}):?([0-9]{2})$ ]] || continue
    tz="${BASH_REMATCH[2]}:${BASH_REMATCH[3]}"
    if [[ ${BASH_REMATCH[1]} == + ]]; then
      tz="UTC-$tz"
    else
      tz="UTC+$tz"
    fi
    local_time=$(TZ="$tz" date --date="@$epoch" +%FT%T%:z)
    time_source="camera offset"
    return 0
  done <<< "$offsets"

  # ExifTool's offline database supplies the nearest town's time zone.
  # Reject distant matches. No coordinates are sent to a web service.
  tz=$(exiftool -q -q -ee --duplicates -api LargeFileSupport=1 -api Geolocation=1 \
    -api GeolocMaxDist=50 -s3 -ExifTool:GeolocationTimeZone "$source") || tz=""
  if [[ $tz =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$ &&
        -f /usr/share/zoneinfo/$tz ]]; then
    local_time=$(TZ="$tz" date --date="@$epoch" +%FT%T%:z)
    time_source="estimated from GPS"
  else
    # UTC alone doesn't identify the recording location. This estimate
    # can be wrong for travel footage, so make it visible in the log.
    local_time=$(date --date="@$epoch" +%FT%T%:z)
    time_source="system time zone, estimated"
    printf 'WARNING: No recording offset or usable GPS for %s. Using the system time zone.\n' \
      "$source" >&2
  fi
}

# Keep the UTC instant and the local calendar date separate. MP4 header
# dates have whole-second precision. Text tags can retain fractional seconds.
read_dates() {
  local source=$1 raw tags stamp zone instant epoch="" zulu="" time_source
  local pattern='^([0-9]{4})[:-]([0-9]{2})[:-]([0-9]{2})[T ]'
  pattern+='([0-9]{2}:[0-9]{2}:[0-9]{2})(\.[0-9]+)?(Z|[+-][0-9]{2}:?[0-9]{2})$'
  creation_time=""
  local_time=""
  time_source="camera timestamp"
  raw=$(probe_creation_time "$source")
  if [[ $raw =~ $pattern ]]; then
    epoch=$(date --date="$raw" +%s)
  fi

  tags=$(camera_dates "$source")
  # A raw timestamp may itself have an explicit numeric offset.
  if [[ $raw == *[+-]??:?? || $raw == *[+-]???? ]]; then
    tags+=$'\n'"$raw"
  fi

  while IFS= read -r stamp; do
    [[ $stamp =~ $pattern ]] || continue
    zone=${BASH_REMATCH[6]}
    stamp="${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]}"
    stamp+="T${BASH_REMATCH[4]}${BASH_REMATCH[5]}$zone"
    instant=$(date --date="$stamp" +%s 2>/dev/null) || continue
    if [[ -n $epoch && $instant != "$epoch" ]]; then
      printf 'WARNING: Ignoring %s, which disagrees with %s.\n' "$stamp" "$raw" >&2
      continue
    fi
    if [[ $zone == Z ]]; then
      zulu=$instant
      continue
    fi
    epoch=$instant
    # Canonicalise offsets such as -0600 for verification.
    if [[ ${#zone} == 5 ]]; then
      stamp="${stamp:0:-5}${zone:0:3}:${zone:3}"
    fi
    local_time=$stamp
    break
  done <<< "$tags"

  if [[ -z $epoch ]]; then
    epoch=$zulu
  fi
  if [[ -z $epoch ]]; then
    printf 'WARNING: No unambiguous recording time for %s.\n' "$source" >&2
    return 0
  fi

  creation_time=$(date -u --date="@$epoch" +%FT%TZ)
  if [[ -z $local_time ]]; then
    local_from_utc "$source" "$epoch"
  fi
  printf 'UTC recording time: %s\n' "$creation_time"
  printf 'Local recording time: %s (%s)\n' "$local_time" "$time_source"
}

# ── Capture metadata ────────────────────────────────────────────────────────

# Build ExifTool mappings for the original recording. Later assignments
# take precedence if a camera supplies several versions of a field.
# Do not copy the old codec, dimensions, rotation, time base or track IDs.
capture_tags=(
  -ee --duplicates -c '%.5f'
  -api 'NoWarning=^(No writable tags set from |\[minor\] Tag .*GPS(Latitude|Longitude).*not defined)'
  # Copy writable tags in their native groups first. Let FFmpeg describe
  # the new container, streams and displayed geometry.
  -all:all
  --MajorBrand --MinorVersion --CompatibleBrands --Encoder
  --CompressorName --MatrixStructure --Rotation --Orientation
  --ImageWidth --ImageHeight --ExifImageWidth --ExifImageHeight
  --VideoFrameRate --Duration --TrackID --TimeScale --MediaTimeScale
  --VideoCodec --AudioCodec --VideoCompressor --AudioCompressor
  --QuickTime:CreateDate --TrackCreateDate --MediaCreateDate
  --Keys:CreationTime
  '-XMP-dc:Title<Title'
  '-XMP-dc:Description<Description'
  '-XMP-dc:Rights<Copyright'
  '-XMP-dc:Rights<XMP-dc:Rights'
  '-XMP-dc:Creator<Artist'
  '-XMP-dc:Creator<Creator'
  -XMP-dc:Subject
  -Keys:AndroidMake -Keys:AndroidModel
)

# Map ordinary MP4, Android and embedded Sony XML tags into the same
# QuickTime and XMP fields. Track numbers may vary between recordings.
for group in Keys UserData XMP-tiff; do
  capture_tags+=(
    "-$group:Make<Make"
    "-$group:Make<AndroidMake"
    "-$group:Make<XML:DeviceManufacturer"
    "-$group:Model<Model"
    "-$group:Model<AndroidModel"
    "-$group:Model<XML:DeviceModelName"
  )
done

capture_tags+=(
  '-VideoKeys:LensModel<LensModel'
  '-VideoKeys:LensModel<XML:LensModelName'
  '-XMP-exifEX:LensModel<LensModel'
  '-XMP-exifEX:LensModel<XML:LensModelName'
  '-XMP-exifEX:LensMake<LensMake'
  '-XMP-exifEX:LensMake<XML:LensManufacturer'
  '-XMP-aux:Lens<LensModel'
  '-XMP-aux:Lens<XML:LensModelName'
  -XMP-aux:Lens
  '-XMP-exifEX:LensInfo<LensInfo'
  '-XMP-exif:ISO<PhotographicSensitivity'
  '-XMP-exif:ISO<ISO'
  '-XMP-exifEX:PhotographicSensitivity<ISO'
  -XMP-exifEX:PhotographicSensitivity
  '-VideoKeys:FocalLengthIn35mmFormat<FocalLengthIn35mmFormat#'
)
# Store one value per setting. The sidecar retains the per-sample report.
for field in FNumber ExposureTime FocalLength FocalLengthIn35mmFormat \
             ExposureCompensation ExposureProgram ExposureMode MeteringMode \
             WhiteBalance LightSource; do
  capture_tags+=("-XMP-exif:$field<$field")
done

# Camera and lens identifiers may be stored in Sony XML only.
capture_tags+=(
  '-UserData:SerialNumber<SerialNumber'
  '-UserData:SerialNumber<XML:DeviceSerialNo'
  '-XMP-exifEX:SerialNumber<SerialNumber'
  '-XMP-exifEX:SerialNumber<XML:DeviceSerialNo'
  '-XMP-exifEX:LensSerialNumber<LensSerialNumber'
  '-XMP-exifEX:LensSerialNumber<XML:LensSerialNo'
  '-XMP-exifEX:LensSerialNumber<XML:LensSerialNumber'
)

# Some XML files expose only two decimal numbers and hemisphere
# references. ExifTool uses GpsLatitudeRef for XML and GPSLatitudeRef
# for the usual EXIF and timed tags. Apply either to the signed values.
# These are ExifTool formatting expressions, evaluated by ExifTool.
# shellcheck disable=SC2016
lat='${GPSLatitude#;$_=-abs($_) if ($self->GetValue("GpsLatitudeRef") || $self->GetValue("GPSLatitudeRef") || "") =~ /^S/i}'
# shellcheck disable=SC2016
lon='${GPSLongitude#;$_=-abs($_) if ($self->GetValue("GpsLongitudeRef") || $self->GetValue("GPSLongitudeRef") || "") =~ /^W/i}'
# shellcheck disable=SC2016
rounded=';$_=sprintf("%.5f",$_)}'
pair="${lat%?}$rounded ${lon%?}$rounded"

# Standard composite GPSPosition already applies the references.
# Prefer an existing position with altitude. Write QuickTime ISO 6709
# to five decimal places and keep higher precision in XMP.
for group in Keys UserData; do
  capture_tags+=(
    "-$group:GPSCoordinates<$pair"
    "-$group:GPSCoordinates<GPSPosition"
    "-$group:GPSCoordinates<GPSCoordinates"
  )
done
capture_tags+=(
  "-XMP-exif:GPSLatitude#<$lat"
  "-XMP-exif:GPSLongitude#<$lon"
  '-XMP-exif:GPSAltitude<GPSAltitude'
  '-XMP-exif:GPSAltitudeRef<GPSAltitudeRef'
  '-XMP-exif:GPSDateTime<GPSDateTime'
  '-XMP-exif:GPSMapDatum<GPSMapDatum'
  '-XMP-exif:GPSHPositioningError<GPSHPositioningError'
  '-XMP-exif:GPSImgDirection<GPSImgDirection'
  '-XMP-exif:GPSImgDirectionRef<GPSImgDirectionRef'
)

# ── MP4 metadata ────────────────────────────────────────────────────────────

# Embed the camera fields in the temporary MP4. Set the local timestamp
# last so it retains both the recording offset and fractional seconds.
write_metadata() {
  local source=$1 target=$2
  local -a opts=(-q -api LargeFileSupport=1 -api QuickTimeUTC=0
                 -TagsFromFile "$source" "${capture_tags[@]}")
  # MP4 holds static readings and a compact summary. Per-sample data
  # stays in the report. Only the standard EXIF equivalent is rounded.
  if [[ -s $lens_tags ]]; then
    local key value whole summary previous
    while IFS='=' read -r key value; do
      case "$key" in
        FOCAL_LENGTH) opts+=("-XMP-exif:FocalLength#=$value") ;;
        FOCUS_DISTANCE) opts+=("-XMP-exif:SubjectDistance#=$value") ;;
        FOCAL_LENGTH_IN_35MM_FORMAT)
          whole=$(LC_ALL=C awk -v v="$value" 'BEGIN {print int(v+0.5)}')
          opts+=("-XMP-exif:FocalLengthIn35mmFormat#=$whole"
                 "-VideoKeys:FocalLengthIn35mmFormat#=$value") ;;
      esac
    done < "$lens_tags"
    previous=$(exiftool -api LargeFileSupport=1 -b -XMP-xmpDM:LogComment "$source")
    summary=$(<"$lens_tags")
    printf '%s%s\n%s\n' "${previous:+$previous$'\n'}" '[SonyRTMD] Lens summary (mm, m)' "$summary" > "$work_dir/log.txt"
    opts+=("-XMP-xmpDM:LogComment<=$work_dir/log.txt")
  fi
  if [[ -n $local_time ]]; then
    opts+=("-Keys:CreationDate=$local_time"
           "-XMP-exif:DateTimeOriginal=$local_time"
           "-ItemList:ContentCreateDate=$local_time")
  fi
  exiftool "${opts[@]}" -overwrite_original "$target"
}

# Check the finished container before exposing its final filename.
verify_metadata() {
  local target=$1 actual
  if [[ -s $lens_tags ]]; then
    local tag
    exiftool -api LargeFileSupport=1 -b -XMP-xmpDM:LogComment "$target" > "$work_dir/check.txt"
    while IFS= read -r tag; do
      if ! grep -Fxq -- "$tag" "$work_dir/check.txt"; then
        printf 'ERROR: Missing or changed RTMD field %s in %s.\n' "$tag" "$target" >&2
        exit 1
      fi
    done < "$lens_tags"
  fi
  if [[ -n $creation_time ]]; then
    actual=$(probe_creation_time "$target")
    if [[ -z $actual || $(date -u --date="$actual" +%FT%TZ) != "$creation_time" ]]; then
      printf 'ERROR: UTC recording time did not survive in %s.\n' "$target" >&2
      exit 1
    fi
  fi
  if [[ -n $local_time ]]; then
    actual=$(exiftool -api LargeFileSupport=1 -n -s3 -Keys:CreationDate "$target")
    actual="${actual:0:4}-${actual:5:2}-${actual:8:2}T${actual:11}"
    if [[ $actual != "$local_time" ]]; then
      printf 'ERROR: Expected local time %s but found %s.\n' "$local_time" "$actual" >&2
      exit 1
    fi
  fi
}

# Check the rendered MP4 before publishing a sharing copy. The FFmpeg
# mapping below discards metadata at source. This is an additional check.
verify_share() {
  local target=$1
  exiftool -api LargeFileSupport=1 -a -s -G1 '-GPS*' '-*SerialNumber*' \
    -LocationInformation -Make -Model -LensModel -XMP:all -Artist -Author \
    -Title -Comment -Description "$target" > "$work_dir/private-tags.txt"
  if [[ -s $work_dir/private-tags.txt ]]; then
    printf 'ERROR: Unexpected identifying metadata in sharing copy.\n' >&2
    exit 1
  fi
}

# ── Batch encoding ──────────────────────────────────────────────────────────

# Process lowercase .mp4 files in this directory only.
for video_file in ./*.mp4; do
  [[ -f $video_file ]] || continue
  base="${video_file#./}"
  base="${base%.mp4}"
  output_file="$video_dir/$base.mp4"
  metadata_file="$output_dir/$base.metadata.txt"
  file_start=$SECONDS

  if [[ -e $output_file || $reports_only == 1 ]] && [[ -s $metadata_file ]] &&
      grep -Fxq "$marker" "$metadata_file"; then
    printf 'Report already includes lens readings: %s\n' "$metadata_file"
    continue
  fi
  work_dir=$(mktemp -d "$output_dir/.encode.XXXXXXXX")
  prepare_lens "$video_file"
  save_report "$video_file" "$metadata_file"
  if (( reports_only )); then cleanup; continue; fi
  if [[ -e $output_file ]]; then
    cleanup
    printf 'Skipping existing file: %s\n\n' "$output_file"
    continue
  fi

  if (( ! share )); then read_dates "$video_file"; fi
  temporary_file="$work_dir/video.mp4"
  # Normal encodes retain track languages and chapters.
  file_metadata_opts=(-map_metadata:g -1)
  if (( share )); then
    file_metadata_opts+=(-map_metadata:s -1 -map_chapters -1)
  elif [[ -n $creation_time ]]; then
    file_metadata_opts+=(-metadata "creation_time=$creation_time")
  fi

  # Round the output frame rate multiplied by the GOP target. FFprobe
  # reports a fraction, for example 30000/1001 for approximately 29.97 fps.
  frame_rate=$(ffprobe -v error -select_streams v:0 \
    -show_entries stream=avg_frame_rate -of default=nw=1:nk=1 "$video_file")
  filter="$video_filter"
  timing_opts=(-fps_mode passthrough -enc_time_base:v demux)
  decoder_opts=()
  if (( lite )); then
    # Use constant frame timing for older players. Preserve familiar
    # rates by halving 50, 59.94 and 60 fps to 25, 29.97 and 30 fps.
    frame_rate=$(LC_ALL=C awk -F/ '
      $1 > 0 && $2 > 0 {
        den=$2
        while ($1/den >= 48) den*=2
        if ($1/den > 30) print "30/1"
        else printf "%.0f/%.0f\n", $1, den
        exit
      }
      {print "30/1"}
      END {if (!NR) print "30/1"}
    ' <<< "$frame_rate")
    filter="fps=$frame_rate,$video_filter"
    timing_opts=(-fps_mode cfr -enc_time_base:v filter)
    # 720p at up to 30 fps. Bound decoder load during complex scenes.
    decoder_opts=(-level:v 3.1 -refs:v 3 -maxrate:v 4M -bufsize:v 8M)
  fi
  if ! gop=$(awk -F/ -v seconds="$gop_seconds" '
    $1 > 0 && $2 > 0 {
      frames = int(($1 / $2) * seconds + 0.5)
      print (frames < 1 ? 1 : frames)
      exit
    }
    { exit 1 }
    END { if (NR == 0) exit 1 }
  ' <<< "$frame_rate"); then
    printf 'ERROR: Invalid frame rate for %s: %s\n' "$video_file" "$frame_rate" >&2
    exit 1
  fi

  # Map the first video and every audio track. Only --share-lite
  # converts frame timing. The other modes retain source timestamps.
  # The muxer can round timestamps to the output container's precision.
  printf 'Encoding: %s\n' "$video_file"
  ffmpeg -hide_banner -nostdin -n -i "$video_file" \
    -map 0:v:0 \
    -map '0:a?' \
    "${file_metadata_opts[@]}" \
    -c:v "$video_codec" \
    -crf "$crf" \
    -preset "$preset" \
    -g "$gop" \
    -profile:v "$video_profile" \
    "${decoder_opts[@]}" \
    -vf "$filter" \
    -pix_fmt "$pixel_format" \
    "${timing_opts[@]}" \
    -max_interleave_delta 0 \
    -c:a "$audio_codec" \
    -b:a "$audio_bitrate" \
    "${audio_opts[@]}" \
    "${container_opts[@]}" \
    "$temporary_file"

  if (( share )); then
    verify_share "$temporary_file"
  else
    write_metadata "$video_file" "$temporary_file"
    verify_metadata "$temporary_file"
    touch -m -r "$video_file" -- "$temporary_file"
  fi
  mv -- "$temporary_file" "$output_file"
  cleanup

  printf "Encoded '%s' -> '%s'\n" "$video_file" "$output_file"
  printf "Video: codec=%s crf=%s preset=%s gop=%s pix_fmt=%s profile=%s\n" \
    "$video_codec" "$crf" "$preset" "$gop" \
    "$pixel_format" "$video_profile"
  printf 'Audio: codec=%s bitrate=%s\n' "$audio_codec" "$audio_bitrate"
  printf 'Metadata: %s\n' "$metadata_file"
  print_elapsed 'Processing time' "$((SECONDS - file_start))"
  printf '\n'
done

print_elapsed 'Total execution time' "$((SECONDS - script_start))"
