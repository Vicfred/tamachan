#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

# Allow globs to vanish if nothing matches.
shopt -s nullglob

# Run from the recordings directory or pass its path as the only argument.
# The script and any symlink to it can live anywhere.
if (( $# > 1 )); then
  printf 'Usage: %s [video-directory]\n' "${0##*/}" >&2
  exit 2
fi
if (( $# == 1 )); then
  CDPATH='' cd -- "$1" || exit 1
fi
printf 'Video directory: %s\n' "$PWD"

# Record the script start time.
script_start=$SECONDS

### ─── Configuration ──────────────────────────────────────────────────────────

# Video codec: H.265/HEVC.
video_codec="libx265"

# Quality / speed settings:
crf=20            # x265 CRF: lower = better quality, larger files.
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
pixel_format="yuv420p10le"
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
                  # Pixel format alone does not change frame dimensions.
                  # Spatial resizing is configured separately below.

# Resolution: qHD (quarter Full HD, 540p).
# Fit landscape footage within 960x540 and portrait within 540x960.
# Use the display aspect ratio (dar) to avoid stretching or cropping.
# Round to even dimensions for 4:2:0 or 4:2:2 and output square pixels.
# 16:9 = 960x540, 9:16 = 540x960, 4:3 = 720x540.
# Smaller sources may be upscaled, as in the x264 qHD script.
video_filter="scale=w='2*round(min(if(gte(dar,1),960,540),if(gte(dar,1),540,960)*dar)/2)'"
video_filter+=":h='2*round(min(if(gte(dar,1),540,960),if(gte(dar,1),960,540)/dar)/2)'"
video_filter+=":flags=lanczos,setsar=1"

# Frame rate:
# Preserve original presentation timestamps and frames.
# Do not specify -r or an fps filter.
# Ordinary 120 fps recordings retain their original frame rate.
# S&Q recordings retain their slow-motion playback timing.

# Audio settings:
audio_codec="aac"
audio_bitrate="192k"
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

# MP4 container settings:
container_opts=(-tag:v hvc1 -movflags +faststart)
                  # hvc1 = HEVC sample entry for wider compatibility.
                  # faststart moves the moov atom before media data
                  # for progressive playback.
                  # HEVC with AAC-LC in MP4 offers broad playback
                  # compatibility, subject to device HEVC support.

# Metadata preservation during encoding:
# Disable automatic global metadata copying to avoid carrying over
# obsolete Sony XAVC container tags into the encoded MP4.
# The original creation timestamp is copied explicitly below.
metadata_opts=(-map_metadata -1)

# Original metadata sidecar:
save_metadata=true
                  # Extract metadata from the ORIGINAL mp4.
                  # Save it separately as a plain-text file.
                  #
                  # ExifTool extracts available camera information:
                  # - Recording dates and timestamps
                  # - Camera manufacturer and model
                  # - Lens information
                  # - Aperture, shutter speed and ISO
                  # - Focal length
                  # - GPS coordinates (when available)
                  # - Sony RTMD metadata (when accessible)
                  #
                  # -ee extracts embedded metadata.
                  # -G1 displays metadata group names.
                  # -a preserves duplicate tag names.
                  # -s uses short machine-readable tag names.
                  #
                  # The sidecar is a textual metadata report.
                  # It does not preserve original binary data tracks.
                  # Extensive RTMD data can produce large text files.

# Output directory:
output_dir="compressed_x265_540p"
mkdir -p "$output_dir"

### ────────────────────────────────────────────────────────────────────────────

# Remove an incomplete temporary encode on exit.
# This includes normal errors and interruptions.
temporary_file=""

cleanup() {
  if [[ -n "$temporary_file" ]]; then
    rm -f -- "$temporary_file"
  fi
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Verify that FFmpeg supports libx265 and AAC.
# FFmpeg can return success for an unknown encoder with -h,
# so check the registered encoder names instead.
encoder_list=$(ffmpeg -hide_banner -encoders)
for encoder in "$video_codec" "$audio_codec"; do
  if ! awk -v name="$encoder" '
    $2 == name { found = 1 }
    END { exit !found }
  ' <<< "$encoder_list"; then
    printf "ERROR: FFmpeg does not support %s.\n" "$encoder" >&2
    exit 1
  fi
done

# Verify that ExifTool is available when enabled.
if [[ "$save_metadata" == true ]]; then
  if ! command -v exiftool >/dev/null 2>&1; then
    printf "ERROR: ExifTool is not installed.\n" >&2
    exit 1
  fi
fi

# Process only lowercase .mp4 input files.
for video_file in *.mp4; do

  # Preserve the original basename.
  base="${video_file%.mp4}"

  # Always output MP4.
  output_file="$output_dir/${base}.mp4"

  # Use a temporary MP4 during encoding.
  temporary_file="$output_dir/${base}.partial.mp4"

  # Store original metadata separately.
  metadata_file="$output_dir/${base}.metadata.txt"

  # Record the start time for this video.
  file_start=$SECONDS

  # ── Extract original metadata sidecar ─────────────────────────────────
  #
  # Extract metadata directly from the original mp4.
  # This is independent of the video encoding operation.
  #
  # Existing metadata sidecars are not overwritten.
  # Missing sidecars are generated even when the MP4 exists.
  #
  if [[ "$save_metadata" == true ]]; then

    if [[ -s "$metadata_file" ]]; then
      printf "Metadata already exists: %s\n" "$metadata_file"
    else
      printf "Extracting metadata: %s\n" "$video_file"

      # Write to a temporary file first.
      metadata_tmp="${metadata_file}.tmp"

      if exiftool \
        -ee \
        -G1 \
        -a \
        -s \
        "$video_file" > "$metadata_tmp"; then

        mv -- "$metadata_tmp" "$metadata_file"

        printf "Metadata saved: %s\n" "$metadata_file"
      else
        rm -f -- "$metadata_tmp"
        printf "ERROR: Metadata extraction failed: %s\n" \
          "$video_file" >&2
        exit 1
      fi
    fi

  fi

  # ── Skip existing encodes ─────────────────────────────────────────────
  #
  # Only completed encodes receive the final MP4 filename.
  # Temporary files are never considered completed encodes.
  #
  if [[ -e "$output_file" ]]; then
    printf "Skipping existing file: %s\n\n" "$output_file"
    temporary_file=""
    continue
  fi

  # ── Remove incomplete previous encodes ────────────────────────────────
  #
  # A previous run may have been interrupted.
  # Remove its temporary MP4 before restarting the encode.
  #
  if [[ -e "$temporary_file" ]]; then
    printf "Removing incomplete encode: %s\n" \
      "$temporary_file"

    rm -f -- "$temporary_file"
  fi

  # ── Extract original creation timestamp ───────────────────────────────
  # Preserve the UTC recording date without copying obsolete
  # container tags.
  # The complete original metadata is available in the sidecar.
  creation_time=$(ffprobe -v error \
    -show_entries format_tags=creation_time \
    -of default=noprint_wrappers=1:nokey=1 \
    "$video_file")

  file_metadata_opts=("${metadata_opts[@]}")

  if [[ -n "$creation_time" ]]; then
    file_metadata_opts+=(
      -metadata "creation_time=$creation_time"
    )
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
  #   MP4 (ISO Base Media File Format)
  #   Fast start enabled for progressive playback.
  #   Encode to a temporary file first.
  #   Rename only after successful completion.
  #
  # Video:
  #   Codec: libx265 (H.265/HEVC)
  #   Sample entry: hvc1
  #   CRF: configured above
  #   Preset: configured above
  #   Maximum GOP length: configured above
  #   Constant rate factor mode
  #   Pixel format: configured above
  #   Resolution: fit within 960x540 or 540x960
  #   Frame rate: original timestamps preserved
  #   Lanczos scaling, no frame interpolation
  #
  # Audio:
  #   Codec: AAC-LC
  #   Bitrate: target configured above (192 kbps by default)
  #   Channels: stereo (2)
  #   Sample rate: 48 kHz
  #
  # Metadata:
  #   Preserve original creation timestamp when available.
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
    -vf "$video_filter" \
    -pix_fmt "$pixel_format" \
    -fps_mode passthrough \
    -enc_time_base:v demux \
    -max_interleave_delta 0 \
    -c:a "$audio_codec" \
    -b:a "$audio_bitrate" \
    "${audio_opts[@]}" \
    "${container_opts[@]}" \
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
  # MP4 stores timestamps using each track's timescale.
  # The muxer may rescale or round timestamps to that timescale.
  # Frame reordering and timestamp offsets may also affect DTS.
  # Exact source timestamp representation is not guaranteed.

  # ── Finalise completed encode ─────────────────────────────────────────
  #
  # This executes only if FFmpeg exits successfully.
  # The rename is atomic when both files are on the same filesystem.
  # The final MP4 filename indicates a completed encode.
  #
  mv -- "$temporary_file" "$output_file"

  # Clear the temporary filename after successful completion.
  temporary_file=""

  # ── Encoding summary ──────────────────────────────────────────────────
  printf "Encoded '%s' -> '%s'\n" \
    "$video_file" "$output_file"

  printf "Video: codec=%s crf=%s preset=%s gop=%s pix_fmt=%s\n" \
    "$video_codec" "$crf" "$preset" "$gop" \
    "$pixel_format"

  printf "Audio: codec=%s bitrate=%s\n" \
    "$audio_codec" "$audio_bitrate"

  if [[ "$save_metadata" == true ]]; then
    printf "Metadata: %s\n" "$metadata_file"
  fi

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
