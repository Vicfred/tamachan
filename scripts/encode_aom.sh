#!/usr/bin/env bash
# encode_aom.sh  •  AV1 via libaom with Opus in MKV
#
# Run in the recordings directory. Each lowercase .mp4 file produces
# .mkv, .metadata.txt and .encode.txt files under compressed_libaom_av1/.
# New MKVs carry the same encoder settings as a second attachment.
# Missing settings are restored only from that attachment, never guessed.
# Originals and existing encodes stay untouched. Missing reports are rebuilt.
# GPS coordinates and camera and lens serial numbers are retained when present.
#
# Use --reports-only to backfill reports without starting any encodes.
# Sony RTMD requires Python 3 and sony_rtmd.py beside this script or in
# your home directory. SONY_RTMD can override the helper path.
# Requires Bash, GNU coreutils, cmp, awk, FFmpeg, FFprobe and ExifTool.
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
video_codec="libaom-av1"
crf=28
cpu_used=6
gop_seconds=2

# Lower cpu-used values are slower. Row-based workers share the frame.
row_mt=1
threads=16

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
pixel_format="yuv422p10le"

# Keep the source resolution. No scaling or frame interpolation is applied.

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
# Opus uses variable bitrate and the original channel count where supported.
audio_codec="libopus"
audio_bitrate="256k"
audio_opts=(-vbr on -compression_level 10)

# Matroska timestamps are normally rounded to the nearest millisecond.
output_dir="compressed_libaom_av1"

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

mkdir -p -- "$output_dir"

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
reports_only=0
case "$*" in
  --reports-only) reports_only=1 ;;
  '') ;;
  *) echo "Usage: $0 [--reports-only]" >&2; exit 2 ;;
esac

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
)

# Map ordinary MP4, Android and embedded Sony XML tags into the same
# XMP fields. Track numbers may vary between recordings.
capture_tags+=(
  "-XMP-tiff:Make<Make"
  "-XMP-tiff:Make<AndroidMake"
  "-XMP-tiff:Make<XML:DeviceManufacturer"
  "-XMP-tiff:Model<Model"
  "-XMP-tiff:Model<AndroidModel"
  "-XMP-tiff:Model<XML:DeviceModelName"
)

capture_tags+=(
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
)
# Store one value per setting. The sidecar retains the per-sample report.
for field in FNumber ExposureTime FocalLength FocalLengthIn35mmFormat \
             ExposureCompensation ExposureProgram ExposureMode MeteringMode \
             WhiteBalance LightSource; do
  capture_tags+=("-XMP-exif:$field<$field")
done

