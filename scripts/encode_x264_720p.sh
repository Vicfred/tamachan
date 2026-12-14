#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
shopt -s nullglob

# Run from the directory containing the original .mp4 recordings.
printf 'Video directory: %s\n' "$PWD"

# Record the script start time.
script_start=$SECONDS

### ─── Configuration ──────────────────────────────────────────────────────────

# Video codec:
video_codec="libx264"

# Quality / speed settings:
crf=24            # x264 CRF: lower = better quality, larger files.
                  # 16 = very high fidelity
                  # 18 = higher fidelity
                  # 20 = recommended default
                  # 24 = smaller files
                  # 40 = aggressive compression
                  #
preset="slow"     # The preset controls encoding speed.
                  # Slower presets use more encoding effort.
                  #
                  # slower = slower, higher encoding effort
                  # slow   = recommended default
                  # medium = faster encoding
                  #
                  # CRF values are not equivalent between encoders.
                  # Different presets can produce
                  # different sizes at the same CRF.
                  #
gop_seconds=2     # Target maximum keyframe interval in seconds.
                  # GOP is calculated automatically for each video.
                  #
                  # GOP = round(fps × gop_seconds)
                  #
                  #  24 fps =  48
                  #  30 fps =  60
                  #  60 fps = 120
                  # 120 fps = 240
                  #
                  # Shorter GOP improves seeking.
                  # Longer GOP may improve compression.

# Pixel format:
pixel_format="yuv420p"
                  # Available planar YUV pixel formats:
                  #
                  # Format          Bit depth  Chroma
                  # ---------------------------------
                  # yuv420p          8-bit     4:2:0
                  # yuv420p10le     10-bit     4:2:0
                  # yuv420p12le     12-bit     4:2:0
                  #
                  # yuv422p          8-bit     4:2:2
                  # yuv422p10le     10-bit     4:2:2
                  # yuv422p12le     12-bit     4:2:2
                  #
                  # yuv444p          8-bit     4:4:4
                  # yuv444p10le     10-bit     4:4:4
                  # yuv444p12le     12-bit     4:4:4
                  #
                  # Encoder compatibility:
                  #
                  # Format          SVT   AOM   x264  x265
                  # --------------------------------------
                  # yuv420p         yes   yes   yes   yes
                  # yuv420p10le     yes   yes   yes   yes
                  # yuv420p12le      no   yes    no   yes
                  #
                  # yuv422p          no   yes   yes   yes
                  # yuv422p10le      no   yes   yes   yes
                  # yuv422p12le      no   yes    no   yes
                  #
                  # yuv444p          no   yes   yes   yes
                  # yuv444p10le      no   yes   yes   yes
                  # yuv444p12le      no   yes    no   yes
                  #
                  # SVT  = libsvtav1 (AV1)
                  # AOM  = libaom-av1 (AV1)
                  # x264 = libx264   (H.264/AVC)
                  # x265 = libx265   (H.265/HEVC)
                  #
                  # Actual support depends on the encoder build,
                  # library version and selected codec profile.
                  #
                  # Bit depth:
                  #  8-bit =  256 possible values per component
                  # 10-bit = 1024 possible values per component
                  # 12-bit = 4096 possible values per component
                  #
                  # Chroma subsampling:
                  # 4:2:0 = half horizontal and vertical chroma
                  #         resolution.
                  # 4:2:2 = half horizontal chroma resolution.
                  # 4:4:4 = full chroma resolution.
                  #
                  # Pixel format notation:
                  # yuv = YCbCr colour components
                  # p   = planar component storage
                  # le  = little-endian sample storage
                  #
                  # Increasing bit depth:
                  # 8-bit -> 10-bit or 12-bit
                  # 10-bit -> 12-bit
                  #
                  # Can improve compression efficiency.
                  # Can reduce encoding artefacts and banding.
                  # Cannot recover missing source information.
                  #
                  # Decreasing bit depth:
                  # 12-bit -> 10-bit or 8-bit
                  # 10-bit -> 8-bit
                  #
                  # Reduces tonal precision.
                  # May introduce banding and quantisation errors.
                  # Dithering can mitigate visible banding.
                  #
                  # Increasing chroma resolution:
                  # 4:2:0 -> 4:2:2 or 4:4:4
                  # 4:2:2 -> 4:4:4
                  #
                  # Interpolates missing chroma samples.
                  # Cannot recover original colour detail.
                  #
                  # Decreasing chroma resolution:
                  # 4:4:4 -> 4:2:2 or 4:2:0
                  # 4:2:2 -> 4:2:0
                  #
                  # Permanently discards chroma information.
                  # May improve compression efficiency.
                  # May reduce colour detail around sharp edges.
                  #
                  # Preserving the source pixel format:
                  # Preserves bit depth and chroma resolution.
                  # Does not imply lossless compression.
                  #
                  # HDR and SDR:
                  # Bit depth and dynamic range are independent.
                  # 10-bit and 12-bit can represent SDR or HDR.
                  # Increasing bit depth does not create HDR.
                  # Reducing bit depth does not perform tone mapping.
                  # Avoid converting HDR recordings to 8-bit.
                  #
                  # Recommended formats:
                  # yuv420p     = maximum playback compatibility
                  # yuv420p10le = general-purpose compression
                  # yuv422p10le = 10-bit camera footage
                  # yuv444p10le = full-chroma source footage
                  #
                  # Prefer preserving the source chroma resolution
                  # when retaining colour detail is important.
                  #
                  # Higher bit depths and chroma resolutions may
                  # reduce hardware decoding compatibility.
                  #
                  # Spatial resolution remains unchanged.
                  # No resizing is performed.

