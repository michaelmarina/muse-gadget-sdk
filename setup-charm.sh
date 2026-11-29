#!/usr/bin/env bash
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
#
# Muse Charm setup for the ESP-Mosaico (CHARM.md): installs the tools, asks
# for your SDK token, builds the firmware and installs it on the board, then
# walks you through pairing it with the Muse app. Safe to run again: each step
# checks whether it's already done.
#
#   ./setup-charm.sh            guided setup (first time, or to change options)
#   ./setup-charm.sh --update   rebuild and reinstall with the saved options
#
# macOS (tested) and Linux (best effort). Needs a USB-C data cable.
set -uo pipefail

REPO=$(cd "$(dirname "$0")" && pwd)
SDK="$REPO/esp32"
IDF_COMMIT=7b9cc1ac79f865983f59bb8ff3ff43eb74ff1dbe   # devices/README.md, ESP-Mosaico
IDF_DIR=${IDF_DIR_S31:-$HOME/.espressif/esp-idf-s31}
VIBE_TAG=v26.0.3                                        # Vibe Mode 0.2 tools
VIBE_DIR=${MOSAICO_WORKSPACE:-$HOME/mosaico/esp-mosaico-vibe}
STATE="$HOME/.muse-charm"                               # options and your avatar pack
CACHE="$HOME/.cache/muse-charm"
LOG="$CACHE/setup.log"
TOKEN_URL=https://gadgets.muse.ai/settings/sdk-tokens
TERMS_URL=https://gadgets.muse.ai/sdk-terms
mkdir -p "$STATE" "$CACHE"; chmod 700 "$STATE"

# ── output ──────────────────────────────────────────────────────────────────
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then B=$'\e[1m'; D=$'\e[2m'; G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; C=$'\e[36m'; N=$'\e[0m'
else B= D= G= Y= R= C= N=; fi
STEP=0
step() { STEP=$((STEP + 1)); printf '\n%s━━ %d. %s%s\n' "$B$C" "$STEP" "$1" "$N"; }
say()  { printf '%s\n' "$*"; }
ok()   { printf '%s✓%s %s\n' "$G" "$N" "$*"; }
warn() { printf '%s!%s %s\n' "$Y" "$N" "$*"; }
die()  { printf '\n%s✗ %s%s\n' "$R" "$*" "$N" >&2; [ -s "$LOG" ] && printf '%sDetails: %s%s\n' "$D" "$LOG" "$N" >&2; exit 1; }
ask()  { local a; read -r -p "$1 " a </dev/tty; printf '%s' "$a"; }
yes_no() {   # yes_no "question" y|n  -> 0 for yes
    local def=$2 a hint="[y/N]"; [ "$def" = y ] && hint="[Y/n]"
    a=$(ask "$1 $hint"); a=${a:-$def}
    case $a in [Yy]*) return 0 ;; *) return 1 ;; esac
}
pause() { read -r -p "${D}Press Enter when that's done...${N} " _ </dev/tty; }
open_url() {
    if [ "$(uname -s)" = Darwin ]; then open "$1" >/dev/null 2>&1
    elif command -v xdg-open >/dev/null 2>&1; then xdg-open "$1" >/dev/null 2>&1
    fi || true
    say "  ${C}$1${N}"
}
run_logged() {   # run_logged "what" cmd...  (output to the log, a dot every 10 s)
    local what=$1; shift
    printf '%s... ' "$what"
    printf '\n=== %s: %s\n' "$(date '+%F %T')" "$*" >> "$LOG"
    "$@" >> "$LOG" 2>&1 &
    local pid=$! t=0
    while kill -0 $pid 2>/dev/null; do sleep 2; t=$((t + 2)); [ $((t % 10)) -eq 0 ] && printf '.'; done
    if wait $pid; then printf ' %sdone%s (%ds)\n' "$G" "$N" "$t"; return 0; fi
    printf ' %sfailed%s\n' "$R" "$N"; tail -15 "$LOG" | sed 's/mgst_[A-Za-z0-9_-]*/mgst_<hidden>/g'; return 1
}

# ── saved options ───────────────────────────────────────────────────────────
OPTS="$STATE/options"
CAMERA=; AVATAR=
[ -f "$OPTS" ] && . "$OPTS"
save_opts() { printf 'CAMERA=%s\nAVATAR=%s\n' "$CAMERA" "$AVATAR" > "$OPTS"; }
PACK="$STATE/avatar.mav"
build_dir() { printf '%s/build-muse-esp-mosaico%s-charm-vibe2' "$SDK" "${CAMERA:+-camera}"; }

# sdkconfig edits go through stdin, so the token never appears in a command line.
SET_KCONFIG_PY='
import os, re, sys
path, key = sys.argv[1], sys.argv[2]
value = sys.stdin.read().strip()
if len(sys.argv) > 3:   # a bool: y or n
    line = "CONFIG_%s=y\n" % key if value == "y" else "# CONFIG_%s is not set\n" % key
else:
    line = "CONFIG_%s=\"%s\"\n" % (key, value.replace("\\", "\\\\").replace("\"", "\\\""))
text = open(path).read() if os.path.exists(path) else ""
pat = re.compile(r"^(CONFIG_%s=.*|# CONFIG_%s is not set)\n" % (key, key), re.M)
text = pat.sub(lambda m: line, text, count=1) if pat.search(text) else text + line
fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w") as f: f.write(text)
os.chmod(path, 0o600)
'
set_kconfig() {   # set_kconfig file KEY  (value on stdin, written as a string)
    python3 -c "$SET_KCONFIG_PY" "$1" "$2"
}
set_kconfig_bool() {   # set_kconfig_bool file KEY y|n
    printf '%s' "$3" | python3 -c "$SET_KCONFIG_PY" "$1" "$2" bool
}
has_token() { [ -f "$1" ] && grep -q '^CONFIG_GADGET_SDK_TOKEN="mgst_' "$1"; }

