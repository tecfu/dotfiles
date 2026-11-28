#!/bin/bash
# Keep the GNOME keybindings this component installs responsive.
#
# Why this lives next to the shortcut installer: on a GDM-autologin desktop box,
# `ctrl+alt+t` (shortcuts.conf's `app alacritty` binding) took 25.4 s to open a
# terminal, and the time was not in alacritty. gnome-settings-daemon's media-keys
# plugin asks the keyring daemon for the session environment *before every app
# launch*, so that one D-Bus call is on the critical path of every binding here:
#
#   03:07:28.140  gsd-media-keys -> org.gnome.keyring GetEnvironment    (never answered)
#   03:07:53.147  gsd-media-keys -> systemd1 StartTransientUnit app-gnome-alacritty-*.scope
#
# 25.03 s = GDBus' default timeout, exactly. The cause was a *disabling* switch that
# used the wrong exit code: a D-Bus activation shadow whose Exec is /bin/true starts,
# exits 0 without ever claiming the name, and dbus fails a pending activation only
# when the child exits NONZERO or cannot be exec'd - so every caller waits for its own
# timeout instead of being told "no service". The same stall hit xdg-desktop-portal
# ("Failed to create secret proxy ... Timeout was reached", 26 s) on the secrets name.
#
# Measured per activation, same box, fresh bus:
#   Exec=/bin/true                    25035 ms  Connection timed out
#   Exec=/bin/false                       6-9 ms  Process ... exited with status 1
#   Exec=<missing binary>                  7 ms  Failed to execute program ...
#   packaged gnome-keyring-daemon           17 ms  succeeds, returns an empty env dict
#
# So a keyring that is disabled must fail FAST: `Exec=/bin/false` on the four names.
# Fast-failing is also what keeps the no-dialog promise airtight - no path through the
# bus can start the daemon, so nothing can ask for a password - whereas deleting the
# shadows (17 ms, "working" secrets) puts a live daemon in front of a login.keyring
# that autologin can never unlock, and the first secret read then reaches the prompter.
#
# This script never *silently* disables a keyring that works. Classification is by
# measurement, and "answers in <1 s" means leave the box alone.
#
# Usage:
#   gnome-keyring.sh            apply: fix a half-disabled keyring (a /bin/true shadow)
#   gnome-keyring.sh --check    read-only: classify this box, for scripts/doctor.sh
#   gnome-keyring.sh --disable  opt-in: apply the whole user-side disable switch set
#   gnome-keyring.sh --help
#
# Env: DRY_RUN=1 prints actions without writing (set by ../INSTALL.sh --dry-run).
set -e

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
. "$DIR/../lib/common.sh"

SERVICES_DIR="$HOME/.local/share/dbus-1/services"
AUTOSTART_DIR="$HOME/.config/autostart"
# The four names gnome-keyring owns: two served by the daemon itself, two by its
# prompters. All four need a nonzero exit; a live daemon is not wanted on these boxes.
NAMES=(org.gnome.keyring org.freedesktop.secrets
       org.gnome.keyring.SystemPrompter org.gnome.keyring.PrivatePrompter)
MASK_UNITS=(gnome-keyring-daemon.service gnome-keyring-daemon.socket)
# dbus gives an in-flight activation up to service_start_timeout (120 s default) before
# it reaps it; callers time out far sooner. 8 s is enough to tell "answers" from "stalls".
PROBE_TIMEOUT=8

MODE=apply
for arg in "$@"; do
  case "$arg" in
    --check)   MODE=check ;;
    --disable) MODE=disable ;;
    --help|-h) sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) install_error "unknown flag: $arg"; exit 2 ;;
  esac
done

