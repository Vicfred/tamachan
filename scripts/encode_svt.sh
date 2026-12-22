#!/usr/bin/env bash
# encode_svt.sh  •  AV1 via SVT-AV1 with Opus in MKV
#
# Run in the recordings directory. Each lowercase .mp4 file produces
# .mkv, .metadata.txt and .archive.txt files under compressed_svt_av1/.
# The private archive combines the video description, dates, identifiers,
# location, file sizes and original encoder settings. New reports are 0600.
# The MKV still carries private capture tags and capture.xmp. Only the
# second attachment (encode.txt) is restricted to encoder settings.
# Keep both the original MP4 and any matching Sony XML for backfilling.
# --reports-only fills missing reports without encoding. Existing archives
# and legacy .encode.txt files are preserved. Move an archive aside to
# regenerate it. Original processing time is only known on a fresh encode.
#
# Keep video_description.py beside this script or in your home directory.
# VIDEO_DESCRIPTION overrides its path. The helper supplies optics(),
# lens_summary() and describe() for the archive report.
# Sony RTMD requires Python 3 and sony_rtmd.py beside this script or in
# your home directory. SONY_RTMD can override the helper path.
# Requires Bash, GNU coreutils, cmp, awk, FFmpeg, FFprobe and ExifTool.
set -euo pipefail
IFS=$'\n\t'
shopt -s nullglob

script_start=$SECONDS
printf 'Video directory: %s\n' "$PWD"

# ── Video ───────────────────────────────────────────────────────────────────

# SVT-AV1 quality and speed
#
# CRF (constant rate factor) sets the quality target. With -b:v 0 the
# bitrate varies with the scene. Lower CRF usually keeps more detail
# and produces larger files. Use whole numbers from 1 to 63 with this
# script's FFmpeg -crf option. Zero leaves the encoder default in effect.
#
# Starting points for 10-bit 4:2:0 camera footage
#   18-22   Prioritise fine detail. Start at 20 for high-quality copies.
#   24-28   Try 26 or 28 to save space on longer event recordings.
#   30-34   Try 30 for smaller copies. Check motion and fine textures.
#
# Presets trade encoding time for compression efficiency. Higher numbers
# are faster. The effective upper limit depends on the SVT-AV1 build.
#   0, 1, 2      Very slow. Reserve for short comparisons.
#   3, 4, 5, 6   Start at 4 for efficiency or 6 for faster batches.
#   7, 8, 9      Favour speed. Try 8 for previews.
#   10, 11       Fast options for lower resolutions. Recent SVT-AV1
#                builds cap random-access video at 9 for 4K and above.
#   12, 13       Reserved for real-time mode in recent builds.
#   -1           Research mode. Expect very slow encoding.
#   -2           FFmpeg leaves preset selection to the library.
#
# Compare CRF 20, 24 and 28 on the same short clip at preset 4. Then
# compare presets 4 and 6 at your chosen CRF. Check faces and moving
# LED patterns at full size. CRF values are specific to each encoder.
# Check the installed options with ffmpeg -hide_banner -h encoder=libsvtav1
#
# The keyframe interval is measured in frames. A two-second target gives
# 48 frames at 24 fps, 60 at 30 fps, 120 at 60 fps and 240 at 120 fps.
# A variable frame rate makes the elapsed interval approximate.
video_codec="libsvtav1"
crf=20
preset=4
gop_seconds=2

# SVT-AV1 manages its own workers.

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
pixel_format="yuv420p10le"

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
output_dir="compressed_svt_av1"

# ── Preflight and temporary files ───────────────────────────────────────────

for tool in ffmpeg ffprobe exiftool python3; do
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

description=${VIDEO_DESCRIPTION:-"$script_dir/video_description.py"}
if [[ ! -f $description && -z ${VIDEO_DESCRIPTION:-} ]]; then
  description="$HOME/video_description.py"
fi
if [[ ! -f $description || ! -r $description ]]; then
  printf 'ERROR: Cannot read video_description.py at %s\n' "$description" >&2
  exit 1