# Jolly on an ESP-Mosaico: a frame of the desktop app's idle clip on a
# Mosaico mockup (its lighting flattened), turned into ASCII by shade, then
# coloured flat by region: white fur, a yellow face with an orange edge, pink
# cheeks (xterm's 256 colours). Two sizes, picked by the terminal's width.
logo() {
    local cols art=
    # Ask the terminal itself: tput inside $(...) talks to a pipe and often
    # reports a default 80 columns, however wide the window is.
    cols=$(stty size </dev/tty 2>/dev/null | awk '{print $2}')
    [ "${cols:-0}" -gt 0 ] 2>/dev/null || cols=${COLUMNS:-$(tput cols </dev/tty 2>/dev/null || echo 80)}
    if [ "$cols" -ge 110 ]; then art=$(logo_big)
    elif [ "$cols" -ge 79 ]; then art=$(logo_small)
    fi
    if [ -n "$art" ]; then
        echo
        if [ -n "$N" ]; then printf '%b
' "$art"
        else printf '%s
' "$art" | perl -pe 's/\\033\[[0-9;]*m//g'; fi
    fi
    printf '
  %sMuse Charm%s %s· setup for the ESP-Mosaico%s

' "$B" "$N" "$D" "$N"
}
logo_small() {
    cat <<'ART'
                                                   \033[38;5;239m`\033[38;5;103m::::::::::\033[38;5;237m.\033[0m
     \033[38;5;236m.\033[38;5;239m`\033[38;5;59m''''''''''''''''''''''''''''''''''''''''''''\033[38;5;145m-\033[38;5;188m~~~~~~~~~~\033[38;5;103m:\033[38;5;59m''''''''\033[38;5;239m`\033[38;5;236m.\033[0m
   \033[38;5;102m'\033[38;5;188m;~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~;\033[38;5;103m:\033[0m
  \033[38;5;146m-\033[38;5;188m~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~;\033[0m
 \033[38;5;240m`\033[38;5;188m~~~~\033[38;5;102m'                                                                \033[38;5;103m'\033[38;5;188m~~~~\033[38;5;60m`\033[0m
 \033[38;5;59m`\033[38;5;188m~~~~\033[38;5;102m'                                                                '\033[38;5;188m~~~~\033[38;5;60m`\033[0m
 \033[38;5;59m`\033[38;5;188m~~~~\033[38;5;102m'                          \033[38;5;237m.\033[38;5;239m.\033[38;5;245m'\033[38;5;255m:::'':\033[38;5;244m'\033[38;5;239m.                           \033[38;5;102m'\033[38;5;188m~~~~\033[38;5;60m`\033[0m
 \033[38;5;59m`\033[38;5;188m~~~~\033[38;5;102m'                   \033[38;5;255m:;=sxb4$$$$$$$$$$$4PPx*+;\033[38;5;246m'                   \033[38;5;102m'\033[38;5;188m~~~~\033[38;5;60m`\033[0m
 \033[38;5;59m`\033[38;5;188m~~~~\033[38;5;102m'               \033[38;5;242m`\033[38;5;255m~x4$$$$$$$$$$$$$$$$$$$$$$$$$$P*~\033[38;5;242m`               \033[38;5;102m'\033[38;5;188m~~~~\033[38;5;60m`\033[0m
 \033[38;5;59m`\033[38;5;188m~~~~\033[38;5;60m'             \033[38;5;255m~d$$$$$$$$$4$PP44P444PP444$$$$$$$$$$o-             \033[38;5;60m'\033[38;5;188m~~~~\033[38;5;60m`\033[0m
 \033[38;5;59m`\033[38;5;146m;;;;\033[38;5;60m'           \033[38;5;255m;b$$$$$4PdPdxss**o+o*os*sssxdbbP44$$$$$$x\033[38;5;245m'           \033[38;5;60m'\033[38;5;146m;;;;\033[38;5;59m`\033[0m
 \033[38;5;59m`\033[38;5;146m;;;;\033[38;5;60m'         \033[38;5;241m`\033[38;5;255mx$$$4PPbds*==+\033[38;5;208moo**sssxxxddxss*\033[38;5;255mo+oosbP4$$$$4=          \033[38;5;60m'\033[38;5;146m;;;;\033[38;5;59m`\033[0m
 \033[38;5;59m`\033[38;5;146m;;;;\033[38;5;60m'        \033[38;5;245m'\033[38;5;255mb$$$4Pbx*o\033[38;5;208mosdbb\033[38;5;221mbPPPPPPPPPPPPP44\033[38;5;208m444b*\033[38;5;255m=+xP$$$$$d         \033[38;5;60m'\033[38;5;146m;;;;\033[38;5;59m`\033[0m
 \033[38;5;59m`\033[38;5;146m;;;;\033[38;5;60m'       \033[38;5;255m'P$$4P4bx*\033[38;5;208msbb\033[38;5;221mbPPPPPPPPPPPPPPPPPPP4444$\033[38;5;208m4d\033[38;5;255m++x4$$$$*        \033[38;5;60m'\033[38;5;146m;;;;\033[38;5;59m`\033[0m
 \033[38;5;59m`\033[38;5;146m;;;;\033[38;5;60m'       \033[38;5;255md$$444b*\033[38;5;208msb\033[38;5;221mbPPPPPPPPPPPbbbbbbbbPPPP44444$\033[38;5;208m$x\033[38;5;255m=x4$$$$~       \033[38;5;60m'\033[38;5;146m;;;;\033[38;5;59m`\033[0m
 \033[38;5;239m`\033[38;5;146m;;;;\033[38;5;60m'      \033[38;5;255m=$$PP4Ps\033[38;5;208mxP\033[38;5;221mPPP4444444PPPbbbbbbbPPP444444$$$\033[38;5;208m$b\033[38;5;255m=s4$$$4       \033[38;5;60m'\033[38;5;146m;;;;\033[38;5;59m`\033[0m
 \033[38;5;59m`\033[38;5;146m;;;;\033[38;5;60m'      \033[38;5;255mP$44PPds\033[38;5;208mb\033[38;5;221mPP44$$44$$444PPbbbbbPP44444$$$$$$$\033[38;5;208m$x\033[38;5;255m=d4$$$*      \033[38;5;60m'\033[38;5;146m;;;;\033[38;5;59m`\033[0m
 \033[38;5;59m`\033[38;5;146m;;;;\033[38;5;60m'     \033[38;5;255m=$$44P4*\033[38;5;208mdP\033[38;5;221m4444P\033[38;5;236m-..;\033[38;5;221m4$444PPPPPP444$$\033[38;5;236m=``-\033[38;5;221mb$$$$$\033[38;5;208m4\033[38;5;255m+s4$$$4\033[38;5;241m.     \033[38;5;60m'\033[38;5;146m;;;;\033[38;5;59m`\033[0m
 \033[38;5;59m`\033[38;5;146m;;;;\033[38;5;60m`     \033[38;5;255ms$4444Po\033[38;5;208mb\033[38;5;221mP444Ps    b$$44PPPPP444$$4\033[38;5;236m`   \033[38;5;221m*44$$$\033[38;5;208m$x\033[38;5;255m*b$$$$~     \033[38;5;60m`\033[38;5;146m;;;;\033[38;5;59m`\033[0m
 \033[38;5;59m`\033[38;5;146m;;;;\033[38;5;60m`     \033[38;5;255mb$$P4$bo\033[38;5;208mb\033[38;5;221mPPPP\033[38;5;217mbb\033[38;5;221mx\033[38;5;236moo\033[38;5;221mb44444bPPPPbP$$$4P\033[38;5;236m*+\033[38;5;221msbPP444\033[38;5;208m$x\033[38;5;255mob$$$$~     \033[38;5;60m`\033[38;5;146m;;;;\033[38;5;59m`\033[0m
 \033[38;5;238m`\033[38;5;146m;;;;\033[38;5;60m`    \033[38;5;245m`\033[38;5;255m$$44P$b+\033[38;5;208md\033[38;5;221mPPbb\033[38;5;217mdddd\033[38;5;221mbPP4$$4\033[38;5;130m=;~=~;\033[38;5;221md$44Pb\033[38;5;217mbddb\033[38;5;221mbPP44\033[38;5;208m4s\033[38;5;255msb4$$$P     \033[38;5;60m`\033[38;5;146m;;;;\033[38;5;59m`\033[0m
 \033[38;5;59m`\033[38;5;146m;;;;\033[38;5;59m`    \033[38;5;255m'$$444$P+\033[38;5;208msb\033[38;5;221mbbbd\033[38;5;217mddd\033[38;5;221mbbP444444PP44444PPbdddbbbPP4\033[38;5;208mP\033[38;5;255m+sP$$$$4     \033[38;5;59m`\033[38;5;146m;;;;\033[38;5;59m`\033[0m
 \033[38;5;59m`\033[38;5;146m----\033[38;5;59m`    \033[38;5;255m-$$4bPPPd~\033[38;5;208m*db\033[38;5;221mbbbbbbbPPPPPPPPPPPP44PPPbbbbbPPP\033[38;5;208mbo\033[38;5;255m*d4$$$$4     \033[38;5;59m`\033[38;5;146m----\033[38;5;59m`\033[0m
 \033[38;5;59m.\033[38;5;145m----\033[38;5;59m`    \033[38;5;255m*$$PbdPP4bo~\033[38;5;208mosdd\033[38;5;221mdddbbbbbbbbbPPPPPPPPPPPPP\033[38;5;208mPbds\033[38;5;255m*sdbP$$$$$\033[38;5;243m`    \033[38;5;59m`\033[38;5;145m----\033[38;5;59m`\033[0m
 \033[38;5;59m.\033[38;5;145m----\033[38;5;59m`    \033[38;5;255md$4PbdddbPPbso+\033[38;5;208m+ooo**sssxxxddddddddxxxxxss\033[38;5;255mssxdddPP4$$$$:    \033[38;5;59m`\033[38;5;145m----\033[38;5;59m`\033[0m
 \033[38;5;59m.\033[38;5;103m----\033[38;5;59m`   \033[38;5;241m.\033[38;5;255m4$4bdxxxsbddbddbddddxssssssss*sxssxxdddddddxxdddbbP$$$$~    \033[38;5;59m`\033[38;5;103m----\033[38;5;59m`\033[0m
 \033[38;5;238m.\033[38;5;103m----\033[38;5;59m`   \033[38;5;255m=$4bbbxxxxxsxxxxxxddddxddxddxdxxddddddxdddxddddxdbdP4$$$b\033[38;5;243m`   \033[38;5;59m`\033[38;5;103m----\033[38;5;59m`\033[0m
 \033[38;5;59m.\033[38;5;103m----\033[38;5;59m`  \033[38;5;255m;$4bdxxsxxs*s*xs*sx*sx*sxxxsdxxsxxdxxxxdddddxxxxxddPb4$$$$x\033[38;5;238m.  \033[38;5;59m`\033[38;5;103m----\033[38;5;59m`\033[0m
 \033[38;5;59m.\033[38;5;103m----\033[38;5;59m` \033[38;5;255m+$$4Pbxxxdxsdxxxsxxss*dxsxxxxxxxsxxxxxxddxxdxddxdxdxdbP4$$$$b\033[38;5;244m` \033[38;5;59m`\033[38;5;103m----\033[38;5;59m`\033[0m
 \033[38;5;59m.\033[38;5;103m----\033[38;5;145m:\033[38;5;255ms$$4bbxxxssxxssxsxsssxsxsxsxxsxxxdxxdssxdddxddddxddddbddbb4$$$4-\033[38;5;59m`\033[38;5;103m----\033[38;5;59m`\033[0m
 \033[38;5;59m.\033[38;5;103m----\033[38;5;255m=$4Pbbds**ssxxxxsxxxxxsxx*sxsxxsxxsxsxxxddxddbxdddddbbdbddddP4$$$\033[38;5;188m:\033[38;5;103m----\033[38;5;59m`\033[0m
 \033[38;5;237m.\033[38;5;103m----\033[38;5;255m=4bbbxssssxxxxxxxxsxxxsdxsxxxsdsxsxdxdxxdddddddddddxddbdbbxxxbP4$\033[38;5;253m-\033[38;5;103m----\033[38;5;59m`\033[0m
 \033[38;5;59m.\033[38;5;103m----\033[38;5;255m~Pdxxo+o*sxxxxsxsxxxxxxddxdxsxdxxxsdxddxxdddddxddbdddbbPbbx*sxdbP\033[38;5;188m:\033[38;5;103m----\033[38;5;59m`\033[0m
 \033[38;5;59m.\033[38;5;103m::::\033[38;5;255m~bdx*o~+sxsxddxsxxxxxxxxxxsdxxxxxxxxxdddddxxdddddddddbPPPPs+=*sdP\033[38;5;188m:\033[38;5;103m::::\033[38;5;59m`\033[0m
 \033[38;5;59m.\033[38;5;103m::::\033[38;5;255m~ddxs~'+xddddddxxxxxdxxssdxxxxsxsddxxxxdxxxddddddddddbPP44x==+*xd\033[38;5;254m:\033[38;5;103m::::\033[38;5;59m`\033[0m
 \033[38;5;17m.\033[38;5;103m::::\033[38;5;255m;*o+~'`+o***ooo+++++oo++++ooo+o++o+o+ooo++ooooooooooo***sxs--~=+o\033[38;5;182m-\033[38;5;103m::::\033[38;5;59m.\033[0m
  \033[38;5;60m'\033[38;5;103m::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::\033[38;5;60m'\033[0m
   \033[38;5;59m.\033[38;5;60m'\033[38;5;102m:::::::::::::::::::::\033[38;5;60m'\033[38;5;238m`\033[38;5;59m`\033[38;5;102m:::::\033[38;5;59m`\033[38;5;236m........\033[38;5;59m`\033[38;5;102m:::::::::::::::::::::::::::::\033[38;5;60m'\033[38;5;59m.\033[0m
       \033[38;5;234m...........................          ...........................\033[0m
ART
}
logo_big() {
    cat <<'ART'
                                                                       \033[38;5;59m`\033[38;5;60m''''''''''''''\033[38;5;236m.\033[0m
                                                                       \033[38;5;146m-\033[38;5;188m~~~~~~~~~~~~~~\033[38;5;59m`\033[0m
      \033[38;5;237m.\033[38;5;60m'\033[38;5;103m:\033[38;5;146m-;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;\033[38;5;188m~~~~~~~~~~~~~~~;\033[38;5;146m;;;;;;;;;;;-\033[38;5;103m:\033[38;5;60m'\033[38;5;237m.\033[0m
    \033[38;5;60m'\033[38;5;188m;~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~;\033[38;5;102m'\033[0m
   \033[38;5;146m-\033[38;5;188m~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~\033[38;5;146m-\033[0m
  \033[38;5;103m'\033[38;5;188m~~~~~~\033[38;5;102m'\033[38;5;60m''''''''''''''''''''''''''''''''''''''''''''''''''''''''''''''''''''''''''''''''''''''''\033[38;5;103m:\033[38;5;188m~~~~~~\033[38;5;145m:\033[0m
  \033[38;5;146m-\033[38;5;188m~~~~~~                                                                                          ~~~~~~\033[38;5;146m;\033[0m
  \033[38;5;146m-\033[38;5;188m~~~~~~                                                                                          ~~~~~~\033[38;5;146m;\033[0m
  \033[38;5;146m-\033[38;5;188m~~~~~~                                                                                          ~~~~~~\033[38;5;146m-\033[0m
  \033[38;5;146m-\033[38;5;188m~~~~~~                                  \033[38;5;240m.\033[38;5;255m:~~=+**sss*****==--::\033[38;5;240m.                                 \033[38;5;188m~~~~~~\033[38;5;146m-\033[0m
  \033[38;5;146m-\033[38;5;188m~~~~~~                           \033[38;5;255m-;=*b4$$$$$$$$$$$$$$$$$$$$$$$$bds+;'                           \033[38;5;188m~~~~~~\033[38;5;146m-\033[0m
  \033[38;5;146m-\033[38;5;188m~~~~~~                       \033[38;5;243m`\033[38;5;255m=bP$$$$$$$$$$$$$$$$$$$$$$$$$$$$$$$$$$$$Po~\033[38;5;245m'                       \033[38;5;188m~~~~~~\033[38;5;146m-\033[0m
  \033[38;5;146m-\033[38;5;188m~~~~~~                    \033[38;5;246m'\033[38;5;255m+b$$$$$$$$$$$$$$$$$$$$$$$$$$$$$$$$$$$$$$$$$$$$b=\033[38;5;237m.                    \033[38;5;188m~~~~~~\033[38;5;146m-\033[0m
  \033[38;5;146m-\033[38;5;188m~~~~~~                  \033[38;5;255m-d$$$$$$4$$$$$$4444PbPbPPPPPPPPPPPP44444$$$$$$$$$$$bs\033[38;5;244m`                  \033[38;5;188m~~~~~~\033[38;5;146m-\033[0m
  \033[38;5;146m-;;;;;;                \033[38;5;255m:d$$$$$$$$4PbdPbdxxxx*s**oos**sxsxxxxxddbbbP444$$$$$$$$$*\033[38;5;240m.                \033[38;5;146m;;;;;;-\033[0m
  \033[38;5;145m-\033[38;5;146m;;;;;;              \033[38;5;237m.\033[38;5;255ms$$$$$$4PPPdxdxso+==~~~=+++++ooos***o++oo=+oxxdbP4$$$$$$$$b:               \033[38;5;146m;;;;;;-\033[0m
  \033[38;5;145m-\033[38;5;146m;;;;;;             \033[38;5;244m`\033[38;5;255mb$$$$$4PPPbxxo+++\033[38;5;208m*sxdbbbPPPPPPPPPPPPPPPPPPbdx\033[38;5;255m*+==*dbP4$$$$$$$*\033[38;5;245m'             \033[38;5;146m;;;;;;-\033[0m
  \033[38;5;145m-\033[38;5;146m;;;;;;            \033[38;5;255m:b$$$$44PPbxo*+\033[38;5;208m*xbbb\033[38;5;221mbPPbPPPPPPPPPPPPPPPPPP4444\033[38;5;208m4444d\033[38;5;255m+~+sP4$$$$$$$d\033[38;5;238m.            \033[38;5;146m;;;;;;-\033[0m
  \033[38;5;145m:\033[38;5;146m;;;;;;           \033[38;5;255m:P$$$44P44bx**\033[38;5;208mxdb\033[38;5;221mbbPPPPPPPPPPPPPPPPPPPPPPPPP4444444\033[38;5;208m$4Ps\033[38;5;255m==sb4$$$$$$d            \033[38;5;146m;;;;;;-\033[0m
  \033[38;5;145m:\033[38;5;146m;;;;;;          \033[38;5;244m`\033[38;5;255m4$$$$44Pbx**\033[38;5;208mxbb\033[38;5;221mPPPPPPPPPPPPPPPPbbbbbbbbbPPPPPPP44444$$\033[38;5;208m$4\033[38;5;255m*=*d4$$$$$4~           \033[38;5;146m;;;;;;-\033[0m
  \033[38;5;145m:\033[38;5;146m;;;;;;          \033[38;5;255m*$$$$44$4bs\033[38;5;208msbP\033[38;5;221mPPPPPPP44444PPPPPbbbbbbbbbbbPPPPP4444444$$$\033[38;5;208m$d\033[38;5;255m=sd4$$$$$P'          \033[38;5;146m;;;;;;-\033[0m
  \033[38;5;145m:\033[38;5;146m;;;;;;         \033[38;5;255m-$$$4PP44bss\033[38;5;208mb\033[38;5;221mPPPP444444444444PPbbbbbbbbbbPPPPP44444444$$$$$\033[38;5;208m$d\033[38;5;255m~ob4$$$$$s          \033[38;5;146m;;;;;;-\033[0m
  \033[38;5;103m:\033[38;5;146m;;;;;;         \033[38;5;255md$$$44P4Pxs\033[38;5;208mbP\033[38;5;221mPP44444$$$$$$4444PPPPbbbbbbPPPP444444$$$$$$$$$$\033[38;5;208m$x\033[38;5;255m~sb4$$$$$+         \033[38;5;146m;;;;;;-\033[0m
  \033[38;5;103m:\033[38;5;146m;;;;;;        \033[38;5;255m;$$$444PPP*\033[38;5;208mdP\033[38;5;221mP4444$$$d\033[38;5;236m*o\033[38;5;221ms4$$$444PPPbbPPPPP4444$$$b\033[38;5;236ms*\033[38;5;221mx4$$$$$$$$\033[38;5;208m4\033[38;5;255mo=x4$$$$$x         \033[38;5;146m;;;;;;-\033[0m
  \033[38;5;103m:\033[38;5;146m;;;;;;        \033[38;5;255ms$$44444$xs\033[38;5;208mbP\033[38;5;221mP444444\033[38;5;236m~   ''\033[38;5;221mP$$4444PPPPPPPP4444$$$\033[38;5;236m=   :'\033[38;5;221mP$$$$$$$\033[38;5;208m$b\033[38;5;255m=xP$$$$$$'        \033[38;5;146m;;;;;;\033[38;5;145m-\033[0m
  \033[38;5;103m:\033[38;5;146m;;;;;;        \033[38;5;255mb$$444$$4*x\033[38;5;208mb\033[38;5;221mP444444P\033[38;5;236m`     \033[38;5;221mb$$$444PPPPPPP4444$$$4\033[38;5;236m-     \033[38;5;221md444$$$$\033[38;5;208m$4\033[38;5;255m+sb$$$$$$o        \033[38;5;146m;;;;;;\033[38;5;145m-\033[0m
  \033[38;5;103m:\033[38;5;146m;;;;;;       \033[38;5;246m`\033[38;5;255m$$$$PP$4P*x\033[38;5;208mb\033[38;5;221mPPPPPP\033[38;5;217mPP\033[38;5;221mx\033[38;5;236m;'';\033[38;5;221ms4$$$444444PPPP444$$$$4P\033[38;5;236m=:'-\033[38;5;221msPP44444$$\033[38;5;208m4\033[38;5;255mosd4$$$$$x        \033[38;5;146m;;;;;;\033[38;5;145m-\033[0m
  \033[38;5;103m:\033[38;5;146m;;;;;;       \033[38;5;255m;$$$4444$Pox\033[38;5;208mb\033[38;5;221mPPPPP\033[38;5;217mbbbbbb\033[38;5;221mbPP444$$4P\033[38;5;130m+\033[38;5;221mxPPPPP\033[38;5;130m*o\033[38;5;221m4$$$4PPPb\033[38;5;217mbbbb\033[38;5;221mbPP4444$\033[38;5;208m4\033[38;5;255m+*b4$$$$$s        \033[38;5;146m;;;;;;\033[38;5;145m:\033[0m
  \033[38;5;103m:\033[38;5;146m;;;;;;       \033[38;5;255mo$$444P4$4o*\033[38;5;208md\033[38;5;221mbPPbb\033[38;5;217mbdddddb\033[38;5;221mbPPP4$$$4*\033[38;5;130m;:-;--~\033[38;5;221md4$$4PPbb\033[38;5;217mbdddb\033[38;5;221mbbPP4444\033[38;5;208mP\033[38;5;255m+xbP4$$$$$~       \033[38;5;146m;;;;;;\033[38;5;145m:\033[0m
  \033[38;5;103m:\033[38;5;146m;;;;;;       \033[38;5;255m*$$4444$$4x+\033[38;5;208mxb\033[38;5;221mbbbbb\033[38;5;217mddddd\033[38;5;221mdbbPP44444444PPP4444444PPbbdddddbbPPP44\033[38;5;208m4x\033[38;5;255m=xb$$$$$$$~       \033[38;5;146m;;;;;;\033[38;5;103m:\033[0m
  \033[38;5;103m:\033[38;5;146m------       \033[38;5;255md$$444P4$4b=+\033[38;5;208mxd\033[38;5;221mbbbbbbdddbbbPP44444PP44P44444444PPbbbbbbbbbPPP4\033[38;5;208m4b\033[38;5;255mo*dP4$$$$$$~       \033[38;5;146m------\033[38;5;103m:\033[0m
  \033[38;5;103m:\033[38;5;145m------       \033[38;5;255mb$$4PdPPPPPd==\033[38;5;208msdd\033[38;5;221mbbbbbbbbbPPPPPPPPPPPPPPPPPPPPPPPPPbbbbbbPPPP\033[38;5;208mPx\033[38;5;255mosxbP4$$$$$$~       \033[38;5;145m------\033[38;5;103m:\033[0m
  \033[38;5;103m:\033[38;5;145m------      \033[38;5;255m:$$$4Pbbb4444bs~=\033[38;5;208m*xxdd\033[38;5;221mddbbbbbbbbbbbbbbbPPPPPPPPPPPPPPPPPP\033[38;5;208mPPPbx*\033[38;5;255mosdbPP4$$$$$$+       \033[38;5;145m------\033[38;5;103m:\033[0m
  \033[38;5;103m:\033[38;5;145m------      \033[38;5;255m=$$$4PbxbbbbPPPPx+===\033[38;5;208mo*sxxxxxxddddddbbbb\033[38;5;221mbb\033[38;5;208mbbbbbbbbbbbbbdxs\033[38;5;255mss*sxdddPPP44$$$$$d       \033[38;5;145m------\033[38;5;103m:\033[0m
  \033[38;5;103m:\033[38;5;145m------      \033[38;5;255m=$$44bbbbddddPPbPPPbds*oo+=o++o++oo**o*\033[38;5;208m*sss\033[38;5;255ms*s*ss*ss*sxsxdddxxbdbdbbPP4$$$$$d       \033[38;5;145m------\033[38;5;103m:\033[0m
  \033[38;5;103m:------      \033[38;5;255mP$$4PbdxxxdsxbdbbbdddPbbbPbbdddddddddxddsxxbdxddbddddddbdbbddxddbdbbbP4$$$$$4'      \033[38;5;103m------:\033[0m
  \033[38;5;103m:------     \033[38;5;255m;$$4bbPbdxddxxdxxdxdddddddbdbbbddbxddbddddddbbdddbbddxddddxddddbdxddbdP44$$$$$*\033[38;5;237m.     \033[38;5;103m------:\033[0m
  \033[38;5;103m:------    \033[38;5;255m'4$4Pbbddxdddxxs*ssxsxxxxxxdxdsxxxdxxxbxxdsdxxddddxdxddbdbddddxxxxxxdbPdb4$$$$$$=     \033[38;5;103m------:\033[0m
  \033[38;5;103m:------   \033[38;5;255m'P$$PPbxxdxxddss*s*sdss*sxxossdssxdxxdsdxsd*xxdxdxxxsdddddddddxddxxddbdbPP44$$$$$$~    \033[38;5;103m------:\033[0m
  \033[38;5;102m'\033[38;5;103m------  \033[38;5;255m=P$$444bdddxdbxxxbdxddsxdddxsssdxxsdxxddsbxxxxxdxxxddxdddxxddxdddxddxdxdxbbP44$$$$$$s   \033[38;5;103m------:\033[0m
  \033[38;5;102m'\033[38;5;103m------\033[38;5;59m.\033[38;5;255mo$$$4PPbdddxsxsxxxxxxxsxxssssxsddsxxsdxdxxxddxdsdxdssdddbddxxdddddxxxdddbddddP44$$$$$$x` \033[38;5;103m------:\033[0m
  \033[38;5;102m'\033[38;5;103m------\033[38;5;255ms$$$$4bPbxxxdxxxxdxxxxsxddxxssxxsxsxxxxdxxdddxxxddsdxddddddddddxbdddddbbddbbbddddb4$$$$$P:\033[38;5;103m------:\033[0m
  \033[38;5;102m'\033[38;5;103m------\033[38;5;255md$44bbbbdxss*xxsxsxdxxxxsxxxdxsxddssxxxsxxxsxdsxdxsdxdxdbdxxdbbddddddddbbbdbbdddddbP44$$$o\033[38;5;103m------:\033[0m
  \033[38;5;102m'\033[38;5;103m------\033[38;5;255md4P44Pbxsxssxxxdxxxdxxdxxsxdxdsddx*xdxddsdd*xxxxdxddxdxdxddddddbddddddxdddbddbbbxxdbP4$$$o\033[38;5;103m------:\033[0m
  \033[38;5;60m'\033[38;5;103m------\033[38;5;255mx4Px*xs+o**sxsxxdsxxxxsxxxdxxxxddddxxxsxxdxsxdsxbdxdddsddddddddddddddxddbbbPPPbbx*sxddbP4o\033[38;5;103m------:\033[0m
  \033[38;5;60m'\033[38;5;103m::::::\033[38;5;255msPbdbds*+oossddxdddxxxxddssdxxdxddsdddxxdddsddxddxxdxddxbdddbbbdxdddbddbbbbbPPPbs**sxbdbb+\033[38;5;103m::::::'\033[0m
  \033[38;5;60m'\033[38;5;103m::::::\033[38;5;255msbdbx**===sxxssxdddxxxxxxxddxxxxdxxsxddxxddsdxxdddddddddddxxddddddddxdddbbPPP44bx++=*xsPP+\033[38;5;103m::::::\033[38;5;102m'\033[0m
  \033[38;5;60m'\033[38;5;103m::::::\033[38;5;255m*dbdsx+=:;sxbddddxddxxdxxdxdddxdsxdxdxxddxxdsddddxdxxddxdxddxddddddddxdbdbPP4444*+=o+oxddo\033[38;5;103m::::::\033[38;5;102m'\033[0m
  \033[38;5;60m'\033[38;5;103m::::::\033[38;5;255msdddds~``*ddbbbbdbbbdxxxxdxdddxxsxxdbxdxxddxsddddxddxdddxdddddddddddddddbbbPP44$P~~=**xsd=\033[38;5;103m::::::\033[38;5;102m'\033[0m
  \033[38;5;59m`\033[38;5;103m::::::\033[38;5;255m=+==;-:`'~=========~~~~~~~~~~=~=~~~~=~==~==~~=~~=~~==~=~~=~~===========~====+++++;:--~~~~~\033[38;5;103m::::::\033[38;5;60m'\033[0m
   \033[38;5;60m'\033[38;5;103m::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::\033[38;5;102m:\033[0m
    \033[38;5;59m`\033[38;5;102m:\033[38;5;103m::::::::::::::::::::::::::::::\033[38;5;60m:\033[38;5;59m`\033[38;5;238m`\033[38;5;59m`\033[38;5;103m:::::::\033[38;5;60m''''''''''''''\033[38;5;103m::::::::::::::::::::::::::::::::::::::::::\033[38;5;59m`\033[0m
      \033[38;5;59m.`\033[38;5;60m':\033[38;5;102m:::::::::::::::::::::::::::\033[38;5;60m'''\033[38;5;102m:::::::\033[38;5;59m.            .\033[38;5;102m:::::::::::::::::::::::::::::::::::::\033[38;5;60m:'\033[38;5;59m`.\033[0m
ART
}

UPDATE=; [ "${1:-}" = --update ] && UPDATE=1
case "${1:-}" in -h|--help) sed -n '16,24p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;; esac
[ "${1:-}" = --logo ] && { logo; exit 0; }   # just the logo, at this terminal's size

{ : </dev/tty; } 2>/dev/null || die "Run this in a Terminal window: it asks you questions along the way."
logo
say "This installs Espressif's tools, builds the charm firmware and puts it on"
say "your board. The first run downloads about 6 GB and takes 30-60 minutes,"
say "mostly unattended. Run it again any time: finished steps are skipped."
say "${D}Log: $LOG${N}"

# ── 1. computer ─────────────────────────────────────────────────────────────
step "Check your computer"
OS=$(uname -s)
case $OS in
    Darwin) ok "macOS $(sw_vers -productVersion 2>/dev/null)" ;;
    Linux)  ok "Linux (best effort: the setup is tested on macOS)" ;;
    *)      die "This setup runs on macOS or Linux. On Windows, use a Mac or Linux machine for now." ;;
esac

need=()
for t in git cmake ninja; do command -v $t >/dev/null 2>&1 || need+=("$t"); done
command -v ffmpeg >/dev/null 2>&1 || need+=(ffmpeg)

# ESP-IDF and Espressif's tools want Python 3.10-3.13 (3.14 isn't supported yet).
pick_python() {
    local p v
    for p in python3.12 python3.13 python3.11 python3.10 python3 \
             /opt/homebrew/opt/python@3.12/bin/python3.12 /usr/local/opt/python@3.12/bin/python3.12; do
        command -v "$p" >/dev/null 2>&1 || continue
        v=$("$p" -c 'import sys; print("%d%02d" % sys.version_info[:2])' 2>/dev/null) || continue
        [ "$v" -ge 310 ] && [ "$v" -le 313 ] && { command -v "$p"; return 0; }
    done
    return 1
}
PY=$(pick_python) || need+=(python)

if [ ${#need[@]} -gt 0 ]; then
    if [ "$OS" = Darwin ]; then
        command -v brew >/dev/null 2>&1 || die "Homebrew is needed to install ${need[*]}. Install it from https://brew.sh, then run this again."
        pkgs=(); for t in "${need[@]}"; do case $t in python) pkgs+=(python@3.12) ;; *) pkgs+=("$t") ;; esac; done
        pkgs+=(dfu-util)
        say "Missing: ${need[*]}"
        yes_no "Install them with Homebrew (brew install ${pkgs[*]})?" y || die "These are required."
        run_logged "Installing ${pkgs[*]}" brew install "${pkgs[@]}" || die "brew install failed."
    else
        say "Missing: ${need[*]}. On Debian or Ubuntu, install them with:"
        say "  ${C}sudo apt install git cmake ninja-build ffmpeg python3.12 python3.12-venv libusb-1.0-0 dfu-util${N}"
        die "Install those, then run this again."
    fi
    PY=$(pick_python) || die "No Python 3.10-3.13 found after installing."
fi
# Every python3 below (ESP-IDF, Espressif's tools, board.sh) is this one.
mkdir -p "$CACHE/bin"; ln -sf "$PY" "$CACHE/bin/python3"; ln -sf "$PY" "$CACHE/bin/python"
export PATH="$CACHE/bin:$PATH"
ok "git, cmake, ninja, ffmpeg, $(python3 --version)"

# ── 2. ESP-IDF ──────────────────────────────────────────────────────────────
step "ESP-IDF for the ESP32-S31"
if [ -f "$IDF_DIR/export.sh" ] && [ "$(git -C "$IDF_DIR" rev-parse HEAD 2>/dev/null)" = "$IDF_COMMIT" ]; then
    ok "Found at $IDF_DIR"
else
    [ -e "$IDF_DIR" ] && die "$IDF_DIR exists but isn't ESP-IDF at ${IDF_COMMIT:0:9}. Move it aside (or set IDF_DIR_S31 to another folder), then run this again."
    say "The S31 needs a specific ESP-IDF revision (${IDF_COMMIT:0:9}), about 3 GB."
    mkdir -p "$(dirname "$IDF_DIR")"
    run_logged "Downloading ESP-IDF" git clone --filter=blob:none https://github.com/espressif/esp-idf.git "$IDF_DIR" || die "Couldn't download ESP-IDF."
    run_logged "Checking out ${IDF_COMMIT:0:9}" git -C "$IDF_DIR" checkout -q "$IDF_COMMIT" || die "Couldn't check out ESP-IDF."
    run_logged "Downloading its submodules" git -C "$IDF_DIR" submodule update --init --recursive --filter=blob:none || die "Couldn't download ESP-IDF's submodules."
fi
if ! ( . "$IDF_DIR/export.sh" >/dev/null 2>&1 && command -v idf.py >/dev/null ); then
    run_logged "Installing the ESP32-S31 toolchain (10-20 min)" "$IDF_DIR/install.sh" esp32s31 || die "ESP-IDF's install.sh failed."
    ( . "$IDF_DIR/export.sh" >/dev/null 2>&1 && command -v idf.py >/dev/null ) || die "ESP-IDF installed but won't activate."
fi
ok "ESP-IDF is ready"
export IDF_EXPORT_S31="$IDF_DIR/export.sh"

# ── 3. Espressif's ESP-Mosaico tools ────────────────────────────────────────
step "Espressif's ESP-Mosaico tools (Vibe Mode 0.2)"
if [ -f "$VIBE_DIR/mosaico.py" ]; then
    ok "Found at $VIBE_DIR ($(git -C "$VIBE_DIR" describe --tags 2>/dev/null || echo unknown))"
else
    mkdir -p "$(dirname "$VIBE_DIR")"
    run_logged "Downloading esp-mosaico-vibe $VIBE_TAG" git clone -q --branch "$VIBE_TAG" https://github.com/esp-mosaico/esp-mosaico-vibe "$VIBE_DIR" || die "Couldn't download esp-mosaico-vibe."
fi
if [ ! -d "$VIBE_DIR/submodule/esp-mosaico-utils/ESP-Iris" ]; then
    run_logged "Downloading esp-mosaico-utils" git -C "$VIBE_DIR" submodule update --init --recursive submodule/esp-mosaico-utils submodule/esp-mosaico-bsp || die "Couldn't download esp-mosaico-utils."
fi
[ -d "$VIBE_DIR/submodule/esp-mosaico-utils/esp-mosaico-vibe-mode" ] || die "These tools are for Vibe Mode 0.1. This setup needs the 0.2 tools ($VIBE_TAG): move $VIBE_DIR aside and run this again."
export MOSAICO_UTILS="$VIBE_DIR/submodule/esp-mosaico-utils" MOSAICO_WORKSPACE="$VIBE_DIR"
# mosaico.py works on the project linked in its workspace: point it at this repo.
link="$VIBE_DIR/projects/muse_gadget"
if [ -L "$link" ] && [ "$(readlink "$link")" != "$SDK" ]; then
    warn "The tools pointed at another checkout ($(readlink "$link")): now this one."
    rm "$link"
fi
[ -e "$link" ] || { mkdir -p "$VIBE_DIR/projects"; ln -s "$SDK" "$link"; }
ok "Tools ready"

mosaico() { ( cd "$VIBE_DIR" && python3 mosaico.py "$@" ); }

# ── 4. the board ────────────────────────────────────────────────────────────
step "Connect your ESP-Mosaico"
board_status() {   # prints "mode contract project" of the connected board, or fails
    mosaico iris device-status --project projects/muse_gadget 2>/dev/null | python3 -c '
import json, sys
text = sys.stdin.read(); i = text.find("{")
d = json.loads(text[i:]).get("device", {}) if i >= 0 else {}
if not d: sys.exit(1)
print(d.get("firmware_mode", "?"), d.get("product_contract", "?"), d.get("project_name", "?"))'
}
if ! status=$(board_status); then
    say "1. Plug the board into this computer with a USB-C ${B}data${N} cable."
    say "2. If it has never run Muse: switch it off, then hold ${B}AI${N} (top edge)"
    say "   while switching it on, until Vibe Mode's screen appears."
    say "${D}   A board still on Espressif's old demo firmware (Claw 0.4.0 or older) has no"
    say "   Vibe Mode: update it first at https://mosaico.ai/en/firmware.${N}"
    for try in 1 2 3 4 5 6; do
        pause
        status=$(board_status) && break
        warn "No board found yet. Check the cable (some only charge), and that Vibe Mode or Muse is on screen."
        [ $try -eq 6 ] && die "Still no board."
    done
fi
read -r mode contract project <<< "$status"
[ "$contract" = esp-mosaico/v2 ] || die "This board reports '$contract'. The setup needs Vibe Mode 0.2 (esp-mosaico/v2): update the board at https://mosaico.ai/en/firmware."
ok "Found it: running $project ($mode)"

# ── 5. options ──────────────────────────────────────────────────────────────
if [ -z "$UPDATE" ] || [ ! -f "$OPTS" ]; then
    step "Options"
    if yes_no "Is Espressif's Camera Module plugged into the board's left slot?" "${CAMERA:+y}"; then CAMERA=1; else CAMERA=; fi
    save_opts
fi
BDIR=$(build_dir); CFG="$BDIR/sdkconfig"; mkdir -p "$BDIR"

# ── 6. SDK token ────────────────────────────────────────────────────────────
step "Your Muse SDK token"
# Reuse a token from the other build (camera on or off), without showing it.
other="$SDK/build-muse-esp-mosaico$([ -n "$CAMERA" ] || printf -- -camera)-charm-vibe2/sdkconfig"
if ! has_token "$CFG" && has_token "$other"; then
    sed -n 's/^CONFIG_GADGET_SDK_TOKEN="\(.*\)"$/\1/p' "$other" | set_kconfig "$CFG" GADGET_SDK_TOKEN
fi
if has_token "$CFG" && { [ -n "$UPDATE" ] || yes_no "A token is already saved for this build. Keep it?" y; }; then
    ok "Using the saved token"
else
    say "Every gadget needs a token from your Muse account to pair. Getting one:"
    say "1. Sign in and open ${B}Account > SDK tokens${N}, then create a token:"
    open_url "$TOKEN_URL"
    say "2. Read the Gadget SDK Terms:"
    open_url "$TERMS_URL"
    say "3. Copy the token (it starts with ${B}mgst_${N}) and paste it here."
    say "${D}   It's hidden as you paste, stored only in this build's settings on this"
    say "   computer, and never printed. Don't share it or commit it.${N}"
    while :; do
        read -r -s -p "Token: " token </dev/tty; echo
        token=$(printf '%s' "$token" | tr -d '[:space:]')
        [[ $token =~ ^mgst_[A-Za-z0-9_-]{16,}$ ]] && break
        warn "That doesn't look like a token: it should start with mgst_. Try again."
    done
    printf '%s' "$token" | set_kconfig "$CFG" GADGET_SDK_TOKEN; unset token
    ok "Token saved (hidden)"
    warn "If this board was paired before with a different token, reset its pairing"
    warn "after the install (board Settings > Reset pairing) and pair it again."
fi

# ── 7. avatar ───────────────────────────────────────────────────────────────
APP_CACHE="$HOME/Library/Application Support/Hatch/AvatarCache"
have_clips() { [ "$OS" = Darwin ] && [ -f "$APP_CACHE/avatar_video.mp4" ]; }
if [ -z "$UPDATE" ] || [ -z "$AVATAR" ]; then
    step "Choose the avatar"
    say "  ${B}1${N}  Pixel Muse     the SDK's built-in pixel-art character"
    say "  ${B}2${N}  My Muse still  your Muse's own avatar as a picture"
    if have_clips; then
        say "  ${B}3${N}  My Muse animated  your avatar's animations from the Muse desktop app"
        def=3
    else
        say "  ${D}3  My Muse animated  needs a Mac with the Muse desktop app, signed in${N}"
        def=2
    fi
    case $AVATAR in pixel) def=1 ;; still) def=2 ;; animated) have_clips && def=3 ;; esac
    while :; do
        a=$(ask "Which one? [$def]"); a=${a:-$def}
        case $a in
            1) AVATAR=pixel; break ;;
            2) AVATAR=still; break ;;
            3) have_clips && { AVATAR=animated; break; }; warn "That needs the Muse desktop app's clips on this Mac." ;;
            *) warn "Type 1, 2 or 3." ;;
        esac
    done
    save_opts
    say "${D}You can switch between Pixel and My Muse later on the board, in"
    say "Settings > Avatar > Source. A choice saved there wins over this one.${N}"
fi
if [ "$AVATAR" = animated ]; then
    # Converted on every run, so --update picks up a new daily avatar.
    have_clips || die "The Muse desktop app's clips are gone from this Mac: run ./setup-charm.sh and choose another avatar."
    venv="$CACHE/venv"
    [ -x "$venv/bin/python" ] || run_logged "Setting up Python for the converter" python3 -m venv "$venv" || die "Couldn't create a Python venv."
    "$venv/bin/python" -c 'import numpy' 2>/dev/null || run_logged "Installing numpy" "$venv/bin/pip" install -q numpy || die "Couldn't install numpy."
    run_logged "Converting your avatar's clips" "$venv/bin/python" "$SDK/tools/muse/charm_pack.py" --output "$PACK" || die "The clip conversion failed."
    ok "Animated avatar ready ($(du -h "$PACK" | cut -f1 | tr -d ' '))"
fi
case $AVATAR in
    pixel)
        set_kconfig_bool "$CFG" MUSE_AVATAR_SYNC n
        printf '' | set_kconfig "$CFG" MUSE_AVATAR_ANIMATIONS_PACK ;;
    *)
        set_kconfig_bool "$CFG" MUSE_AVATAR_SYNC y
        set_kconfig_bool "$CFG" MUSE_AVATAR_ANIMATIONS y
        set_kconfig_bool "$CFG" MUSE_CHARM_AVATAR_MY_MUSE y
        if [ "$AVATAR" = animated ]; then printf '%s' "$PACK" | set_kconfig "$CFG" MUSE_AVATAR_ANIMATIONS_PACK
        else printf '' | set_kconfig "$CFG" MUSE_AVATAR_ANIMATIONS_PACK; fi ;;
esac
ok "Avatar: $AVATAR"

# ── 8. build ────────────────────────────────────────────────────────────────
step "Build the firmware"
say "${D}The first build takes about 10 minutes; later ones are quicker.${N}"
export MUSE_CHARM=1; [ -n "$CAMERA" ] && export MUSE_CAMERA=1 || unset MUSE_CAMERA
BUILD_LOG=/tmp/muse_build_mosaico.log   # board.sh's
# ESP-IDF's config step prints the token into the build log: scrub it, so the
# log is safe to share when asking for help.
scrub_build_log() { [ -f "$BUILD_LOG" ] && perl -pi -e 's/mgst_[A-Za-z0-9_-]+/mgst_<hidden>/g' "$BUILD_LOG"; chmod 600 "$BUILD_LOG" 2>/dev/null; }
run_logged "Building" "$SDK/tools/muse/board.sh" build mosaico; rc=$?
scrub_build_log
[ $rc -eq 0 ] || {
    grep -E "error:|CMake Error" -A3 "$BUILD_LOG" 2>/dev/null | head -20
    die "The build failed. Full build log (token removed): $BUILD_LOG"
}
ok "Built $(basename "$BDIR")"

# ── 9. install ──────────────────────────────────────────────────────────────
step "Install it on the board"
say "Keep the cable plugged in. The board restarts into Vibe Mode, installs, and"
say "comes back up running Muse (about a minute)."
run_logged "Installing" "$SDK/tools/muse/board.sh" flash mosaico || {
    warn "If the board is stuck or making noise: switch it off, hold AI while switching"
    warn "it on (Vibe Mode), and run ./setup-charm.sh --update."
    die "The install didn't finish."
}
ok "Installed and healthy"

# ── 10. pair ────────────────────────────────────────────────────────────────
if [ -z "$UPDATE" ]; then
    step "Pair it with the Muse app"
    say "On your phone, in the ${B}Muse${N} app:"
    say "1. ${B}Settings > Devices > Developer mode${N}: turn it on."
    say "2. ${B}Settings > Devices > Add Device${N} (the + in the top right)."
    say "3. Pick ${B}MuseGadget-XXXXXX${N}, then follow the board's screen: enter the"
    say "   pairing code it shows, or press ${B}AI${N} when it asks."
    say "4. Choose your Wi-Fi network when the app asks."
    pause
    [ "$AVATAR" = pixel ] || say "Your avatar appears once the board has paired and downloaded it (about 10 s)."
fi

printf '\n%s\n' "${B}${G}All set!${N}"
say "  ${B}Tap AI${N}    start a live voice call (tap again to hang up)"
say "  ${B}Hold AI${N}   send a voice note"
say "  ${B}Shake${N}     your avatar cheers · ${B}face down${N} 2 s: sleep · ${B}lift${N}: wake"
say "Rebuild and reinstall later (after pulling changes or a new avatar):"
say "  ${C}./setup-charm.sh --update${N}"
