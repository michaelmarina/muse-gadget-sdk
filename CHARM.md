# Muse Charm on the ESP-Mosaico (proof of concept)

A wearable "charm" build of the Muse Gadget SDK for Espressif's
**ESP-Mosaico** (ESP32-S31): your Muse's own animated 3D avatar on the square
480 × 480 AMOLED screen, tap-to-talk live voice calls, haptics and motion gestures.

This is a fork of [facebookincubator/muse-gadget-sdk](https://github.com/facebookincubator/muse-gadget-sdk).
Everything charm-specific sits behind `CONFIG_MUSE_CHARM` (off by default),
so the rest of the SDK builds exactly as upstream. It is a proof of concept,
not a supported product.

<!-- Demo video or GIF here -->

## What it does

| Feature | How it works |
| --- | --- |
| **Animated 3D avatar** | Your Muse's phone/desktop avatar clips (idle, waking, working, in-call) play on the S31, on black so they blend into the square panel. The still image is used until the clips start. |
| **Live calls** | Tap AI to start a live voice call, tap again to hang up (`CONFIG_MUSE_REALTIME_VOICE`). Hold AI still sends a voice note. The avatar keeps animating during the call. |
| **Haptics** | The vibration motor ticks when Muse starts listening, double-taps when a reply arrives, buzzes on errors. |
| **Gestures** | BMI270 at 100 Hz: double tap wakes the screen, shake (or petting the screen) makes your avatar cheer, arms up, with a giggle buzz, face down for 2 s puts it to sleep, and lift-to-wake (Settings > Auto-sleep). |
| **Camera** | Works with the Camera Module (`MUSE_CAMERA=1`): ask Muse to use "the camera on my Mosaico". |

## What you need

- An **ESP-Mosaico** v1.2 (ESP32-S31, square 480 × 480 AMOLED, BMI270,
  vibration motor). The Camera Module is optional; tested with v1.4
  (SC101IOT).
- A **USB-C data cable** (some cables only charge).
- A **Mac** (tested) or Linux computer, with about 6 GB free.
- The **Muse app** on your phone, and a Muse account for the SDK token.
- Optional: the **Muse desktop app** on that Mac, for the animated avatar.
  Without it you get your avatar's still image.

## Quick start

```sh
git clone -b charm https://github.com/michaelmarina/muse-gadget-sdk.git
cd muse-gadget-sdk
./setup-charm.sh
```

The script does everything it can and tells you what to do for the rest:

1. Installs what's missing (Homebrew packages on a Mac), ESP-IDF for the
   ESP32-S31 and Espressif's ESP-Mosaico tools. This is the slow part, 30-60
   minutes the first time, and it runs by itself.
2. Finds your board over USB. The first time, it tells you how to start
   **Vibe Mode** (hold **AI** while switching the board on), which is how
   firmware gets onto the board.
3. Opens the page for your **SDK token** and asks you to paste it. The token
   stays in the build's settings on your computer and is never printed.
4. Converts your animated avatar from the Muse desktop app, if you have it.
5. Builds the firmware and installs it on the board.
6. Walks you through pairing in the Muse app: turn on **Settings > Devices >
   Developer mode**, then **Add Device** and pick **MuseGadget-XXXXXX**.

Then on the board, set **Settings > Avatar > Source** to **My Muse**.

To rebuild and reinstall later (after `git pull`, or when your avatar
changes), run `./setup-charm.sh --update`.

## Troubleshooting

- **"No board found":** use a data cable, and make sure the board shows Vibe
  Mode or Muse. A board on Espressif's old demo firmware (Claw 0.4.0 or older)
  needs updating first at [mosaico.ai/en/firmware](https://mosaico.ai/en/firmware).
- **An install gets stuck, or the board makes static:** switch it off, hold
  **AI** while switching it on to start Vibe Mode, then run
  `./setup-charm.sh --update`.
- **It won't connect after you changed tokens:** reset pairing on the board
  (**Settings > Reset pairing**) and pair it again in the app.
- **Something else:** the script's log is `~/.cache/muse-charm/setup.log`, and
  the build's is `/tmp/muse_build_mosaico.log`. The script removes your token
  from both, but a build you run by hand (`board.sh build`) leaves the token in
  the build log: search it for `mgst_` before you share it.

## Doing it by hand

The script runs these steps. You need ESP-IDF at the revision in
`esp32/devices/README.md` (ESP-Mosaico) and Espressif's Vibe Mode 0.2 tools.
Installs always go through ESP-Iris (`board.sh flash`), never `idf.py flash`.

```sh
cd esp32
python3 tools/muse/charm_pack.py --output ~/.muse-charm/avatar.mav   # optional
MUSE_CAMERA=1 MUSE_CHARM=1 tools/muse/board.sh build mosaico
```

Then set your token and pack in
`build-muse-esp-mosaico-camera-charm-vibe2/sdkconfig`, build again, and
install:

```text
CONFIG_GADGET_SDK_TOKEN="mgst_..."
CONFIG_MUSE_AVATAR_ANIMATIONS_PACK="/Users/you/.muse-charm/avatar.mav"
```

```sh
MUSE_CAMERA=1 MUSE_CHARM=1 tools/muse/board.sh flash mosaico
```

Drop `MUSE_CAMERA=1` if you have no camera module (the build directory then
has no `-camera`). The pack holds your personal avatar: keep it out of the
repo. `charm_pack.py` reads the Muse desktop app's private cache folder, so
it may break when the app changes.

## Known limits

- **No lip-sync.** The clips are the app's loops; the avatar doesn't follow
  Muse's mouth.
- **Rebuild after an avatar change.** The pack is built into the firmware and
  plays whatever avatar Muse currently has.
- **Thin CPU headroom during calls.** A 240 px, 16 fps clip decodes in about
  27 ms a frame at idle and 26-72 ms in a call (the budget is 62 ms); call
  audio stayed clean, with occasional skipped video frames. Don't raise the
  clip size or frame rate without lowering it during calls.
- **Battery.** The stock board gets about an hour of active use. The charm
  build hasn't been measured.
- **Double tap** to wake is unreliable: the tap threshold isn't tuned for the
  Mosaico yet.

## Fixes sent upstream

These are general SDK fixes that came out of this project, proposed to
upstream as separate pull requests:

- My Muse avatar sync takes JPEG stills, progressive included (the stock 3D
  avatars' stills are progressive JPEGs and showed "Unavailable").
- The ESP-Mosaico holds its speaker amp off through a restart (an install
  from a running live call made loud static).
- Phone-avatar clips on the ESP32-S31, with a pack built into the app for
  boards without a USB console or files partition.

## License

Apache 2.0, as upstream ([LICENSE](LICENSE)). `esp32/main/stb_image.h` is MIT
or public domain ([notice](esp32/licenses/stb_image.txt)).