fi
python3 -I -B -X utf8 - "$description" <<'PYHELPER'
import runpy
import sys

api = runpy.run_path(sys.argv[1])
for name in ("optics", "lens_summary", "describe"):
    if not callable(api.get(name)):
        sys.exit(f"ERROR: {sys.argv[1]} is missing {name}().")
PYHELPER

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
  chmod 600 -- "$tmp"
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
  local source=$1 raw tags stamp zone instant epoch="" zulu=""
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
    printf 'Source average frame rate: %s fps (%s fps)\n' \
      "$frame_rate" \
      "$(LC_ALL=C awk -F/ '{printf "%.3f", $1/$2}' <<< "$frame_rate")"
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

# The private report stays outside the MKV. Reuse the description helper's
# formatting and the saved RTMD table, including changes during the shot.
write_archive() {
  local options=$1 origin=$2 elapsed=${3:-}
  local tmp="$work_dir/archive.txt"
  (
    umask 077
    python3 -I -B -X utf8 - "$description" "$video_file" "$metadata_file" \
      "$output_file" "$options" "$origin" "$creation_time" "$local_time" \
      "$time_source" "$elapsed" > "$tmp" <<'PYARCHIVE'
import json
import runpy
import subprocess
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

helper, src, raw, dest, settings, origin, utc, local, time_source, elapsed = sys.argv[1:]
source, output = Path(src).absolute(), Path(dest).absolute()
api = runpy.run_path(helper)


def probe(path):
    command = ["ffprobe", "-v", "error", "-show_streams", "-show_format",
               "-of", "json", str(path)]
    return json.loads(subprocess.check_output(command))


def private_tags(path):
    # Read as text to keep leading zeroes in identifiers. Prefer the
    # source, then the Sony XML, then the saved container tags.
    fields = """
        SerialNumber CameraSerialNumber BodySerialNumber InternalSerialNumber
        DeviceSerialNo LensSerialNumber LensSerialNo FirmwareVersion
        CameraOwnerName OwnerName Creator Artist Copyright Rights
        GPSLatitude GPSLongitude GPSLatitudeRef GPSLongitudeRef GPSAltitude
        GPSAltitudeRef GPSDateTime GPSCoordinates GPSMapDatum GPSHPositioningError
        GPSImgDirection GPSImgDirectionRef TargetMaterialUmidRef
    """.split()
    command = ["exiftool", "-api", "LargeFileSupport=1", "-n", "-s", "-t"]
    command += ["-" + field for field in fields]
    data = subprocess.check_output(command + [str(path)], text=True, errors="replace")
    values = {}
    for line in data.splitlines():
        key, _, value = line.partition("\t")
        if value.strip():
            values.setdefault(key, value.strip())
    for suffix in ("M01.XML", "M01.xml", "m01.xml", ".XML", ".xml"):
        xml = path.with_name(path.stem + suffix)
        if not xml.is_file():
            continue
        try:
            root = ET.parse(xml)
        except ET.ParseError:
            print(f"WARNING: Could not parse {xml.name}.", file=sys.stderr)
            break
        for node in root.iter():
            name = node.tag.split("}")[-1]
            if name in ("Device", "Lens"):
                serial = node.get("serialNo") or node.get("serialNumber")
                if serial:
                    values.setdefault(name + "SerialNo", serial)
            if name in ("GPS", "Gps", "Location", "GPSPosition"):
                for key, val in node.attrib.items():
                    label = "GPS" + key[0].upper() + key[1:]
                    if label in fields and val.strip():
                        values.setdefault(label, val.strip())
            if name == "TargetMaterial" and node.get("umidRef"):
                values.setdefault("TargetMaterialUmidRef", node.get("umidRef"))
        break
    return values


def first(*keys):
    return next((values[k] for k in keys if values.get(k)), "")


def field(label, value):
    if value:
        print(f"{label}: {value}")


def signed(number, ref):
    if number and ref.upper() in ("S", "W", "1", "SOUTH", "WEST", "BELOW SEA LEVEL"):
        return "-" + number.lstrip("+-")
    return number


def media(path, info, tags=None, summary=None):
    print("File:", path.name)
    print(f"Size: {path.stat().st_size:,} bytes")
    fmt = info["format"]
    if fmt.get("duration"):
        print(f"Duration: {float(fmt['duration']):.3f} s")
    if fmt.get("bit_rate"):
        print(f"Overall bitrate: {int(fmt['bit_rate']) / 1e6:.3f} Mbps")
    api["describe"](tags or {}, info["streams"], summary)
    video = next(s for s in info["streams"] if s["codec_type"] == "video"
                 and not s.get("disposition", {}).get("attached_pic"))
    field("Pixel format", video.get("pix_fmt"))
    field("Frames", video.get("nb_frames"))


original, encoded = probe(source), probe(output)
container = {k.upper(): v for k, v in encoded["format"].get("tags", {}).items()}
values = private_tags(source)
values.update(container)
try:
    optics = api["optics"](source)
except ET.ParseError:
    optics = {}
for key, fallback in (("DeviceModelName", "MODEL"), ("LensModelName", "LENS_MODEL"),
                      ("WhiteBalance", "WHITE_BALANCE")):
    if not optics.get(key) and container.get(fallback):
        optics[key] = container[fallback]
with open(raw, encoding="utf-8", errors="replace") as report:
    summary = api["lens_summary"](report, report=True)

print("Private video archive v1")
print("May contain identifying information and precise location data.")
print("\nRecording")
field("Recorded locally", f"{local} ({time_source})" if local else first("DATE_RECORDED"))
field("Recorded in UTC", utc or first("CREATION_TIME"))
field("Camera model", optics.get("DeviceModelName"))
timecode = next((s["tags"]["timecode"] for s in original["streams"]
                 if s.get("tags", {}).get("timecode")), "")
field("Source timecode", timecode)
print("Full metadata:", Path(raw).name)
media(source, original, optics, summary)
if not optics.get("changes"):
    field("Aperture", "f/" + first("F_NUMBER") if first("F_NUMBER") else "")
    field("Exposure time", first("EXPOSURE_TIME") + " s" if first("EXPOSURE_TIME") else "")
    field("ISO", first("ISO"))

print("\nPrivate identifiers")
print("Camera serial:", first("SerialNumber", "CameraSerialNumber", "BodySerialNumber",
                              "DeviceSerialNo", "CAMERA_SERIAL_NUMBER") or "unavailable")
print("Lens serial:", first("LensSerialNumber", "LensSerialNo", "LENS_SERIAL_NUMBER") or "unavailable")
field("Internal serial", first("InternalSerialNumber"))
field("Firmware", first("FirmwareVersion"))
field("Clip UMID", first("TargetMaterialUmidRef"))
field("Camera owner", first("CameraOwnerName", "OwnerName"))
field("Creator", first("Creator", "Artist", "ARTIST"))
field("Copyright", first("Copyright", "Rights", "COPYRIGHT"))

print("\nGPS")
lat = signed(first("GPSLatitude", "GPS_LATITUDE"), first("GPSLatitudeRef"))
lon = signed(first("GPSLongitude", "GPS_LONGITUDE"), first("GPSLongitudeRef"))
if lat and lon:
    print(f"Coordinates (latitude, longitude): {lat}, {lon}")
else:
    print("Coordinates:", first("GPSCoordinates") or "unavailable")
alt = signed(first("GPSAltitude", "GPS_ALTITUDE"), first("GPSAltitudeRef", "GPS_ALTITUDE_REF"))
field("Altitude", alt + " m" if alt else "")
field("GPS time", first("GPSDateTime", "GPS_DATE_TIME"))
field("Map datum", first("GPSMapDatum"))
field("Horizontal error (m)", first("GPSHPositioningError"))
field("Direction (degrees)", first("GPSImgDirection", "GPS_IMG_DIRECTION"))
field("Direction reference", first("GPSImgDirectionRef", "GPS_IMG_DIRECTION_REF"))

print("\nEncoded copy")
media(output, encoded)
ratio = output.stat().st_size / source.stat().st_size
change = f"{1 - ratio:.2%} saved" if ratio <= 1 else f"{ratio - 1:.2%} larger"
print(f"Size relative to source: {ratio:.2%} ({change})")
if elapsed:
    hours, rem = divmod(int(elapsed), 3600)
    print(f"Processing time before report: {hours:02}:{rem // 60:02}:{rem % 60:02}")

print("\nEncoder settings source:", origin)
if settings:
    print()
    print(Path(settings).read_text(encoding="utf-8"), end="")
PYARCHIVE
  )
  chmod 600 -- "$tmp"
  mv -T -- "$tmp" "$archive_file"
  printf 'Private archive saved: %s\n' "$archive_file"
}

