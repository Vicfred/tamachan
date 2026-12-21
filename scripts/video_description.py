#!/usr/bin/env python3
"""Print a YouTube description from a local recording. Requires ffprobe.
ExifTool reads camera, lens and exposure metadata. Sony RTMD readings come
from sony_rtmd.py (beside this script, in your home directory or set via
SONY_RTMD), falling back to a matching .metadata.txt encoder report.
First and last refer to the first and last valid readings for each field.
Effective crop factor is the 35 mm equivalent divided by the actual focal
length in the same sample. Small differences can reflect rounding.
"""
import argparse
import csv
import json
import os
import re
import shutil
import subprocess
import sys
import xml.etree.ElementTree as ET
from dataclasses import dataclass
from decimal import Decimal
from fractions import Fraction
from pathlib import Path
from typing import Optional


EXPOSURE = ("FNumber", "ExposureTime", "ISO")


LENS_FIELDS = {
    "actual_mm": ("Focal length", "mm"),
    "equivalent_mm": ("35 mm equivalent", "mm"),
    "focus_m": ("Focus distance", "m"),
}


@dataclass
class Readings:
    count: int = 0
    first: Optional[Decimal] = None
    low: Optional[Decimal] = None
    high: Optional[Decimal] = None
    last: Optional[Decimal] = None

    def add(self, raw):
        if not raw:
            return
        if not re.fullmatch(r"[0-9]+(?:\.[0-9]+)?", raw):
            raise ValueError("Invalid RTMD measurement")
        value = Decimal(raw)
        if value > 0:
            self.record(value)
            return value

    def record(self, value):
        if not self.count:
            self.first = self.low = self.high = value
        self.count += 1
        self.last = value
        self.low = min(self.low, value)
        self.high = max(self.high, value)

    def compact(self, unit):
        # Show both extrema when a zoom reverses direction mid-shot.
        if self.low == self.high:
            return f"{self.low} {unit}"
        if self.first == self.last:
            return f"{self.low}–{self.high} {unit} (starts and ends at {self.first} {unit})"
        text = f"{self.first} → {self.last} {unit}"
        if {self.first, self.last} != {self.low, self.high}:
            text += f" (range {self.low}–{self.high} {unit})"
        return text


def lens_summary(lines, *, report=False):
    """Stream the helper's CSV or the identical section in an encoder report."""
    if report:
        for line in lines:
            if line.strip() == "[SonyRTMD] Lens samples v1":
                break
        else:
            return None
    reader = csv.reader(lines)
    if next(reader, None) != ["sample", "pts_seconds", *LENS_FIELDS]:
        raise ValueError("Missing Sony RTMD CSV header")
    readings = {name: Readings() for name in LENS_FIELDS}
    readings["crop_factor"] = Readings()
    total = 0
    for row in reader:
        if report and row == ["[SonyRTMD] End lens samples v1"]:
            break
        if len(row) != 5 or row[0] != str(total):
            raise ValueError("Unexpected Sony RTMD sample")
        # Only pair measurements from this sample. Independent minima
        # and maxima can come from different points during a zoom.
        actual = readings["actual_mm"].add(row[2])
        equivalent = readings["equivalent_mm"].add(row[3])
        readings["focus_m"].add(row[4])
        if actual and equivalent:
            readings["crop_factor"].record(equivalent / actual)
        total += 1
    else:
        if report:
            raise ValueError("Incomplete Sony RTMD report")
    if not total:
        raise ValueError("Empty Sony RTMD sample table")
    return total, readings


def read_lens(path, streams):
    if any(s.get("codec_tag_string") == "rtmd" for s in streams):
        override = os.environ.get("SONY_RTMD")
        helper = (Path(override).expanduser() if override else
                  Path(__file__).resolve().with_name("sony_rtmd.py"))
        if not override and not helper.is_file():
            helper = Path.home() / "sony_rtmd.py"
        try:
            if not helper.is_file():
                raise FileNotFoundError("Place sony_rtmd.py beside this script or in your home directory")
            # Keep the helper's diagnostic output out of the YouTube description.
            cmd = [sys.executable, str(helper.resolve()), "--csv", str(path)]
            with subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                  text=True, encoding="utf-8") as proc:
                summary = lens_summary(proc.stdout)
            if proc.returncode:
                raise ValueError("sony_rtmd.py could not validate the lens readings")
            return summary
        except (OSError, ValueError, csv.Error) as exc:
            print(f"RTMD: {exc}", file=sys.stderr)

    # Matching reports retain the original readings even after transcoding.
    report = path.with_suffix(".metadata.txt")
    if report.is_file():
        try:
            with report.open(encoding="utf-8", errors="replace") as lines:
                return lens_summary(lines, report=True)
        except (OSError, ValueError, csv.Error) as exc:
            print(f"RTMD report: {exc}", file=sys.stderr)
    return None


