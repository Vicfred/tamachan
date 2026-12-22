#!/usr/bin/env bash
# Total recording time and frame counts for MP4 files in the current directory.
set -euo pipefail
shopt -s nullglob nocaseglob
export LC_ALL=C

# Read the first video stream, matching the encoding scripts.
# Keep the container duration for the original recording-time totals.
probe_clip() {
  local file=$1 info key value width='' height='' fmt='' frames='' duration=''
  info=$(ffprobe -v error -select_streams v:0 \
    -show_entries stream=width,height,pix_fmt,nb_frames:format=duration \
    -of default=nw=1 "$file")
  while IFS='=' read -r key value; do
    case "$key" in
      width) width=$value ;;
      height) height=$value ;;
      pix_fmt) fmt=$value ;;
      nb_frames) frames=$value ;;
      duration) duration=$value ;;
    esac
  done <<< "$info"

  if [[ ! $width =~ ^[1-9][0-9]*$ || ! $height =~ ^[1-9][0-9]*$ ||
        ! $duration =~ ^[0-9]+([.][0-9]+)?$ ]]; then
    printf 'Missing video dimensions or duration in %s\n' "$file" >&2
    exit 1
  fi

  # Fragmented MP4 files can lack a stored frame count.
  if [[ ! $frames =~ ^[1-9][0-9]*$ ]]; then
    printf 'Counting frames in %s...\n' "$file" >&2
    frames=$(ffprobe -v error -select_streams v:0 -count_frames \
      -show_entries stream=nb_read_frames -of default=nw=1:nk=1 "$file")
    if [[ ! $frames =~ ^[1-9][0-9]*$ ]]; then
      printf 'Cannot determine frame count for %s\n' "$file" >&2
      exit 1
    fi
  fi
  printf '%s %s %s %s %s\n' "$width" "$height" "${fmt:-unknown}" "$frames" "$duration"
}

# Collect everything before printing so a failed probe cannot leave partial totals.
rows=$(
  set -e
  for file in ./*.mp4; do
    [[ -f $file ]] || continue
    probe_clip "$file"
  done | sort -k1,1nr -k2,2nr -k3,3
)

# Ask FFprobe for component depths and chroma plane dimensions once.
# This also handles formats such as p010le without parsing their names.
formats=$(ffprobe -v error -show_pixel_formats -of default=nw=1)
printf '%s\n%s\n%s\n' "$formats" '---' "$rows" | awk '
  function clock(t) {
    return sprintf("%02d:%02d:%02d", int(t/3600), int(t/60)%60, int(t)%60)
  }
  function number(n,   s,out) {
    s=sprintf("%.0f", n)
    while (length(s)>3) {
      out="," substr(s,length(s)-2) out
      s=substr(s,1,length(s)-3)
    }
    return s out
  }
  function line(label,c,b,f,n,t) {
    printf "%-14s %-9s %8s %6d %14s %7.2f%%   %s\n", label,c,b,f,number(n),100*n/total,clock(t)
  }
  BEGIN {
    chroma["00"]="4:4:4"; chroma["10"]="4:2:2"; chroma["11"]="4:2:0"
    chroma["01"]="4:4:0"; chroma["20"]="4:1:1"; chroma["22"]="4:1:0"
  }
  /^---$/ { clips=1; next }
  !clips {
    split($0,a,"=")
    k=a[1]; v=a[2]
    if (k=="name") p=v
    if (k=="nb_components") components=v
    if (k=="log2_chroma_w") w=v
    if (k=="log2_chroma_h") h=v
    if (k=="FLAGS:rgb") rgb=v
    if (k=="bit_depth") {
      sampling[p]=rgb ? "RGB" : (components<3 ? "Mono" : chroma[w h])
      if (!(p in depth)) depth[p]=v "-bit"
      else if (depth[p]!=v "-bit") depth[p]="mixed"
    }
    next
  }
  NF==5 {
    r=$1 "x" $2
    c=sampling[$3] ? sampling[$3] : $3
    b=depth[$3] ? depth[$3] : "unknown"
    if (!(r in files)) resolutions[++nr]=r
    g=r SUBSEP c SUBSEP b
    if (!(g in files)) {
      groups[r,++ng[r]]=g
      subfmt[g]=c; bits[g]=b
    }
    files[g]++; frames[g]+=$4; seconds[g]+=$5
    files[r]++; frames[r]+=$4; seconds[r]+=$5
    if (!(c in cf)) chromas[++nc]=c
    cf[c]++; cn[c]+=$4; ct[c]+=$5
    count++; total+=$4; duration+=$5
  }
  END {
    printf "Files: %d\nTotal: %s\nTotal hours: %.2f\nTotal frames: %s\n", count,clock(duration),duration/3600,number(total)
    if (!count) exit
    printf "\n%-14s %-9s %8s %6s %14s %8s   %s\n","Resolution","Chroma","Depth","Files","Frames","Share","Duration"
    for (i=1;i<=nr;i++) {
      r=resolutions[i]
      for (j=1;j<=ng[r];j++) {
        g=groups[r,j]
        line(j==1 ? r : "",subfmt[g],bits[g],files[g],frames[g],seconds[g])
      }
      if (ng[r]>1) line("  Subtotal","","",files[r],frames[r],seconds[r])
    }
    if (nr>1) {
      print ""
      for (i=1;i<=nc;i++) {
        c=chromas[i]
        line(i==1 ? "All sizes" : "",c,"",cf[c],cn[c],ct[c])
      }
    }
  }
'
