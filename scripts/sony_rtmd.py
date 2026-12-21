#!/usr/bin/env python3
"""Summarise Sony MP4 lens readings. Use --csv for one row per RTMD sample."""
import argparse
import csv
import json
from pathlib import Path
import subprocess
import sys
from decimal import Decimal

LENS = bytes.fromhex("060e2b34 02530101 0c020101 01010000")
FIELDS = {0x8005: "actual_mm", 0x8004: "equivalent_mm", 0x8001: "focus_m"}


def decode(packet):
    # Sony lens local set, followed by a BER length and 16-bit tag/length pairs.
    start = packet.find(LENS)
    values = {}
    if start < 0:
        return values
    i = start + len(LENS)
    length = packet[i]
    i += 1
    if length >= 128:
        n = length & 127
        if not 1 <= n <= 8 or i + n > len(packet):
            raise ValueError("Invalid lens set length")
        length = int.from_bytes(packet[i:i+n], "big")
        i += n
    end = i + length
    if end > len(packet):
        raise ValueError("Incomplete lens set")
    while i < end:
        if i + 4 > end:
            raise ValueError("Incomplete lens tag")
        tag = int.from_bytes(packet[i:i+2], "big")
        size = int.from_bytes(packet[i+2:i+4], "big")
        i += 4
        if i + size > end:
            raise ValueError("Incomplete lens value")
        if tag in FIELDS and size == 2:
            raw = int.from_bytes(packet[i:i+2], "big")
            exponent = int.from_bytes(packet[i:i+2], "big", signed=True) >> 12
            if raw not in (0, 0xffff):
                value = Decimal(raw & 4095).scaleb(exponent)
                if value:
                    values[tag] = value if tag == 0x8001 else value * 1000
        i += size
    return values


def probe(path, selector, entries):
    cmd = ["ffprobe", "-v", "error", "-select_streams", selector,
           "-show_entries", entries, "-of", "json", str(path)]
    return json.loads(subprocess.check_output(cmd))


def number(x):
    return "" if x is None else format(x.normalize(), "f")


def run(path, as_csv):
    streams = probe(path, "d", "stream=index,codec_tag_string,nb_frames")
    tracks = [s for s in streams.get("streams", []) if s.get("codec_tag_string") == "rtmd"]
    if len(tracks) != 1:
        raise ValueError(f"Expected one RTMD stream, found {len(tracks)}")
    stream = tracks[0]
    packets = probe(path, str(stream["index"]), "packet=pts_time,pos,size").get("packets", [])
    if not packets:
        raise ValueError("No RTMD packets")
    writer = csv.writer(sys.stdout, lineterminator="\n")
    if as_csv:
        writer.writerow(["sample", "pts_seconds", *FIELDS.values()])
    stats = {}
    with path.open("rb") as src:
        for index, packet in enumerate(packets):
            size = int(packet["size"])
            if not 0 < size <= 16777216:
                raise ValueError(f"Unexpected packet size at sample {index}")
            src.seek(int(packet["pos"]))
            data = src.read(size)
            if len(data) != size:
                raise ValueError(f"Truncated packet at sample {index}")
            row = decode(data)
            if as_csv:
                writer.writerow([index, packet.get("pts_time", ""),
                                 *(number(row.get(k)) for k in FIELDS)])
            for k, v in row.items():
                count, first, low, high, _ = stats.get(k, (0, v, v, v, v))
                stats[k] = count + 1, first, min(low, v), max(high, v), v
    out = sys.stderr if as_csv else sys.stdout
    print(f"RTMD samples: {len(packets)}", file=out)
    for k, name in FIELDS.items():
        count, *values = stats.get(k, (0,))
        summary = " ".join(f"{label}={number(x)}" for label, x in
                           zip(("first", "min", "max", "last"), values))
        print(f"{name}: {count}/{len(packets)} valid  {summary}", file=out)
    if stream.get("nb_frames", "N/A") != "N/A" and int(stream["nb_frames"]) != len(packets):
        raise ValueError("Packet count differs from the RTMD track header")
    if 0x8005 not in stats:
        raise ValueError("No actual focal lengths decoded")
    if stats[0x8005][0] != len(packets):
        print("Warning: incomplete actual focal length coverage", file=sys.stderr)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("video", type=Path)
    parser.add_argument("--csv", action="store_true", help="write CSV to stdout and summary to stderr")
    args = parser.parse_args()
    try:
        run(args.video.resolve(strict=True), args.csv)
    except (OSError, ValueError, KeyError, IndexError, subprocess.CalledProcessError) as exc:
        sys.exit(f"sony_rtmd: {exc}")