# H.264 profile:
video_profile="main"
                  # Main supports B-frames and CABAC.
                  # Let x264 choose the level for the actual frame rate.

# Resolution:
# Fit landscape footage within 1280x720 and portrait within 720x1280.
# Use the display aspect ratio (dar) to avoid stretching or cropping.
# Round to even dimensions for 4:2:0 and output square pixels.
# 16:9 = 1280x720, 9:16 = 720x1280, 4:3 = 960x720.
video_filter="scale=w='2*round(min(if(gte(dar,1),1280,720),if(gte(dar,1),720,1280)*dar)/2)'"
video_filter+=":h='2*round(min(if(gte(dar,1),720,1280),if(gte(dar,1),1280,720)/dar)/2)'"
video_filter+=":flags=lanczos,setsar=1"

# Frame rate:
# Preserve original presentation timestamps and frames.
# Do not specify -r or an fps filter.
# Ordinary 120 fps recordings retain their original frame rate.
# S&Q recordings retain their slow-motion playback timing.

# Audio settings:
audio_codec="aac"
audio_bitrate="128k"
audio_opts=(-profile:a aac_low -ac 2 -ar 48000)
                  # AAC Low Complexity (AAC-LC) for MP4 playback.
                  # Encode each available audio track in stereo at 48 kHz.
                  # Bitrates are targets per audio track, not per channel.
                  #
                  #  64k = low bitrate, suitable for speech
                  #  80k = compact speech recordings
                  #  96k = basic stereo quality
                  # 112k = reasonable stereo quality
                  # 128k = smaller stereo files
                  # 160k = good stereo quality
                  # 192k = recommended default for stereo
                  # 224k = very good stereo quality
                  # 256k = higher bitrate for music
                  # 288k = high-quality stereo
                  # 320k = usually unnecessary for stereo
                  #
                  # Mono sources are upmixed to stereo.
                  # Multichannel sources are downmixed to stereo.
                  # The encoder targets the configured average bitrate.

# Preserve capture metadata on every encode. The original ExifTool
# report also retains repeated samples from timed metadata tracks.
output_dir="compressed_x264_720p"

encoders=$(ffmpeg -hide_banner -encoders)
for encoder in "$video_codec" "$audio_codec"; do
  if ! awk -v name="$encoder" '$2 == name { found=1 } END { exit !found }' \
    <<< "$encoders"; then
    printf 'ERROR: FFmpeg does not support %s.\n' "$encoder" >&2
    exit 1
  fi
done
if ! command -v exiftool >/dev/null; then
  printf 'ERROR: ExifTool is required for MP4 metadata.\n' >&2
  exit 1