# Camera and lens identifiers may be stored in Sony XML only.
capture_tags+=(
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

# ── Matroska metadata ───────────────────────────────────────────────────────

# ExifTool writes a compact XMP packet. FFmpeg embeds it as an attachment
# and exposes common fields as Matroska tags for readers that ignore XMP.
# The full per-sample text report stays outside the container.
prepare_metadata() {
  local source=$1 xmp=$2 manifest=$3
  local -a opts=(-q -api LargeFileSupport=1 -api QuickTimeUTC=0
                 -TagsFromFile "$source" "${capture_tags[@]}"
                 -XMP-dc:Format=video/x-matroska)
  if [[ -n $local_time ]]; then
    opts+=("-XMP-exif:DateTimeOriginal=$local_time")
  fi
  local key value
  while IFS='=' read -r key value; do
    case "$key" in
      FOCAL_LENGTH) opts+=("-XMP-exif:FocalLength#=$value") ;;
      FOCUS_DISTANCE) opts+=("-XMP-exif:SubjectDistance#=$value") ;;
      # This standard field takes whole millimetres. The MKV and report
      # keep the precise equivalent reported by the camera.
      FOCAL_LENGTH_IN_35MM_FORMAT)
        opts+=("-XMP-exif:FocalLengthIn35mmFormat#=$(LC_ALL=C awk -v v="$value" 'BEGIN {print int(v+0.5)}')") ;;
    esac
  done < "$lens_tags"
  exiftool "${opts[@]}" "$xmp"

  # Use a private FFmetadata file so GPS and serial numbers stay out
  # of the command line. Escape the four reserved characters in values.
  printf '%s\n' ';FFMETADATA1' > "$manifest"
  if [[ -n $local_time ]]; then
    printf 'DATE_RECORDED=%s\n' "$local_time" >> "$manifest"
  fi
  cat "$lens_tags" >> "$manifest"
  exiftool -a -n -s -t -XMP:all "$xmp" |
    LC_ALL=C awk -F '\t' -v lens="$lens_tags" '
      BEGIN {
        while ((getline line < lens)>0) {
          split(line, parts, "=")
          seen[parts[1]]=1
        }
        close(lens)
        key["Title"]="TITLE"
        key["Subject"]="KEYWORDS"
        key["Description"]="DESCRIPTION"
        key["Creator"]="ARTIST"
        key["Rights"]="COPYRIGHT"
        key["Make"]="MAKE"
        key["Model"]="MODEL"
        key["SerialNumber"]="CAMERA_SERIAL_NUMBER"
        key["LensMake"]="LENS_MAKE"
        key["LensModel"]="LENS_MODEL"
        key["LensSerialNumber"]="LENS_SERIAL_NUMBER"
        key["FNumber"]="F_NUMBER"
        key["ExposureTime"]="EXPOSURE_TIME"
        key["ISO"]="ISO"
        key["FocalLength"]="FOCAL_LENGTH"
        key["FocalLengthIn35mmFormat"]="FOCAL_LENGTH_IN_35MM_FORMAT"
        key["ExposureCompensation"]="EXPOSURE_COMPENSATION"
        key["ExposureMode"]="EXPOSURE_MODE"
        key["ExposureProgram"]="EXPOSURE_PROGRAM"
        key["MeteringMode"]="METERING_MODE"
        key["WhiteBalance"]="WHITE_BALANCE"
        key["GPSLatitude"]="GPS_LATITUDE"
        key["GPSLongitude"]="GPS_LONGITUDE"
        key["GPSAltitude"]="GPS_ALTITUDE"
        key["GPSAltitudeRef"]="GPS_ALTITUDE_REF"
        key["GPSDateTime"]="GPS_DATE_TIME"
        key["GPSImgDirection"]="GPS_IMG_DIRECTION"
        key["GPSImgDirectionRef"]="GPS_IMG_DIRECTION_REF"
      }
      ($1 in key) && NF >= 2 && !seen[key[$1]]++ {
        value=substr($0, length($1)+2)
        gsub(/[\\=;#]/, "\\\\&", value)
        print key[$1] "=" value
      }
    ' >> "$manifest"
}

# Check the finished container before exposing its final filename.
verify_metadata() {
  local target=$1 actual tag
  if [[ -s $lens_tags ]]; then
    ffprobe -v error -show_entries format_tags -of default=nw=1 "$target" > "$work_dir/check.tags"
    while IFS= read -r tag; do
      if ! grep -Fqx -- "TAG:$tag" "$work_dir/check.tags"; then
        echo "ERROR: Missing or changed RTMD tag $tag" >&2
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
    actual=$(ffprobe -v error -show_entries format_tags=DATE_RECORDED \
      -of default=nw=1:nk=1 "$target")
    if [[ $actual != "$local_time" ]]; then
      printf 'ERROR: Expected local time %s but found %s.\n' "$local_time" "$actual" >&2
      exit 1
    fi
  fi
  actual=$(ffprobe -v error -select_streams t:0 -show_entries stream_tags=filename \
    -of default=nw=1:nk=1 "$target")
  if [[ $actual != capture.xmp ]]; then
    printf 'ERROR: The XMP attachment is missing from %s.\n' "$target" >&2
    exit 1
  fi
}

# Record the options passed to FFmpeg. Encoder-internal defaults can vary
# between builds. Keep private paths and capture metadata out of this report.
write_settings() {
  local version
  version=$(ffmpeg -version)
  {
    printf 'FFmpeg encoder settings v1\n'
    printf '%s\n' "${version%%$'\n'*}"
    printf 'Source average frame rate: %s fps\n' "$frame_rate"
    printf 'GOP target: %s s (%s frames maximum)\n' "$gop_seconds" "$gop"
    printf '\nVideo\n'
    printf '%s %s\n' "${video_args[@]}"
    printf '\nAudio (per mapped track, if present)\n'
    printf '%s %s\n' "${audio_args[@]}"
    printf '\nMapping and muxing\n'
    printf '%s %s\n' "${map_args[@]}" "${mux_args[@]}"
  } > "$settings"
}

# The script always places capture.xmp first and encode.txt second.
extract_settings() {
  ffmpeg -v error -nostdin -n -dump_attachment:t:1 "$2" -i "$1" \
    -map 0:v:0 -c copy -t 0 -f null -
}

restore_settings() {
  local name tmp
  [[ ! -s $settings_file ]] || return 0
  name=$(ffprobe -v error -select_streams t:1 -show_entries stream_tags=filename \
    -of default=nw=1:nk=1 "$output_file") || return 0
  if [[ $name != encode.txt ]]; then
    printf 'No saved encoder settings in %s.\n' "$output_file"
    return 0
  fi
  work_dir=$(mktemp -d "$output_dir/.encode.XXXXXXXX")
  tmp="$work_dir/encode.txt"
  if extract_settings "$output_file" "$tmp" && grep -Fxq 'FFmpeg encoder settings v1' "$tmp"; then
    mv -- "$tmp" "$settings_file"
    printf 'Settings restored: %s\n' "$settings_file"
  else
    printf 'WARNING: Could not restore settings from %s.\n' "$output_file" >&2
  fi
  cleanup
}

# ── Batch encoding ──────────────────────────────────────────────────────────

# Process lowercase .mp4 files in this directory only.
for video_file in ./*.mp4; do
  [[ -f $video_file ]] || continue
  base="${video_file#./}"
  base="${base%.mp4}"
  output_file="$output_dir/$base.mkv"
  metadata_file="$output_dir/$base.metadata.txt"
  settings_file="$output_dir/$base.encode.txt"
  file_start=$SECONDS
  if [[ -f $output_file ]]; then restore_settings; fi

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

  read_dates "$video_file"
  temporary_file="$work_dir/video.mkv"
  xmp="$work_dir/capture.xmp"
  manifest="$work_dir/tags.ffmeta"
  prepare_metadata "$video_file" "$xmp" "$manifest"
  # Replace only global tags. Preserve track languages and chapter tags.
  file_metadata_opts=(-map_metadata:g 1:g)
  if [[ -n $creation_time ]]; then
    file_metadata_opts+=(-metadata "creation_time=$creation_time")
  fi

  # Round the average frame rate multiplied by the GOP target. FFprobe
  # reports a fraction, for example 30000/1001 for approximately 29.97 fps.
  frame_rate=$(ffprobe -v error -select_streams v:0 \
    -show_entries stream=avg_frame_rate -of default=nw=1:nk=1 "$video_file")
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

  # Map the first video and every audio track. Use the input time base
  # without forcing a frame rate, including for VFR and slow-motion clips.
  # The muxer can round timestamps to the output container's precision.
  # Keep option/value pairs together for both the command and the report.
  map_args=(-map 0:v:0 -map '0:a?')
  video_args=(
    -c:v "$video_codec" -crf "$crf" -b:v 0 -cpu-used "$cpu_used"
    -g "$gop" -row-mt "$row_mt" -threads "$threads" -pix_fmt "$pixel_format"
    -fps_mode passthrough -enc_time_base:v demux
  )
  audio_args=(-c:a "$audio_codec" -b:a "$audio_bitrate" "${audio_opts[@]}")
  mux_args=(-max_interleave_delta 0)
  settings="$work_dir/encode.txt"
  write_settings

  printf 'Encoding: %s\n' "$video_file"
  ffmpeg -hide_banner -nostdin -n -i "$video_file" \
    -f ffmetadata -i "$manifest" \
    "${map_args[@]}" "${file_metadata_opts[@]}" \
    "${video_args[@]}" "${mux_args[@]}" "${audio_args[@]}" \
    -attach "$xmp" \
    -metadata:s:t:0 mimetype=application/rdf+xml \
    -metadata:s:t:0 filename=capture.xmp \
    -attach "$settings" \
    -metadata:s:t:1 mimetype=text/plain \
    -metadata:s:t:1 filename=encode.txt \
    "$temporary_file"

  extract_settings "$temporary_file" "$work_dir/check.txt"
  cmp -- "$settings" "$work_dir/check.txt"
  verify_metadata "$temporary_file"
  touch -m -r "$video_file" -- "$temporary_file"
  mv -- "$temporary_file" "$output_file"
  mv -- "$settings" "$settings_file"
  printf 'Settings saved: %s\n' "$settings_file"
  cleanup

  printf "Encoded '%s' -> '%s'\n" "$video_file" "$output_file"
  printf "Video: codec=%s crf=%s cpu_used=%s gop=%s pix_fmt=%s threads=%s\n" \
    "$video_codec" "$crf" "$cpu_used" "$gop" \
    "$pixel_format" "$threads"
  printf 'Audio: codec=%s bitrate=%s\n' "$audio_codec" "$audio_bitrate"
  printf 'Metadata: %s\n' "$metadata_file"
  print_elapsed 'Processing time' "$((SECONDS - file_start))"
  printf '\n'
done

print_elapsed 'Total execution time' "$((SECONDS - script_start))"
