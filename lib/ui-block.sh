#!/usr/bin/env bash
# lib/ui-block.sh — clean in-place block renderer without line wrap or duplicate frames.
# 6-chip state: challenge solve cred nominee verify vote

LAST_BLOCK_SIG=""
DRAWN_FIRST=0
DRAWN_LINES=0

# Ordered list of steps for rendering. Keep in sync with swork.sh emit_progress.
UI_STEPS=(challenge solve cred nominee verify vote)

row_render() {
  local wid="$1" county="$2" state="$3" elapsed="$4" tag="${5:-}"
  local chips="" step st
  for step in "${UI_STEPS[@]}"; do
    st="pending"
    case "$state" in
      *"${step}:done"*)        st="done" ;;
      *"${step}:run"*)         st="run"  ;;
      *"${step}:ratelimited"*) st="rl"   ;;
      *"${step}:fail"*)        st="fail" ;;
    esac
    chips+="$(_chip "$step" "$st") "
  done
  local tail=""
  if [ -n "$tag" ]; then
    if [ "${tag:0:1}" = "✓" ]; then
      tail=" ${GRN}${BLD}${tag}${RST}"
    elif [ "${tag:0:1}" = "⏳" ]; then
      tail=" ${YEL}${BLD}${tag}${RST}"
    else
      tail=" ${RED}${BLD}${tag}${RST}"
    fi
  fi
  printf "  w%-2s %s  %s %ss%s" "$wid" "$county" "$chips" "$elapsed" "$tail"
}

_chip() {
  local name="$1" state="$2"
  local pad
  # Pad to a uniform width so 6 chips line up regardless of name length.
  pad=$(printf "%-9s" "$name")
  case "$state" in
    pending) printf "${DIM}%s${RST}" "$pad" ;;
    run)     printf "${YEL}%s…${RST}" "$pad" ;;
    done)    printf "${BG_GRN}${WHT}${BLD} %s ✓ ${RST}" "$pad" ;;
    rl)      printf "${YEL}${BLD}%s ⏳${RST}" "$pad" ;;
    fail)    printf "${BG_RED}${WHT}${BLD} %s ✗ ${RST}" "$pad" ;;
  esac
}

_strip_ansi() {
  sed -E 's/\x1b\[[0-9;]*[a-zA-Z]//g' <<<"$1"
}

# Keep rows strictly under terminal width so terminals never wrap onto a second line.
_fit_row() {
  local row="$1" width="$2"
  local max_cols=$(( width > 4 ? width - 1 : width ))
  local plain plen
  plain=$(_strip_ansi "$row")
  plen=${#plain}
  if [ "$plen" -le "$max_cols" ]; then
    printf "%s\033[K" "$row"
  else
    printf "%s\033[K" "${plain:0:$max_cols}"
  fi
}

draw_block() {
  local title="$1" footer="$2"
  local -n rows="$3"
  local n=${#rows[@]}
  local width term_rows max_visible show has_more emitted_body_lines

  width=$(tput cols 2>/dev/null || echo 120)
  term_rows=$(tput lines 2>/dev/null || echo 40)
  max_visible=$(( term_rows - 5 ))
  [ "$max_visible" -lt 3 ] && max_visible=3

  show=$n
  has_more=0
  if [ "$show" -gt "$max_visible" ]; then
    show="$max_visible"
    has_more=1
  fi
  emitted_body_lines=$(( show + has_more ))

  local sig="$title|$footer|$emitted_body_lines"
  local i
  for (( i=0; i<show; i++ )); do
    sig+=$'\n'"$(_strip_ansi "${rows[$i]}")"
  done
  if [ "$has_more" -eq 1 ]; then
    sig+=$'\n'"more:$((n - show))"
  fi

  # Skip redraw when nothing visible changed.
  if [ "${DRAWN_FIRST:-0}" -eq 1 ] && [ "$sig" = "$LAST_BLOCK_SIG" ]; then
    return 0
  fi
  LAST_BLOCK_SIG="$sig"

  if [ "${DRAWN_FIRST:-0}" -eq 1 ] && [ "${DRAWN_LINES:-0}" -gt 0 ]; then
    cursor_up "$DRAWN_LINES"
  fi

  line_reset; printf "${MAG}${BLD}  ┌─ %s ─${RST}\033[K\n" "$title" >&2
  for (( i=0; i<show; i++ )); do
    line_reset
    _fit_row "${rows[$i]}" "$width" >&2
    printf "\n" >&2
  done
  if [ "$has_more" -eq 1 ]; then
    line_reset; printf "  ${DIM}… %d more workers${RST}\033[K\n" "$((n - show))" >&2
  fi
  line_reset; printf "${MAG}${BLD}  └─ %s ─${RST}\033[K\n" "$footer" >&2

  DRAWN_FIRST=1
  DRAWN_LINES=$(( emitted_body_lines + 2 ))
}