fi

mkdir -p -- "$output_dir"

# Keep unfinished files in a private directory on the destination filesystem.
work_dir=""
cleanup() {
  if [[ -n $work_dir ]]; then
    rm -rf -- "$work_dir"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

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
  local pattern='^([0-9]{4})[:-]([0-9]{2})[:-]([0-9]{2})[T ]([0-9]{2}:[0-9]{2}:[0-9]{2})(\.[0-9]+)?(Z|[+-][0-9]{2}:?[0-9]{2})$'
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
    stamp="${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]}T${BASH_REMATCH[4]}${BASH_REMATCH[5]}$zone"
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
  '-XMP-dc:Creator<Creator'
  '-XMP-dc:Rights<Copyright'
  '-XMP-dc:Rights<XMP-dc:Rights'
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

# Only the temporary MP4 is edited. The source stays read-only.
write_metadata() {
  local source=$1 target=$2 actual
  local -a opts=(-q -api LargeFileSupport=1 -api QuickTimeUTC=0
                 -TagsFromFile "$source" "${capture_tags[@]}")
  # Explicit date assignments go last so capture tags cannot override
  # the UTC header or the camera's local date and numeric offset.
  if [[ -n $local_time ]]; then
    opts+=("-Keys:CreationDate=$local_time"
           "-XMP-exif:DateTimeOriginal=$local_time"
           "-ItemList:ContentCreateDate=$local_time")
  fi
  exiftool "${opts[@]}" -overwrite_original "$target"

  # Verify the file before publishing it under its final name.
  if [[ -n $creation_time ]]; then
    actual=$(probe_creation_time "$target")
    if [[ -z $actual || $(date -u --date="$actual" +%FT%TZ) != "$creation_time" ]]; then
      printf 'ERROR: UTC recording time did not survive in %s.\n' "$target" >&2
      exit 1
    fi
  fi
  if [[ -n $local_time ]]; then
    actual=$(exiftool -api LargeFileSupport=1 -n -s3 -Keys:CreationDate "$target")
    if [[ ${actual:0:4}-${actual:5:2}-${actual:8:2}T${actual:11} != "$local_time" ]]; then
      printf 'ERROR: Expected local time %s but found %s.\n' "$local_time" "$actual" >&2
      exit 1
    fi
  fi
  touch -m -r "$source" -- "$target"
}

# Preserve the original naming convention and skip completed encodes.
for video_file in ./*.mp4; do
  [[ -f $video_file ]] || continue
  base="${video_file#./}"
  base="${base%.mp4}"
  output_file="$output_dir/$base.mp4"
  metadata_file="$output_dir/$base.metadata.txt"
  file_start=$SECONDS

  # Keep the full readable report even for a previously encoded clip.
  if [[ ! -s $metadata_file ]]; then
    printf 'Extracting metadata: %s\n' "$video_file"
    work_dir=$(mktemp -d "$output_dir/.metadata.XXXXXXXX")
    exiftool -api LargeFileSupport=1 -ee -G1 -a -s "$video_file" \
      > "$work_dir/report.txt"
    mv -- "$work_dir/report.txt" "$metadata_file"
    rmdir -- "$work_dir"
    work_dir=""
  fi

  if [[ -e $output_file ]]; then
    printf 'Skipping existing file: %s\n\n' "$output_file"
    continue
  fi

  read_dates "$video_file"
  work_dir=$(mktemp -d "$output_dir/.encode.XXXXXXXX")
  temporary_file="$work_dir/video.mp4"

  # Let FFmpeg build the new container. Restore the original metadata
  # with ExifTool after encoding, before the final rename.
  file_metadata_opts=(-map_metadata -1)
  if [[ -n $creation_time ]]; then
    file_metadata_opts+=(-metadata "creation_time=$creation_time")
  fi

  # ── Calculate GOP from the original frame rate ────────────────────────
  #
  # FFprobe returns the average frame rate as a rational number.
  # For example, 30000/1001 corresponds to approximately 29.97 fps.
  #
  # Round to the nearest integer number of frames.
  #
  frame_rate=$(ffprobe -v error \
    -select_streams v:0 \
    -show_entries stream=avg_frame_rate \
    -of default=noprint_wrappers=1:nokey=1 \
    "$video_file")

  gop=$(awk -F/ -v seconds="$gop_seconds" '
    $1 > 0 && $2 > 0 {
      gop = int(($1 / $2) * seconds + 0.5)
      print (gop < 1 ? 1 : gop)
      exit
    }
    { exit 1 }
    END { if (NR == 0) exit 1 }
  ' <<< "$frame_rate")

  # ── Encode video/audio with FFmpeg ─────────────────────────────────────
  #
  # Input:
  #   Lowercase .mp4 recordings
  #
  # Output:
  #   MP4 with fast start for progressive playback
  #   Encode to a temporary file first.
  #   Rename only after successful completion.
  #
  # Video:
  #   Codec: libx264
  #   CRF: configured above
  #   Preset: configured above
  #   Maximum GOP length: configured above
  #   Constant rate factor mode
  #   Pixel format: configured above
  #   Resolution: fit within 1280x720 or 720x1280
  #   Frame rate: original timestamps preserved
  #   Lanczos scaling, no frame interpolation
  #
  # Audio:
  #   Codec: AAC-LC
  #   Bitrate: configured above
  #   Stereo, 48 kHz
  #
  # Metadata:
  #   Embed capture tags and the original timestamp when available.
  #   Exclude unsupported proprietary data streams.
  #   Save original camera metadata in a separate sidecar.
  #
  printf "Encoding: %s\n" "$video_file"

  ffmpeg -hide_banner -n -i "$video_file" \
    -map 0:v:0 \
    -map '0:a?' \
    "${file_metadata_opts[@]}" \
    -c:v "$video_codec" \
    -crf "$crf" \
    -preset "$preset" \
    -g "$gop" \
    -profile:v "$video_profile" \
    -vf "$video_filter" \
    -pix_fmt "$pixel_format" \
    -fps_mode passthrough \
    -enc_time_base:v demux \
    -max_interleave_delta 0 \
    -c:a "$audio_codec" \
    -b:a "$audio_bitrate" \
    "${audio_opts[@]}" \
    -movflags +faststart \
    "$temporary_file"

  # Frame rate:
  # Preserve original presentation timestamps and frames.
  # Do not specify -r or an fps filter.
  #
  # -fps_mode passthrough:
  #   Pass each frame with its original presentation timestamp.
  #
  # -enc_time_base:v demux:
  #   Use the original input stream's time base for encoding.
  #   Prevent timestamp quantisation to the nominal frame rate.
  #   Particularly important for variable frame rate recordings.
  #
  # Embed the original capture metadata and verify dates before publishing.
  write_metadata "$video_file" "$temporary_file"
  mv -- "$temporary_file" "$output_file"
  rmdir -- "$work_dir"
  work_dir=""

  # ── Encoding summary ──────────────────────────────────────────────────
  printf "Encoded '%s' -> '%s'\n" \
    "$video_file" "$output_file"

  printf "Video: codec=%s crf=%s preset=%s gop=%s pix_fmt=%s\n" \
    "$video_codec" "$crf" "$preset" "$gop" \
    "$pixel_format"

  printf "Audio: codec=%s bitrate=%s\n" \
    "$audio_codec" "$audio_bitrate"

  printf "Metadata: %s\n" "$metadata_file"

  # ── Individual execution time ─────────────────────────────────────────
  file_elapsed=$((SECONDS - file_start))

  printf "Processing time: %02d:%02d:%02d (HH:MM:SS)\n\n" \
    "$((file_elapsed / 3600))" \
    "$(((file_elapsed % 3600) / 60))" \
    "$((file_elapsed % 60))"

done

# ── Total execution time ──────────────────────────────────────────────────────
total_elapsed=$((SECONDS - script_start))

printf "\nTotal execution time: %02d:%02d:%02d (HH:MM:SS)\n" \
  "$((total_elapsed / 3600))" \
  "$(((total_elapsed % 3600) / 60))" \
  "$((total_elapsed % 60))"
