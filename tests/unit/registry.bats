#!/usr/bin/env bats
# Task registry, selection, command line and the run loop

load helpers

setup() { common_setup; }

@test "every registered task has a function, a valid section and a label" {
  local id
  for id in "${TASK_IDS[@]}"; do
    declare -F "task_$id" >/dev/null || { echo "no task_$id"; return 1; }
    [[ ${TASK_SECTION[$id]} =~ ^(general|cosmic|plasma|gnome)$ ]] || { echo "bad section for $id"; return 1; }
    [[ -n ${TASK_LABEL[$id]} ]] || { echo "no label for $id"; return 1; }
    (( ${#TASK_LABEL[$id]} <= 70 )) || { echo "label too long for the menus: $id"; return 1; }
  done
}

@test "task ids are unique" {
  [ "$(printf '%s\n' "${TASK_IDS[@]}" | sort | uniq -d)" = "" ]
}

@test "every task_ function is registered" {
  local f
  for f in $(declare -F | awk '$3 ~ /^task_/ { sub(/^task_/, "", $3); print $3 }'); do
    is_task "$f" || { echo "task_$f is not registered"; return 1; }
  done
}

@test "every task is on by default, bar the fallback and the password copy" {
  local id
  for id in "${TASK_IDS[@]}"; do
    [[ $id == gnome_greeter_greetd || $id == *_secrets ]] && { [ "${TASK_DEFAULT[$id]}" = off ]; continue; }
    [ "${TASK_DEFAULT[$id]}" = on ]
  done
}

@test "each desktop has its own tasks" {
  [ "$(section_tasks cosmic | wc -l)" -ge 10 ]
  [ "$(section_tasks plasma | wc -l)" -ge 10 ]
  [ "$(section_tasks gnome | wc -l)" -ge 10 ]
  [ "$(section_tasks general | wc -l)" -ge 25 ]
}

@test "the general section has the options asked for" {
  local id
  for id in quickemu kvm numlock ufw printing paru starship ollama virtualbox; do
    [ "${TASK_SECTION[$id]}" = general ]
  done
}

pos() { local i; for i in "${!TASK_IDS[@]}"; do [[ ${TASK_IDS[$i]} == "$1" ]] && echo "$i"; done; }

@test "run order: update first, desktop setup, general, then the late desktop steps" {
  [ "${TASK_IDS[0]}" = update ]
  (( $(pos cosmic_desktop) < $(pos flatpak) ))
  (( $(pos gnome_greeter) < $(pos flatpak) ))
  (( $(pos plasma_sddm) < $(pos flatpak) ))
  (( $(pos brave) < $(pos cosmic_dock) ))
  (( $(pos brave) < $(pos gnome_dash) ))
  (( $(pos cosmic_remove_others) < $(pos cosmic_defaults) ))
  (( $(pos gnome_remove_others) < $(pos gnome_defaults) ))
  # regreet needs greetd, which the COSMIC package removal takes away
  (( $(pos plasma_remove_gnome) < $(pos plasma_remove_cosmic) ))
  (( $(pos plasma_desktop) < $(pos plasma_remove_cosmic) ))
  # Num Lock reads which desktops are installed
  (( $(pos cosmic_desktop) < $(pos numlock) ))
}

@test "--list prints every task id" {
  run main --list
  [ "$status" -eq 0 ]
  local id
  for id in "${TASK_IDS[@]}"; do [[ $output == *"$id"* ]]; done
}

@test "--help and --version" {
  run bash "$TOOLBOX" --help
  [ "$status" -eq 0 ] && [[ $output == *"--desktop NAME"* ]]
  run bash "$TOOLBOX" --version
  [ "$output" = "Artix Linux Toolbox $TOOLBOX_VERSION" ]
}

@test "parse_args rejects an unknown desktop and option, accepts kde for plasma" {
  run parse_args --desktop windows
  [ "$status" -eq 1 ]
  run parse_args --bogus
  [ "$status" -eq 1 ]
  parse_args --desktop KDE
  [ "$DESKTOP" = plasma ]
  parse_args --desktop=gnome --yes -n
  [ "$DESKTOP" = gnome ] && [ "$ASSUME_YES" = 1 ] && [ "$DRY_RUN" = 1 ]
}

@test "default selection: all general tasks plus the chosen desktop's" {
  DESKTOP=gnome
  select_from_args
  [ "$(count_selected general)" -eq "$(section_tasks general | wc -l)" ]
  # every GNOME task except the ones that are off unless picked (the greetd fallback)
  local id on=0
  for id in $(section_tasks gnome); do [[ ${TASK_DEFAULT[$id]} == on ]] && on=$((on + 1)); done
  [ "$(count_selected gnome)" -eq "$on" ]
  [ "$on" -lt "$(section_tasks gnome | wc -l)" ]
  [[ -z ${SELECTED[gnome_greeter_greetd]:-} ]]
  [ "$(count_selected cosmic)" -eq 0 ]
  [ "$(count_selected plasma)" -eq 0 ]
}

@test "--no-general leaves the general tasks out" {
  DESKTOP=cosmic NO_GENERAL=1
  select_from_args
  [ "$(count_selected general)" -eq 0 ]
  [ "$(count_selected cosmic)" -gt 0 ]
}

@test "--only picks exactly those tasks, in run order" {
  ONLY=numlock,update,quickemu
  select_from_args
  [ "$(selected_tasks | xargs)" = "update numlock quickemu" ]
}

@test "--skip drops tasks" {
  DESKTOP=plasma SKIP=ollama,plasma_kwin
  select_from_args
  [ -z "${SELECTED[ollama]:-}" ] && [ -z "${SELECTED[plasma_kwin]:-}" ]
  [ -n "${SELECTED[ufw]}" ]
}

@test "unknown ids in --only or --skip are an error" {
  ONLY=nope
  run select_from_args
  [ "$status" -eq 1 ] && [[ $output == *"unknown task 'nope'"* ]]
  ONLY= SKIP=nope2
  run select_from_args
  [ "$status" -eq 1 ]
}

@test "a selection mixing two desktops is refused" {
  ONLY=cosmic_greeter,gnome_greeter
  select_from_args
  run check_selection
  [ "$status" -eq 1 ] && [[ $output == *"mixes desktops"* ]]
}

@test "an empty selection is refused" {
  run check_selection
  [ "$status" -eq 1 ]
}

@test "current_desktop reads XDG_CURRENT_DESKTOP" {
  XDG_CURRENT_DESKTOP=COSMIC;  [ "$(current_desktop)" = cosmic ]
  XDG_CURRENT_DESKTOP=KDE;     [ "$(current_desktop)" = plasma ]
  XDG_CURRENT_DESKTOP=GNOME;   [ "$(current_desktop)" = gnome ]
  XDG_CURRENT_DESKTOP=;        [ -z "$(current_desktop)" ]
}

@test "refuse_root stops root (the tests run as root)" {
  run refuse_root
  [ "$status" -eq 1 ] && [[ $output == *"as root"* ]]
  SUDO_USER=tester run refuse_root
  [[ $output == *"don't run this with sudo"* ]]
}

@test "check_system accepts Artix and --force" {
  check_system
  FORCE=1 check_system
}

@test "run_tasks records results and keeps going after an ordinary failure" {
  task_t_ok() { :; }; task_t_bad() { return 1; }; task_t_after() { :; }
  task t_ok general "ok"; task t_bad general "bad"; task t_after general "after"
  SELECTED=([t_ok]=1 [t_bad]=1 [t_after]=1)
  t run_tasks
  [ "${RESULT[t_ok]}" = ok ] && [ "${RESULT[t_bad]}" = failed ] && [ "${RESULT[t_after]}" = ok ]
}

@test "run_tasks stops at a fatal (exit 2) failure" {
  task_t_fatal() { return 2; }; task_t_after() { :; }
  task t_fatal general "fatal"; task t_after general "after"
  SELECTED=([t_fatal]=1 [t_after]=1)
  t run_tasks
  [ "${RESULT[t_fatal]}" = fatal ] && [ -z "${RESULT[t_after]:-}" ]
  run summary
  [ "$status" -eq 1 ]
  [[ $output == *"Failed:"*"- fatal"* && $output == *"Not run"* ]]
}

@test "a task runs in a subshell: its exit and cd don't leak" {
  task_t_exit() { cd /; exit 0; }
  task t_exit general "exits"
  SELECTED=([t_exit]=1)
  local here=$PWD
  t run_tasks
  [ "$PWD" = "$here" ] && [ "${RESULT[t_exit]}" = ok ]
}

@test "dry run runs nothing" {
  task_t_x() { touch "$HOME/ran"; }
  task t_x general "x"
  SELECTED=([t_x]=1) DRY_RUN=1
  t run_tasks
  [ ! -e "$HOME/ran" ] && [ "${RESULT[t_x]}" = dry ]
}

@test "a task waiting for the next run (exit 3) is recorded as later, not ok" {
  task_t_wait() { defer "needs the new desktop"; return; }
  task t_wait general "waits"
  SELECTED=([t_wait]=1)
  t run_tasks
  [ "${RESULT[t_wait]}" = later ]
}

summary_for() {
  # summary_for DESKTOP ID=RESULT...
  DESKTOP=$1; shift
  SELECTED=() RESULT=()
  local kv
  for kv; do SELECTED[${kv%%=*}]=1; RESULT[${kv%%=*}]=${kv#*=}; done
  LOG_FILE=/tmp/x.log
  kernel_updated() { return 1; }
  run summary
}

@test "summary after a GNOME migration from COSMIC: reboot, pick GNOME, finish" {
  XDG_CURRENT_DESKTOP=COSMIC
  summary_for gnome gnome_desktop=ok gnome_greeter=ok gnome_remove_others=later ufw=ok
  [ "$status" -eq 0 ]
  [[ $output == "GNOME migration: 3 of 4 tasks done, 1 waiting for the next run."* ]]
  [[ $output == *"Waiting until you are logged into GNOME:"*"Remove KDE Plasma and COSMIC with all their apps"* ]]
  [[ $output == *" 1. Reboot:  sudo reboot"* ]]
  [[ $output == *" 2. At the login screen, pick GNOME from the session list"* ]]
  [[ $output == *" 3. Open a terminal in GNOME and finish the migration:"*"--desktop gnome --no-general --yes"* ]]
  # The per-task list stays in the log
  [[ $output != *"[ OK ]"* ]]
}

@test "summary when already in the new desktop: no login step" {
  XDG_CURRENT_DESKTOP=GNOME
  summary_for gnome gnome_greeter=ok
  [[ $output == *" 1. Reboot:  sudo reboot"* ]]
  [[ $output != *"press F3"* ]]
}

@test "summary with nothing pending says you're set" {
  summary_for "" ufw=ok wget=ok
  [[ $output == "2 of 2 tasks done."* ]]
  [[ $output == *" 1. Nothing. You're all set."* ]]
}

@test "summary asks for a log out after new groups" {
  summary_for "" kvm=ok
  echo libvirt > "$NOTES_FILE.groups"; echo kvm >> "$NOTES_FILE.groups"
  run summary
  [[ $output == *"Log out and back in, so your new groups (kvm, libvirt) take effect."* ]]
}

@test "summary says to reboot after a kernel update" {
  summary_for "" update=ok
  kernel_updated() { return 0; }
  run summary
  [[ $output == *"Reboot (the kernel was updated)"* ]]
}

@test "summary after failures: what failed, and the command to redo it" {
  summary_for "" ufw=failed wget=ok rclone=
  [ "$status" -eq 1 ]
  [[ $output == *"1 of 3 tasks done, 1 failed."* ]]
  [[ $output == *"Failed:"*"UFW firewall"* ]]
  [[ $output == *"Not run (the run stopped at a failure): 1 tasks"* ]]
  [[ $output == *"--only ufw,rclone --yes"* ]]
}

@test "summary lists notes" {
  task_t_ok() { :; }
  task t_ok general "ok"
  SELECTED=([t_ok]=1)
  RESULT=([t_ok]=ok)
  note "reboot please" >/dev/null
  run summary
  [ "$status" -eq 0 ] && [[ $output == *"1 of 1 tasks done."* && $output == *"Good to know:"*"reboot please"* ]]
}

# --- Finishing in the new desktop ----------------------------------------------
queue_for() {
  # queue_for DESKTOP ID... : tally those ids as waiting, then queue
  DESKTOP=$1; shift
  SELECTED=() RESULT=()
  local id
  for id; do SELECTED[$id]=1; RESULT[$id]=later; done
  tally
  queue_finish >/dev/null
}

@test "a move started from the old desktop queues the waiting tasks for the first login into the new one" {
  XDG_CURRENT_DESKTOP=COSMIC
  queue_for gnome gnome_remove_others gnome_look
  [ "$FINISH_QUEUED" = gnome ]
  local entry=$HOME/.config/autostart/artix-toolbox-finish.desktop dir=$HOME/.local/state/artix-toolbox/finish
  grep -qx 'OnlyShowIn=GNOME;' "$entry"
  grep -qx "Exec=$dir/launch" "$entry"
  [ -x "$dir/artix-toolbox.sh" ] && [ -x "$dir/finish" ] && [ -x "$dir/launch" ]
  grep -qF -- "--desktop gnome --only gnome_remove_others,gnome_look --yes" "$dir/finish"
  bash -n "$dir/finish" && sh -n "$dir/launch"
}

@test "nothing is queued when you're already in the new desktop, or nothing waits" {
  XDG_CURRENT_DESKTOP=GNOME
  queue_for gnome gnome_look
  [ -z "$FINISH_QUEUED" ]
  XDG_CURRENT_DESKTOP=COSMIC
  queue_for gnome
  [ -z "$FINISH_QUEUED" ]
  [ ! -e "$HOME/.config/autostart/artix-toolbox-finish.desktop" ]
}

@test "with --only and no --desktop, the waiting desktop task names the desktop" {
  XDG_CURRENT_DESKTOP=COSMIC
  queue_for "" numlock plasma_remove_cosmic
  [ "$FINISH_QUEUED" = plasma ]
  grep -qx 'OnlyShowIn=KDE;' "$HOME/.config/autostart/artix-toolbox-finish.desktop"
}

@test "the queued finish removes its autostart entry, then runs the waiting tasks" {
  XDG_CURRENT_DESKTOP=COSMIC
  queue_for gnome gnome_remove_others
  local dir=$HOME/.local/state/artix-toolbox/finish
  printf '#!/bin/sh\necho "toolbox $*" >> "%s"\n' "$STUB_LOG" > "$dir/artix-toolbox.sh"
  bash "$dir/finish" </dev/null || true
  [ ! -e "$HOME/.config/autostart/artix-toolbox-finish.desktop" ]
  called "toolbox --desktop gnome --only gnome_remove_others --yes"
}

@test "the finish launcher opens GNOME Console with the finish script" {
  XDG_CURRENT_DESKTOP=COSMIC
  queue_for gnome gnome_remove_others
  stub_cmd sleep
  stub_cmd kgx
  "$HOME/.local/state/artix-toolbox/finish/launch"
  called "kgx -- $HOME/.local/state/artix-toolbox/finish/finish"
}

@test "summary after queueing: the terminal opens on its own at login" {
  XDG_CURRENT_DESKTOP=COSMIC
  FINISH_QUEUED=gnome
  summary_for gnome gnome_desktop=ok gnome_remove_others=later
  [[ $output == *" 2. At the login screen, pick GNOME from the session list"* ]]
  [[ $output == *" 3. When you log into GNOME, a terminal opens on its own and finishes the"* ]]
  [[ $output == *"If no terminal opens, run:  $HOME/.local/state/artix-toolbox/finish/finish"* ]]
  [[ $output != *"--no-general"* ]]
}