def show_lens(summary, detailed):
    total, readings = summary
    if detailed:
        print(f"RTMD samples: {total}")
    fields = {**LENS_FIELDS, "crop_factor": ("Effective crop factor", "×")}
    for name, (label, unit) in fields.items():
        series = readings[name]
        coverage = f"{series.count}/{total} valid"
        if detailed:
            values = ""
            if series.count:
                fmt = ".3f" if name == "crop_factor" else ""
                values = (f"  first={series.first:{fmt}} min={series.low:{fmt}}"
                          f" max={series.high:{fmt}} last={series.last:{fmt}}")
            print(f"{name}: {coverage}{values}")
        elif series.count:
            note = f" ({coverage})" if series.count != total else ""
            if name == "crop_factor":
                low, high = f"{series.low:.3f}", f"{series.high:.3f}"
                value = low if low == high else f"{low}–{high}"
                print(f"{label}: {value}×{note}")
            else:
                print(f"{label}: {series.compact(unit)}{note}")


def read_samples(lines, tags):
    """Group Sony timed tags before comparing complete exposure settings."""
    tracks = {}
    pattern = re.compile(r"\[([^]]+)\]\s+(\w+)\s*:\s*(.+)")
    for line in lines:
        match = pattern.match(line)
        if not match:
            continue
        group, key, value = match.groups()
        value = value.strip()
        if key in ("Model", "LensModel"):
            tags.setdefault("DeviceModelName" if key == "Model" else "LensModelName", value)
            continue
        if key in ("DeviceModelName", "LensModelName"):
            tags.setdefault(key, value)
            continue
        if key not in (*EXPOSURE, "SampleTime", "WhiteBalance", "FocalLength"):
            continue
        parts = group.split(":")
        track = next((x for x in parts if re.fullmatch(r"Track\d+", x)), None)
        if not track:
            continue
        doc = next((int(x[3:]) for x in parts if re.fullmatch(r"Doc\d+", x)), 0)
        # ExifTool can emit all timestamps before any exposure values.
        rows = tracks.setdefault(track, {})
        rows.setdefault(doc, {})[sys.intern(key)] = value if key == "SampleTime" else sys.intern(value)

    def coverage(rows):
        return sum(any(k in row for k in EXPOSURE) for row in rows.values())

    rows = max(tracks.values(), key=coverage, default={})
    for doc in sorted(rows):
        row = rows[doc]
        for key in ("WhiteBalance", "FocalLength"):
            if key in row:
                tags.setdefault(key, row[key])
        yield row


def exposure_changes(samples):
    state = {}
    changes = []
    for sample in samples:
        update = {k: sample[k] for k in EXPOSURE if k in sample}
        if not update or all(state.get(k) == v for k, v in update.items()):
            continue
        state.update(update)
        changes.append((sample.get("SampleTime"), state.copy()))

    # Keep both endpoints and any untimed changes. Suppress brief
    # intermediate steps during a ramp, then merge identical neighbours.
    result = []
    for i, (time, setting) in enumerate(changes):
        if 0 < i < len(changes) - 1:
            try:
                duration = float(changes[i + 1][0]) - float(time)
                if 0 < duration < 0.5 - 1e-9:
                    continue
            except (ValueError, TypeError):
                pass
        if not result or result[-1][1] != setting:
            result.append((time, setting))
    return result


def timestamp(raw):
    if raw is None:
        return ""
    try:
        seconds = Fraction(0)
        for part in raw.split(":"):
            seconds = seconds * 60 + Fraction(part)
        if seconds < 0:
            return ""
    except (ValueError, ZeroDivisionError):
        return ""
    minutes, ms = divmod(round(seconds * 1000), 60000)
    hours, minutes = divmod(minutes, 60)
    prefix = f"{hours}:" if hours else ""
    return f"{prefix}{minutes:02}:{ms // 1000:02}.{ms % 1000:03}"


def show_settings(tags):
    initial = [prefix + tags[key] for key, prefix in
               (("FocalLength", ""), ("WhiteBalance", "WB ")) if tags.get(key)]
    if initial:
        print("First reported:", " · ".join(initial))
    changes = tags.get("changes", [])
    if len(changes) > 1:
        print("Exposure changes (including initial settings)")
    for index, (time, state) in enumerate(changes, 1):
        values = [prefix + state[key] + suffix for key, prefix, suffix in
                  (("FNumber", "f/", ""), ("ExposureTime", "", " s"),
                   ("ISO", "ISO ", "")) if key in state]
        label = "Exposure:" if len(changes) == 1 else (timestamp(time) or f"{index}.")
        print(label, " · ".join(values))


