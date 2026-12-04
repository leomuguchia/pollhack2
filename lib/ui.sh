#!/usr/bin/env bash
# lib/ui.sh — minimal terminal primitives. No alt-screen, no absolute positioning.

UI_TTY=0
[ -t 2 ] && UI_TTY=1

if [ "$UI_TTY" -eq 1 ]; then
  RST=$'\033[0m'; DIM=$'\033[2m'; BLD=$'\033[1m'
  RED=$'\033[31m'; GRN=$'\033[32m'; YEL=$'\033[33m'; CYN=$'\033[36m'
  WHT=$'\033[97m'; MAG=$'\033[35m'
  BG_GRN=$'\033[42m'; BG_RED=$'\033[41m'
else
  RST=""; DIM=""; BLD=""; RED=""; GRN=""; YEL=""; CYN=""; WHT=""; MAG=""
  BG_GRN=""; BG_RED=""
fi

line_reset() { printf '\r\033[K' >&2; }
cursor_up()  { printf '\033[%dA' "$1" >&2; }