# ---------------------------------------------------------------------------
# Classification. Sets STATE / WHY / PROBE_MS / PROBE_OUT, so --check and apply
# agree on one answer.
#   STATE: not-applicable | healthy | disabled-ok | shadow-hangs | deaf
# ---------------------------------------------------------------------------
classify() {
  STATE=not-applicable; WHY=""; PROBE_MS=0; PROBE_OUT=""
  # The DE test is the only precondition; everything else is decided by measuring, because
  # "is this box affected" has three honest answers (live daemon / no package / shadowed)
  # and only the third needs a fix.
  # An unset XDG_CURRENT_DESKTOP is not evidence of "not GNOME" - it is what an ssh
  # session into a GNOME desktop box looks like. Ask for the asker instead: the stall
  # needs gsd-media-keys to exist and a user bus to call on.
  # The stall needs the asker. A GNOME *installation* is not enough - a box that runs
  # XFCE with gnome-session packages present has the binary and no gsd in the session -
  # and an unset XDG_CURRENT_DESKTOP is not evidence of "not GNOME" either, because that
  # is what an ssh session into a desktop box looks like. So: this session is GNOME, or
  # gsd-media-keys is actually running. KEYRING_GSD_PATH / KEYRING_GSD_RUNNING are the
  # harness seams.
  local gsd=${KEYRING_GSD_PATH:-/usr/libexec/gsd-media-keys}
  local gsd_running=${KEYRING_GSD_RUNNING:-}
  if [ -z "$gsd_running" ]; then
    if pgrep -x gsd-media-keys >/dev/null 2>&1 || pgrep -f gnome-settings-daemon >/dev/null 2>&1; then
      gsd_running=1
    else
      gsd_running=0
    fi
  fi
  if [ "$(detect_de)" != "gnome" ] && [ "$gsd_running" != 1 ]; then
    WHY="no gsd-media-keys in this session (desktop is $(detect_de)), so nothing stalls on app launch"
    return 0
  fi
  if [ "$gsd_running" != 1 ] && [ ! -x "$gsd" ]; then
    WHY="GNOME reported but gsd-media-keys not running; nothing asks the keyring"
    return 0
  fi
  if [ -z "${KEYRING_PROBE_CMD:-}" ] && ! command -v busctl >/dev/null 2>&1; then
    WHY="busctl unavailable; cannot probe activation"; return 0
  fi
  local start now
  # KEYRING_PROBE_CMD lets test-gnome-keyring.sh replay classifications with no bus.
  local probe=${KEYRING_PROBE_CMD:-timeout $PROBE_TIMEOUT busctl --user call org.gnome.keyring \
    /org/gnome/keyring/daemon org.gnome.keyring.Daemon GetEnvironment}
  start=$(date +%s%N)
  PROBE_OUT="$(eval "$probe" 2>&1 | head -c 200)"
  now=$(date +%s%N); PROBE_MS=$(( (now - start) / 1000000 ))

  case "$PROBE_OUT" in
    *"not provided by any .service files"*)
      STATE=not-applicable; WHY="gnome-keyring not installed here" ;;
    *"Cannot connect to bus"*|*"Failed to connect to bus"*|*"launchd"*)
      STATE=not-applicable; WHY="no user bus reachable (headless/ssh session)" ;;
    a\{ss*|*"exited with status 1"*)
      # An empty dict from a live daemon is healthy; "status 1" is our fail-fast shadow.
      case "$PROBE_OUT" in
        *"exited with status 1"*) STATE=disabled-ok; WHY="activations fail fast (this switch)" ;;
        *)                        STATE=healthy;     WHY="daemon answers GetEnvironment" ;;
      esac ;;
    *"Connection timed out"*|*"Timeout was reached"*)
      if grep -qs '^Exec=/bin/true' "$SERVICES_DIR"/*.service 2>/dev/null; then
        STATE=shadow-hangs; WHY="a shadow exits 0, so dbus never reports the failure"
      elif grep -qs '^Exec=/bin/false' "$SERVICES_DIR"/*.service 2>/dev/null; then
        # The file is already right: an activation started before the edit is still in
        # flight, and dbus reaps it only after service_start_timeout (120 s).
        STATE=disabled-ok; WHY="already fixed; a stuck activation is still being reaped (up to 120 s)"
      else
        STATE=deaf; WHY="activation stalls with no /bin/true shadow to blame"
      fi ;;
    *)
      # A successful GetEnvironment always answers "a{ss} ..."; anything else that came
      # back fast is not a verdict we can trust, so say so instead of claiming healthy.
      if [ "$PROBE_MS" -gt 1000 ]; then STATE=deaf; WHY="activation took ${PROBE_MS} ms"
      elif printf '%s' "$PROBE_OUT" | grep -q "^a{ss"; then STATE=healthy; WHY="answered in ${PROBE_MS} ms"
      else STATE=deaf; WHY="probe returned something unclassifiable"; fi ;;
  esac
}

shadow_state() { # -> echo /bin/true | /bin/false | none
  local found=none f
  for f in "${NAMES[@]}"; do
    [ -f "$SERVICES_DIR/$f.service" ] || continue
    case "$(grep '^Exec=' "$SERVICES_DIR/$f.service" 2>/dev/null)" in
      */bin/true*) found=/bin/true ;;
      *false*) [ "$found" = none ] && found=/bin/false ;;
    esac
  done
  echo "$found"
}

# ---------------------------------------------------------------------------
shadow_write() { # one file, fail-fast, with the reason inline so nobody "tidies" it back
  local name="$1"
  local path="$SERVICES_DIR/$name.service"
  if [ "${DRY_RUN:-0}" = "1" ]; then echo "DRY-RUN: write $path (Exec=/bin/false)"; return 0; fi
  mkdir -p "$SERVICES_DIR"
  cat > "$path" <<EOF
# Written by dotfiles/keyboard-shortcuts/gnome-keyring.sh - gnome-keyring disable.
# $name must fail activation FAST. Keep the nonzero exit: a child that exits 0 without
# claiming the name leaves dbus unable to report the failure, so every caller waits out
# its own timeout (25 s for GDBus). That is what made ctrl+alt+t take 25.4 s here,
# because gsd-media-keys calls GetEnvironment before every app launch. /bin/false answers
# the same question in ~8 ms and makes an "Unlock Keyring" dialog impossible, since no
# path through the bus can start the daemon.
[D-BUS Service]
Name=$name
Exec=/bin/false
EOF
  echo "OK  shadow $name -> /bin/false"
}

