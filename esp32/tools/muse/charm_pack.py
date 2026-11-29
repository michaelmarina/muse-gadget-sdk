#!/usr/bin/env python3
# Copyright (c) Meta Platforms, Inc. and affiliates.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
"""Build the ESP-Mosaico charm's animated-avatar pack from the Muse desktop app.

The SDK's exporter (avatar_clips.py export) needs a USB console, which the
ESP-Mosaico doesn't have. The Muse desktop app on a Mac already caches your
avatar's clips, so this converts those with the SDK's own converter and
packer, after putting the character on black so it blends into the round
panel. The cache is the app's private folder, not an interface: it may move.

The pack holds your personal avatar: write it outside the repo. The firmware
embeds it through CONFIG_MUSE_AVATAR_ANIMATIONS_PACK (CHARM.md).

    python3 tools/muse/charm_pack.py --output ~/charm/avatar.mav [--edge 240] [--fps 16]
"""
import argparse
import json
import subprocess
import sys
import tempfile
from pathlib import Path

import numpy as np

SDK_TOOLS = Path(__file__).resolve().parent
CACHE = Path.home() / 'Library/Application Support/Hatch/AvatarCache'
# pack kind -> (desktop cache file, start s, length s or None for all of it)
CLIPS = {
    'idle': ('avatar_video.mp4', 0, None),
    'waking': ('avatar_video_waking_up.mp4', 0, None),
    'working': ('avatar_video_working.mp4', 0, None),
    # The desktop app's in-call idle. The pack format has no "call" kind, so
    # it rides in the waiting_for_subagents slot, which the firmware's charm
    # build plays during live calls (CHARM_CLIP_CALL in muse_avatar_motion.c).
    'waiting_for_subagents': ('avatar_call_idle_video.mp4', 0, None),
    # There's no "happy" clip: a shake plays the waking clip's arms-up stretch
    # once, from just before the arms rise to back near the idle pose
    # (CHARM_CLIP_CHEER, the pack's one-shot celebrate slot).
    'milestone_level_up': ('avatar_video_waking_up.mp4', 1.25, 5.0),
}

sys.path.insert(0, str(SDK_TOOLS))
import avatar_clips  # noqa: E402


def matte(rgb):
    """Jolly on black: the clips' backdrop is a bright, neutral off-white and
    the fur is warm (red well above blue), so warmth and darkness say
    "character". Only backdrop connected to the frame edge is removed, so
    neutral highlights inside (eye glints, the laptop) stay."""
    f = rgb.astype(np.float32)
    warm = f[..., 0] - f[..., 2]
    luma = f @ np.array([0.299, 0.587, 0.114], np.float32)
    alpha = np.clip(np.maximum((warm - 5) / 14, (228 - luma) / 22), 0, 1)
    seed = np.zeros(alpha.shape, bool)
    seed[0, :] = seed[-1, :] = seed[:, 0] = seed[:, -1] = True
    open_bg = alpha < 0.5
    region = seed & open_bg
    while True:  # flood fill through the backdrop from the edges
        grown = region.copy()
        grown[1:] |= region[:-1]; grown[:-1] |= region[1:]
        grown[:, 1:] |= region[:, :-1]; grown[:, :-1] |= region[:, 1:]
        grown &= open_bg
        if (grown == region).all():
            break
        region = grown
    # Backdrop the character closes off (between the legs, above the feet's
    # shadow; between an arm and the body) isn't reached from the edge. An
    # enclosed patch goes too when it is more than a speck and the backdrop's
    # own colour, as on the board (main/avatar_jpeg.c, charm_on_black).
    inner = open_bg & ~region
    if inner.any() and region.any():
        bd = f[region].mean(axis=0)
        h, w = alpha.shape
        seen = np.zeros_like(inner)
        for y0, x0 in zip(*np.nonzero(inner)):
            if seen[y0, x0]:
                continue
            comp, stack = [], [(y0, x0)]
            seen[y0, x0] = True
            while stack:
                y, x = stack.pop()
                comp.append((y, x))
                for ny, nx in ((y - 1, x), (y + 1, x), (y, x - 1), (y, x + 1)):
                    if 0 <= ny < h and 0 <= nx < w and inner[ny, nx] and not seen[ny, nx]:
                        seen[ny, nx] = True
                        stack.append((ny, nx))
            ys, xs = np.array(comp).T
            if len(comp) > h * w // 1000 and np.abs(f[ys, xs].mean(axis=0) - bd).sum() <= 30:
                region[ys, xs] = True
    # The soft edge: a one-pixel band around the region keeps its partial alpha.
    edge = region.copy()
    edge[1:] |= region[:-1]; edge[:-1] |= region[1:]
    edge[:, 1:] |= region[:, :-1]; edge[:, :-1] |= region[:, 1:]
    a = np.where(region, 0.0, np.where(edge, alpha, 1.0))
    return (f * a[..., None]).astype(np.uint8)


def prepare(src, dst, start, length, black):
    """The clip's chosen span as lossless video, on black unless --white."""
    probe = subprocess.run(['ffprobe', '-v', 'error', '-select_streams', 'v:0', '-show_entries',
                            'stream=width,height,r_frame_rate', '-of', 'csv=p=0', str(src)],
                           check=True, capture_output=True, text=True).stdout.strip().split(',')
    w, h, rate = int(probe[0]), int(probe[1]), probe[2]
    span = ['-ss', str(start)] + (['-t', str(length)] if length else [])
    dec = subprocess.run(['ffmpeg', '-v', 'error', *span, '-i', str(src), '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-'],
                         check=True, capture_output=True).stdout
    frames = np.frombuffer(dec, np.uint8).reshape(-1, h, w, 3)
    out = np.stack([matte(fr) for fr in frames]) if black else frames
    subprocess.run(['ffmpeg', '-v', 'error', '-y', '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-s', '%dx%d' % (w, h),
                    '-r', rate, '-i', '-', '-c:v', 'ffv1', str(dst)], input=out.tobytes(), check=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--edge', type=int, default=240)
    ap.add_argument('--fps', type=int, default=16)
    ap.add_argument('--crf', type=int, default=20)
    ap.add_argument('--white', action='store_true', help='keep the original white backdrop')
    ap.add_argument('--cache', type=Path, default=CACHE, help='the desktop app\'s AvatarCache folder')
    ap.add_argument('--output', type=Path, required=True, help='the pack to write (outside the repo)')
    a = ap.parse_args()
    clips = {}
    tmp = tempfile.TemporaryDirectory(prefix='jolly-')
    for kind, (name, start, length) in CLIPS.items():
        src = Path(tmp.name) / (kind + '.mkv')
        prepare(a.cache / name, src, start, length, not a.white)
        clips[kind] = avatar_clips.convert_clip(src, edge=a.edge, fps=a.fps, crf=a.crf)
        print(json.dumps({'clip': kind, 'frames': len(clips[kind]),
                          'bytes': sum(map(len, clips[kind]))}))
    # The firmware's charm path checks the pack against its own source field,
    # so any 32 bytes do here.
    pack = avatar_clips.make_pack(b'charm-poc'.ljust(32, b'\0'), clips, a.edge, a.fps)
    a.output.write_bytes(pack)
    print(json.dumps({'pack': str(a.output), 'bytes': len(pack), 'edge': a.edge, 'fps': a.fps}))


if __name__ == '__main__':
    main()
