#!/usr/bin/env python3
"""Balance recordings in the current directory across encoding jobs.

Requires Python 3, FFprobe and GNU mv on Linux.
Run in a directory of similarly sized frames and similar source material.
Only top-level lowercase .mp4 files are processed, as in encode_aom.sh.
Each MP4 travels with its M01.xml sidecar (any XML extension case).

  distribute_videos.py                         # preview four magi jobs + megumi
  distribute_videos.py --apply                 # move into fresh batch1..batch5
  distribute_videos.py --weights 1 1 1 1       # magi only
  distribute_videos.py --weights 1 1 0.8 --apply

Weights are relative encoding fps per job, in batch order. The default
0.76 is an initial estimate for megumi, not a measurement of the new preset.
This script only distributes files locally. It never starts or uploads jobs.
"""

import argparse
import math
import os
from pathlib import Path
import signal
import subprocess
import sys
from typing import NamedTuple


class Clip(NamedTuple):
    video: Path
    xml: Path
    frames: int


def frame_count(video):
    for field, options in (("nb_frames", []), ("nb_read_frames", ["-count_frames"])):
        cmd = ["ffprobe", "-v", "error", "-select_streams", "V:0", *options,
               "-show_entries", f"stream={field}", "-of", "default=nw=1:nk=1",
               "-i", str(video.absolute())]
        result = subprocess.run(cmd, stdout=subprocess.PIPE, text=True, check=True)
        count = result.stdout.strip()
        if count.isdecimal() and int(count) > 0:
            return int(count)
        if field == "nb_frames":
            print(f"{video}: no frame count in header, counting frames", file=sys.stderr)
    raise ValueError(f"{video}: could not count video frames")


def recordings():
    sidecars = {}
    for path in Path.cwd().iterdir():
        if path.suffix.lower() == ".xml" and path.stem.endswith("M01"):
            sidecars.setdefault(path.stem[:-3], []).append(path)

    clips = []
    for video in sorted(Path.cwd().glob("*.mp4")):
        matches = sidecars.get(video.stem, [])
        if len(matches) != 1:
            raise ValueError(f"{video.name}: expected one M01.xml, found {len(matches)}")
        xml = matches[0]
        for source in (video, xml):
            if source.is_symlink() or not source.is_file():
                raise ValueError(f"Expected a regular file: {source}")
        clips.append(Clip(video, xml, frame_count(video)))
    if not clips:
        raise ValueError("No lowercase .mp4 files in the current directory")
    return clips


def balance(clips, weights):
    """Minimise the longest job, breaking ties by sum of squared job times."""
    clips = sorted(clips, key=lambda c: -c.frames)
    jobs = range(len(weights))
    loads = [0] * len(weights)
    groups = [[] for _ in jobs]

    def score():
        times = [loads[i] / weights[i] for i in jobs]
        return max(times), sum(t * t for t in times)

    # Start with longest clips first, choosing the earliest possible finish.
    for clip in clips:
        i = min(jobs, key=lambda j: (loads[j] + clip.frames) / weights[j])
        groups[i].append(clip)
        loads[i] += clip.frames
    best = score()
    plan = [group[:] for group in groups]

    # Refine small sets by branch and bound. Bound the work for uneven inputs.
    remaining = 150_000

    def search(k):
        nonlocal best, plan, remaining
        remaining -= 1
        if k == len(clips):
            candidate = score()
            if candidate < best:
                best = candidate
                plan = [group[:] for group in groups]
            return
        clip = clips[k]
        seen = set()
        for i in jobs:
            if remaining <= 0:
                return
            state = (weights[i], loads[i])
            if state in seen or (loads[i] + clip.frames) / weights[i] > best[0]:
                continue
            seen.add(state)
            groups[i].append(clip)
            loads[i] += clip.frames
            search(k + 1)
            loads[i] -= clip.frames
            groups[i].pop()

    if len(clips) <= 20:
        groups = [[] for _ in jobs]
        loads = [0] * len(weights)
        search(0)

    # Give equivalent jobs stable batch numbers, lightest non-empty batch first.
    for weight in dict.fromkeys(weights):
        indices = [i for i in jobs if weights[i] == weight]
        ordered = sorted((plan[i] for i in indices),
                         key=lambda g: (not g, sum(c.frames for c in g)))
        for i, group in zip(indices, ordered):
            plan[i] = sorted(group)
    return plan


def move(source, target):
    # GNU mv -n can return success when it skips an existing target.
    subprocess.run(["mv", "-nT", "--", str(source), str(target)], check=True)
    if os.path.lexists(source):
        raise FileExistsError(f"Refusing to overwrite {target}")


def apply_plan(batches):
    created, moved = [], []
    try:
        # Reserve every directory before moving the first recording.
        for folder in batches:
            folder.mkdir()
            created.append(folder)
        for folder, clips in batches.items():
            for clip in clips:
                for src in (clip.xml, clip.video):
                    dst = folder / src.name
                    # Defer Ctrl-C until this move is recorded for rollback.
                    previous = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGINT})
                    try:
                        move(src, dst)
                        moved.append((src, dst))
                    finally:
                        signal.pthread_sigmask(signal.SIG_SETMASK, previous)
    except (OSError, subprocess.CalledProcessError, KeyboardInterrupt):
        for src, dst in reversed(moved):
            try:
                move(dst, src)
            except (OSError, subprocess.CalledProcessError) as error:
                print(f"Could not restore {dst}: {error}", file=sys.stderr)
        for folder in reversed(created):
            try:
                folder.rmdir()
            except OSError:
                print(f"Check remaining files in {folder}", file=sys.stderr)
        raise


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--weights", nargs="+", type=float, default=[1, 1, 1, 1, 0.76],
                        help="relative processing speed of each job")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--apply", action="store_true", help="move the MP4/XML pairs")
    mode.add_argument("--dry-run", action="store_true", help="preview only (default)")
    args = parser.parse_args()
    if not all(math.isfinite(w) and w > 0 for w in args.weights):
        parser.error("weights must be positive, finite numbers")

    clips = recordings()
    plan = balance(clips, args.weights)
    batches = {}
    print(f"{len(clips)} videos, {sum(c.frames for c in clips):,} frames")
    for i, group in enumerate(plan, 1):
        if not group:
            continue
        folder = Path(f"batch{i}")
        batches[folder] = group
        print(f"\n{folder}  {sum(c.frames for c in group):,} frames  "
              f"(weight {args.weights[i-1]:g})")
        for clip in group:
            print(f"  {clip.frames:>10,}  {clip.video.name}  {clip.xml.name}")
    for folder in batches:
        if os.path.lexists(folder):
            raise FileExistsError(f"{folder} already exists. No files moved.")
    if args.apply:
        apply_plan(batches)
        print(f"\nMoved {len(clips)} pairs into {len(batches)} batches.")
    else:
        print("\nPreview only. Repeat with --apply to move these pairs.")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        sys.exit(f"Error: {exc}")
    except KeyboardInterrupt:
        sys.exit(130)