autostart_hide() { # Hidden=true for the packaged XDG autostart entries, if present
  local f src
  for f in gnome-keyring-secrets gnome-keyring-ssh gnome-keyring-pkcs11; do
    [ -e "/etc/xdg/autostart/$f.desktop" ] || continue
    src="$AUTOSTART_DIR/$f.desktop"
    if [ "${DRY_RUN:-0}" = "1" ]; then echo "DRY-RUN: hide autostart $f"; continue; fi
    mkdir -p "$AUTOSTART_DIR"
    [ -f "$src" ] || cp "/etc/xdg/autostart/$f.desktop" "$src"
    grep -q '^Hidden=true' "$src" || echo 'Hidden=true' >> "$src"
    echo "OK  autostart hidden: $f"
  done
}

units_mask() {
  # KEYRING_SYSTEMCTL is the seam test-gnome-keyring.sh uses to keep a harness run from
  # masking units on the machine it runs on. Real runs leave it unset.
  local sc=${KEYRING_SYSTEMCTL:-systemctl --user} u
  for u in "${MASK_UNITS[@]}"; do
    if [ "$($sc is-enabled "$u" 2>&1)" = "masked" ]; then
      echo "OK  unit already masked: $u"; continue
    fi
    if [ "${DRY_RUN:-0}" = "1" ]; then echo "DRY-RUN: $sc mask $u"; continue; fi
    $sc mask "$u" >/dev/null 2>&1 && echo "OK  masked user unit: $u" ||
      echo "FAIL could not mask $u (is the user bus up?)"
  done
}

# /etc/pam.d is root's; this box only ever *reports* it. GDM autologin never hands PAM a
# password, so pam_gnome_keyring can't derive the keyring key - that is the source of the
# boot-time dialog, and no password typed later fixes it permanently.
pam_audit() {
  [ -r /etc/pam.d/gdm-autologin ] || return 0
  if grep -qs '^\s*session.*pam_gnome_keyring' /etc/pam.d/gdm-autologin; then
    echo "NOTE  /etc/pam.d/gdm-autologin still loads pam_gnome_keyring.so; on autologin"
    echo "      it can never unlock the keyring and only produces dialog + journal errors."
    echo "      fix (root, both gdm-autologin and gdm-password):"
    printf '%s\n' "        sudo sed -i 's/^\\(session.*pam_gnome_keyring\\)/# \\1/' /etc/pam.d/gdm-autologin /etc/pam.d/gdm-password"
  fi
  if [ -r /etc/gdm3/custom.conf ] && grep -qs '^\s*AutomaticLogin' /etc/gdm3/custom.conf; then
    echo "NOTE  GDM AutomaticLogin is on, which is why the keyring cannot be unlocked here."
  fi
}

# ---------------------------------------------------------------------------
classify
printf 'gnome-keyring: %s  [probe %s ms]' "$STATE" "${PROBE_MS:-n/a}"
if [ -n "$WHY" ]; then printf '  (%s)' "$WHY"; fi
printf '\n'

case "$MODE" in
  check)
    # Exit nonzero on a bad verdict, the way scripts/volta-root-share.sh --check does,
    # so scripts/doctor.sh maps it to FAIL (or WARN under --ci).
    case "$STATE" in
      shadow-hangs)
        echo "DRIFT a $(shadow_state)-exit shadow makes every caller wait out its timeout"
        echo "      -> ctrl+alt+t and every other gsd binding stall for 25 s on this box."
        echo "      fix: bash $DIR/gnome-keyring.sh"; exit 1 ;;
      deaf)
        echo "ERROR activation stalls with no shadow explaining it; look for a masked unit"
        echo "      still activatable, or a gnome-keyring-daemon that cannot start."; exit 1 ;;
      *) exit 0 ;;  # not-applicable / healthy / disabled-ok need no action
    esac ;;
esac

case "$STATE" in
  shadow-hangs)
    units_mask; autostart_hide
    for n in "${NAMES[@]}"; do
      if [ -f "$SERVICES_DIR/$n.service" ]; then shadow_write "$n"; fi
    done
    echo "      a hung activation for a name is only reaped after dbus's"
    echo "      service_start_timeout (120 s); calls queued behind it still time out"
    echo "      until then, so re-run --check after ~2 minutes, no re-login needed."
    pam_audit ;;
  disabled-ok)
    echo "OK  already disabled coherently; nothing to do" ;;
  healthy|not-applicable)
    if [ "$MODE" = disable ]; then
      echo "      --disable given: applying the user-side switch set anyway."
      units_mask; autostart_hide
      for n in "${NAMES[@]}"; do shadow_write "$n"; done
      pam_audit
    else
      echo "OK  left alone (keyring not in the stall path on this box);"
      echo "    run with --disable to opt in to the gnome-keyring disable"
    fi ;;
  deaf)
    echo "ERROR cannot classify; refusing to write. See --help for the measurements." ;;
esac