# Prefer the verified MKV attachment. Keep older sidecars intact and
# never infer historical settings from the current script configuration.
backfill_archive() {
  local name tmp="$work_dir/encode.txt" legacy="$output_dir/$base.encode.txt"
  name=$(ffprobe -v error -select_streams t:1 -show_entries stream_tags=filename \
    -of default=nw=1:nk=1 "$output_file")
  if [[ $name == encode.txt ]] && extract_settings "$output_file" "$tmp" &&
      grep -Fxq 'FFmpeg encoder settings v1' "$tmp"; then
    write_archive "$tmp" 'MKV attachment (encode.txt)'
  elif [[ -f $legacy && ! -L $legacy ]] && grep -Fxq 'FFmpeg encoder settings v1' "$legacy"; then
    write_archive "$legacy" "legacy sidecar ($base.encode.txt)"
  else
    write_archive '' 'unavailable'
  fi
}

# ── Batch encoding ──────────────────────────────────────────────────────────

# Process lowercase .mp4 files in this directory only.
for video_file in ./*.mp4; do
  [[ -f $video_file ]] || continue
  base="${video_file#./}"
  base="${base%.mp4}"
  output_file="$output_dir/$base.mkv"
  metadata_file="$output_dir/$base.metadata.txt"
  archive_file="$output_dir/$base.archive.txt"
  file_start=$SECONDS
  work_dir=$(mktemp -d "$output_dir/.encode.XXXXXXXX")
  if [[ ! -e $output_file && $reports_only == 0 ]]; then
    if [[ -e $archive_file || -L $archive_file ]]; then
      printf 'Skipping %s because an archive already exists without its MKV.\n' "$video_file" >&2
      cleanup
      continue
    fi
    prepare_lens "$video_file"
    save_report "$video_file" "$metadata_file"
  else
    if [[ ! -s $metadata_file ]] || ! grep -Fxq "$marker" "$metadata_file"; then
      prepare_lens "$video_file"
      save_report "$video_file" "$metadata_file"
    fi
    if [[ -f $output_file && ! -s $archive_file && ! -L $archive_file ]]; then
      read_dates "$video_file"
      backfill_archive
    elif [[ -f $output_file ]]; then
      printf 'Skipping existing archive: %s\n' "$archive_file"
    else
      printf 'No MKV for %s. Only the raw metadata report is available.\n' "$video_file"
    fi
    cleanup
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
    -c:v "$video_codec" -crf "$crf" -b:v 0 -preset "$preset"
    -g "$gop" -pix_fmt "$pixel_format"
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
  write_archive "$settings" 'verified MKV attachment (encode.txt)' "$((SECONDS - file_start))"
  cleanup

  printf "Encoded '%s' -> '%s'\n" "$video_file" "$output_file"
  printf "Video: codec=%s crf=%s preset=%s gop=%s pix_fmt=%s\n" \
    "$video_codec" "$crf" "$preset" "$gop" \
    "$pixel_format"
  printf 'Audio: codec=%s bitrate=%s\n' "$audio_codec" "$audio_bitrate"
  printf 'Metadata: %s\n' "$metadata_file"
  print_elapsed 'Processing time' "$((SECONDS - file_start))"
  printf '\n'
done

print_elapsed 'Total execution time' "$((SECONDS - script_start))"