def optics(path):
    tags = {}
    for suffix in ("M01.XML", "M01.xml", "m01.xml", ".XML", ".xml"):
        xml = path.with_name(path.stem + suffix)
        if xml.is_file():
            root = ET.parse(xml)
            for node in root.iter():
                name = node.tag.split("}")[-1]
                if name in ("Device", "Lens") and node.get("modelName"):
                    tags[name + "ModelName"] = node.get("modelName")
            break
    keys = ["DeviceModelName", "LensModelName", "Model", "LensModel"]
    keys += ["FNumber", "ExposureTime", "ISO", "WhiteBalance", "FocalLength"]
    if shutil.which("exiftool"):
        cmd = ["exiftool", "-G1:3", "-s", "-a", "-ee", "-SampleTime#"]
        cmd.extend("-" + k for k in keys)
        with subprocess.Popen(cmd + [str(path)], stdout=subprocess.PIPE,
                              text=True, errors="replace") as proc:
            tags["changes"] = exposure_changes(read_samples(proc.stdout, tags))
        if proc.returncode:
            print("ExifTool could not read all metadata.", file=sys.stderr)
    else:
        print("Install ExifTool for timed settings.", file=sys.stderr)
    if not tags.get("LensModelName"):
        print("Lens model unavailable. Check the original MP4 and matching M01.XML.", file=sys.stderr)
    return tags


def describe(tags, streams, summary=None, detailed=False):
    v = next((s for s in streams if s["codec_type"] == "video"
              and not s.get("disposition", {}).get("attached_pic")), None)
    if not v:
        raise ValueError("No video stream found")
    cameras = {"ILCE-7RM5": "Sony α7R V", "ILCE-6700": "Sony α6700"}
    model = tags.get("DeviceModelName")
    if model:
        print("Camera:", cameras.get(model, model))
    if tags.get("LensModelName"):
        print("Lens:", tags["LensModelName"])
    if summary:
        show_lens(summary, detailed)
        if summary[1]["actual_mm"].count:
            tags = tags.copy()
            tags.pop("FocalLength", None)
    show_settings(tags)
    w, h = v["width"], v["height"]
    size = {(7680, 4320): "8K UHD", (3840, 2160): "4K UHD",
            (1920, 1080): "Full HD"}.get((w, h))
    video = [f"{w} × {h}" + (f" ({size})" if size else "")]
    for key in ("avg_frame_rate", "r_frame_rate"):
        try:
            rate = float(Fraction(v.get(key, "0")))
        except (ValueError, ZeroDivisionError):
            continue
        if rate > 0:
            video.append(f"{rate:.3f}".rstrip("0").rstrip(".") + " fps")
            break
    codec = v["codec_name"]
    fmt = [{"hevc": "HEVC", "h264": "H.264"}.get(codec, codec.upper())]
    if v.get("profile"):
        fmt[0] += " " + v["profile"]
    pix = v.get("pix_fmt", "")
    match = re.fullmatch(r"yuva?j?(420|422|444)p(\d+)?(?:le|be)?", pix)
    if match:
        fmt += [(match[2] or "8") + "-bit", ":".join(match[1])]
    elif pix:
        fmt.append(pix)
    if all(v.get(k) == "bt709" for k in ("color_space", "color_transfer", "color_primaries")):
        fmt.append("Rec. 709")
    if v.get("bit_rate"):
        fmt.append(f"{int(v['bit_rate']) / 1e6:.2f} Mbps")
    print("Video:", " · ".join(video))
    print("Encoding:", " · ".join(fmt))
    for a in streams:
        if a["codec_type"] != "audio":
            continue
        codec = a["codec_name"]
        audio = ["Linear PCM" if re.match(r"pcm_[suf]\d+", codec) else codec.upper()]
        if a.get("bits_per_sample"):
            audio.append(f"{a['bits_per_sample']}-bit")
        if a.get("sample_rate"):
            audio.append(f"{int(a['sample_rate']) / 1000:g} kHz")
        if a.get("channels"):
            audio.append(a.get("channel_layout") or f"{a['channels']} channels")
        print("Audio:", " · ".join(audio))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("video", type=Path)
    parser.add_argument("--rtmd-details", action="store_true",
                        help="show sample counts and first/min/max/last for lens readings and crop factor")
    args = parser.parse_args()
    path = args.video.resolve(strict=True)
    data = subprocess.check_output(["ffprobe", "-v", "error", "-show_streams",
                                    "-of", "json", str(path)])
    streams = json.loads(data)["streams"]
    describe(optics(path), streams, read_lens(path, streams), args.rtmd_details)


if __name__ == "__main__":
    try:
        main()
    except (OSError, subprocess.CalledProcessError, ET.ParseError, ValueError) as exc:
        sys.exit(str(exc))
