#!/usr/bin/env bats
# The menus, driven through a fake whiptail that plays back scripted answers

load helpers

setup() {
  common_setup
  UI=whiptail
  UI_Q=$BATS_TEST_TMPDIR/answers
  mkdir -p "$UI_Q"
  ANSWER_N=0
  tput() { [[ $1 == lines ]] && echo 40 || echo 120; }
  clear() { :; }
}

# answer RC OUTPUT : queue the next answer the fake whiptail gives
answer() {
  ANSWER_N=$((ANSWER_N + 1))
  printf '%s\n%s' "$1" "$2" > "$UI_Q/$(printf %03d "$ANSWER_N")"
}

# Writes the widget's answer to stderr, as whiptail does
whiptail() {
  log_call "whiptail $*"
  local f rc
  f=$(ls "$UI_Q" | sort | head -1)
  [[ -n $f ]] || { echo "unexpected dialog: $*" >&3; return 255; }
  rc=$(head -1 "$UI_Q/$f")
  tail -n +2 "$UI_Q/$f" >&2
  rm -f "$UI_Q/$f"
  return "$rc"
}

@test "ui_tags reads both whiptail's quoted and dialog's plain output" {
  [ "$(ui_tags '"a" "b"' | xargs)" = "a b" ]
  [ "$(ui_tags $'a\nb' | xargs)" = "a b" ]
}

@test "the general checklist starts with every task ticked" {
  select_defaults general
  answer 0 "update"
  t ui_general
  grep -qF "numlock ${TASK_LABEL[numlock]} ON" "$STUB_LOG"
}

@test "ticking in the general checklist sets the selection" {
  select_defaults general
  answer 0 $'update\nquickemu'
  t ui_general
  [ "$(selected_tasks | xargs)" = "update quickemu" ]
}

@test "Cancel in a checklist keeps the previous selection" {
  select_defaults general
  answer 1 ""
  t ui_general
  [ "$(count_selected general)" -eq "$(section_tasks general | wc -l)" ]
}

@test "picking a desktop ticks all its tweaks, then the checklist can untick some" {
  answer 0 gnome
  answer 0 "$(section_tasks gnome | grep -v gnome_shred)"
  answer 0 "appindicator"
  t ui_desktop
  [ "$DESKTOP" = gnome ]
  [ "$(count_selected gnome)" -eq $(( $(section_tasks gnome | wc -l) - 1 )) ]
  [ -z "${SELECTED[gnome_shred]:-}" ]
  # The checklist offered every task ticked, bar the ones that are off unless picked
  local id
  for id in $(section_tasks gnome); do grep -qF "$id ${TASK_LABEL[$id]} ${TASK_DEFAULT[$id]^^}" "$STUB_LOG"; done
}

@test "switching desktop drops the old desktop's tasks" {
  answer 0 cosmic; answer 0 "$(section_tasks cosmic)"
  t ui_desktop
  answer 0 plasma; answer 0 "$(section_tasks plasma)"
  t ui_desktop
  [ "$DESKTOP" = plasma ] && [ "$(count_selected cosmic)" -eq 0 ]
}

@test "'No desktop change' clears the desktop" {
  answer 0 cosmic; answer 0 "$(section_tasks cosmic)"
  t ui_desktop
  answer 0 none
  t ui_desktop
  [ -z "$DESKTOP" ] && [ "$(count_selected cosmic)" -eq 0 ]
}

@test "the desktop list marks the desktop you're logged into" {
  XDG_CURRENT_DESKTOP=KDE
  answer 1 ""
  t ui_desktop
  grep -q "KDE Plasma  (you're logged into it)" "$STUB_LOG"
}

@test "main menu: pick GNOME, then review and apply" {
  answer 0 desktop
  answer 0 gnome
  answer 0 "$(section_tasks gnome)"
  answer 0 $'appindicator\nvitals'
  answer 0 apply
  answer 0 ""          # review: Apply
  t ui_main
  [ "$DESKTOP" = gnome ]
  [ "$(count_selected gnome)" -gt 0 ] && [ "$(count_selected general)" -gt 0 ]
  [ "$(selected_extensions | xargs)" = "appindicator vitals" ]
  grep -q "GNOME extensions     \[2 picked\]" "$STUB_LOG"
  grep -q -- "--yes-button Apply --no-button Back --yesno" "$STUB_LOG"
}

@test "main menu: Back from review returns to the menu, Quit gives up" {
  answer 0 apply
  answer 1 ""          # review: Back
  answer 0 quit
  run ui_main
  [ "$status" -eq 1 ]
}

@test "main menu: Esc quits" {
  answer 255 ""
  run ui_main
  [ "$status" -eq 1 ]
}

@test "review with nothing selected says so" {
  answer 0 ""          # msgbox
  run ui_review
  [ "$status" -eq 1 ]
  grep -q "Nothing is selected" "$STUB_LOG"
}

@test "the review lists the tasks in run order" {
  SELECTED=([quickemu]=1 [update]=1)
  answer 0 ""
  t ui_review
  grep -q "^  1\. System update first" "$STUB_LOG"
  grep -q "^  2\. Quickemu" "$STUB_LOG"
}

@test "ui_detect falls back to dialog, then installs libnewt" {
  unset -f whiptail
  stub_cmd dialog
  local oldpath=$PATH
  PATH=$STUB_BIN
  hash -r
  t ui_detect && [ "$UI" = dialog ]
  /usr/bin/rm "$STUB_BIN/dialog"; hash -r
  t ui_detect || true
  PATH=$oldpath
  called "pacman -S --needed --noconfirm libnewt"
}

@test "ui_size stays within sane bounds" {
  tput() { [[ $1 == lines ]] && echo 10 || echo 40; }
  t ui_size
  [ "$UI_H" -ge 15 ] && [ "$UI_W" -ge 60 ] && [ "$UI_L" -ge 4 ]
  tput() { [[ $1 == lines ]] && echo 100 || echo 300; }
  t ui_size
  [ "$UI_W" -le 96 ]
}

@test "picking GNOME offers the extensions, with the defaults ticked" {
  answer 0 gnome
  answer 0 "$(section_tasks gnome)"
  answer 0 $'caffeine\nclipboard'
  ext_select_defaults
  t ui_desktop
  grep -qF "appindicator ${EXT_LABEL[appindicator]} ON" "$STUB_LOG"
  grep -qF "caffeine ${EXT_LABEL[caffeine]} OFF" "$STUB_LOG"
  [ "$(selected_extensions | xargs)" = "caffeine clipboard" ]
}

@test "no extensions checklist when the extensions task is unticked, or for other desktops" {
  answer 0 gnome
  answer 0 "$(section_tasks gnome | grep -v gnome_extensions)"
  t ui_desktop
  ! grep -qF -- "--title  GNOME extensions " "$STUB_LOG"
  answer 0 cosmic; answer 0 "$(section_tasks cosmic)"
  t ui_desktop
  ! grep -qF -- "--title  GNOME extensions " "$STUB_LOG"
}

@test "the main menu only shows GNOME extensions when GNOME is picked" {
  answer 0 quit
  run t ui_main
  ! grep -qF "GNOME extensions     [" "$STUB_LOG"
}

@test "the review lists the picked extensions under their task" {
  SELECTED=([gnome_extensions]=1)
  EXT_SELECTED=([caffeine]=1 [vitals]=1)
  answer 0 ""
  t ui_review
  grep -q "^       - Caffeine" "$STUB_LOG"
  grep -q "^       - Vitals" "$STUB_LOG"
}
