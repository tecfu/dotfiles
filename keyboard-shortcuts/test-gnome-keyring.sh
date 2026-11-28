#!/bin/bash
# Test harness for keyboard-shortcuts/gnome-keyring.sh. Every run happens against a
# throwaway HOME, a canned probe (KEYRING_PROBE_CMD) and a no-op systemctl
# (KEYRING_SYSTEMCTL), so it never touches this machine's dbus services dir, units, or
# autostart - and it can reproduce all five classifications, including the 25 s stall,
# without a GNOME session or a keyring.
#
# What is pinned is the part that was wrong in the field: a shadow whose Exec exits 0
# must be classified as the stall and repaired to a nonzero exit, while a box whose
# keyring *answers* must be reported healthy and left alone. A check that disables
# working keyrings would be worse than no check, so that direction has a case too.
#
# Usage: bash keyboard-shortcuts/test-gnome-keyring.sh
# Exit:  0 all green, 1 something failed.
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$DIR/gnome-keyring.sh"
T="$(mktemp -d /tmp/gnome-keyring-test-XXXXXX)"
trap 'rm -rf "$T"' EXIT

pass=0
fail=0
ck() { # ck <label> <command...>
  local label="$1"; shift
  if "$@" >/dev/null 2>&1; then
    printf 'ok   %s\n' "$label"; pass=$((pass + 1))
  else
    printf 'FAIL %s\n' "$label"; fail=$((fail + 1))
  fi
}
lacks() { ! "$@"; }

# run <home> <probe-output> <args...>  ->  stdout+stderr in $T/out, rc in $T/rc
run() {
  local home="$1" probe="$2"; shift 2
  local rc=0
  set +e
  env HOME="$home" XDG_CURRENT_DESKTOP=GNOME WAYLAND_DISPLAY= DISPLAY=:0 \
      KEYRING_PROBE_CMD="printf '%s\n' '$probe'" \
      KEYRING_SYSTEMCTL="true" KEYRING_GSD_RUNNING=1 \
      bash "$SCRIPT" "$@" >"$T/out" 2>&1 || rc=$?
  set -e
  echo "$rc" > "$T/rc"
}

mkhome() { # mkhome <dir> <exec-line>  - a HOME with the four shadows at a given Exec
  local h="$1" exec="$2" n
  mkdir -p "$h/.local/share/dbus-1/services"
  for n in org.gnome.keyring org.freedesktop.secrets \
           org.gnome.keyring.SystemPrompter org.gnome.keyring.PrivatePrompter; do
    printf '[D-BUS Service]\nName=%s\nExec=%s\n' "$n" "$exec" \
      > "$h/.local/share/dbus-1/services/$n.service"
  done
}

HANGS="Call failed: Connection timed out"
FALSE_EXIT="Call failed: Process org.gnome.keyring exited with status 1"
DAEMON_OK='a{ss} 1 "SSH_AUTH_SOCK" "/run/user/1000/keyring/ssh"'
NO_PKG="Call failed: The name org.gnome.keyring was not provided by any .service files"

echo "== 1. a /bin/true shadow is the stall, and is repaired =="
A="$T/true"; mkhome "$A" /bin/true
run "$A" "$HANGS" --check
ck "check reports DRIFT"        grep -q '^DRIFT' "$T/out"
ck "check exits nonzero"        test "$(cat "$T/rc")" != 0
ck "fix line names the script"  grep -q 'gnome-keyring.sh' "$T/out"

run "$A" "$HANGS"
ck "apply rewrote every shadow" lacks grep -rls '^Exec=/bin/true' "$A/.local/share/dbus-1/services"
ck "apply wrote /bin/false"     grep -qs '^Exec=/bin/false' "$A/.local/share/dbus-1/services/org.gnome.keyring.service"
ck "apply explained the 120 s"  grep -q 'service_start_timeout' "$T/out"
# The repaired box must classify clean, and stay clean on a re-run (idempotence).
run "$A" "$FALSE_EXIT" --check
ck "repaired box checks green"  test "$(cat "$T/rc")" = 0
ck "repaired box is disabled-ok" grep -q 'disabled-ok' "$T/out"
run "$A" "$FALSE_EXIT"
ck "second apply changes nothing" grep -q 'already disabled coherently' "$T/out"
ck "no shadow rewritten twice"  test "$(grep -c 'shadow .* -> /bin/false' "$T/out")" = 0

echo "== 2. the transition window (file fixed, activation still in flight) is not drift =="
run "$A" "$HANGS" --check
ck "hung activation with good files is green" test "$(cat "$T/rc")" = 0
ck "and it says so"                       grep -q 'stuck activation' "$T/out"

echo "== 3. a box whose keyring answers is left alone =="
B="$T/live"; mkdir -p "$B"
run "$B" "$DAEMON_OK" --check
ck "healthy checks green"       test "$(cat "$T/rc")" = 0
ck "healthy is named"           grep -q 'healthy' "$T/out"
run "$B" "$DAEMON_OK"
ck "apply wrote no shadows"     lacks test -d "$B/.local/share/dbus-1/services"
ck "apply says left alone"      grep -q 'left alone' "$T/out"

echo "== 4. --disable is the only path that turns a working keyring off =="
run "$B" "$DAEMON_OK" --disable
ck "disable wrote the four"     test "$(find "$B/.local/share/dbus-1/services" -type f | wc -l)" = 4
ck "disable used a nonzero exec" grep -qs '^Exec=/bin/false' "$B/.local/share/dbus-1/services/org.gnome.keyring.service"

echo "== 5. boxes that are not exposed =="
run "$T/none" "$NO_PKG" --check
ck "no package is not-applicable" grep -q 'not-applicable' "$T/out"
ck "no package exits green"     test "$(cat "$T/rc")" = 0
set +e
env HOME="$T/none" XDG_CURRENT_DESKTOP=XFCE KEYRING_GSD_RUNNING=0 \
    KEYRING_PROBE_CMD="printf 'x\n'" KEYRING_SYSTEMCTL=true \
    bash "$SCRIPT" --check > "$T/out" 2>&1; rc=$?
set -e
ck "non-GNOME DE is not-applicable" grep -q 'not-applicable' "$T/out"
ck "non-GNOME DE exits green"       test "$rc" = 0
# Two directions of the exposure rule, both pinned with KEYRING_GSD_RUNNING so neither
# host's process table can decide them. A GNOME *session* measures even while gsd is
# stopped, because the shadow files are what the next login hits; another DE does not.
set +e
env HOME="$A" XDG_CURRENT_DESKTOP=GNOME KEYRING_GSD_RUNNING=0 \
    KEYRING_PROBE_CMD="printf '%s\n' '$FALSE_EXIT'" KEYRING_SYSTEMCTL=true \
    bash "$SCRIPT" --check > "$T/out" 2>&1; rc=$?
set -e
ck "a GNOME session measures even idle" grep -q 'disabled-ok' "$T/out"
ck "and it exits green"                test "$rc" = 0
set +e
env HOME="$A" XDG_CURRENT_DESKTOP=XFCE KEYRING_GSD_RUNNING=0 \
    KEYRING_PROBE_CMD="printf '%s\n' '$FALSE_EXIT'" KEYRING_SYSTEMCTL=true \
    bash "$SCRIPT" --check > "$T/out" 2>&1; rc=$?
set -e
ck "gnome packages under another DE is unexposed" grep -q 'not-applicable' "$T/out"
ck "unexposed exits green"                        test "$rc" = 0
# The inverse, which is the case an ssh probe into a desktop box hits: XDG_CURRENT_DESKTOP
# is unset there, so the DE test must not be the only gate - gsd-media-keys must also be
# missing before the box is called unexposed. Where gsd exists, keep measuring.
set +e
env HOME="$A" XDG_CURRENT_DESKTOP= KEYRING_GSD_RUNNING=1 \
    KEYRING_PROBE_CMD="printf '%s\n' '$FALSE_EXIT'" KEYRING_SYSTEMCTL=true \
    bash "$SCRIPT" --check > "$T/out" 2>&1; rc=$?
set -e
ck "ssh into a gnome box still classifies" grep -q 'disabled-ok' "$T/out"
ck "it measured, not short-circuited on DE" test "$(grep -c 'probe 0 ms' "$T/out")" = 0
ck "and exits green"                        test "$rc" = 0
set +e
env HOME="$A" XDG_CURRENT_DESKTOP= KEYRING_GSD_RUNNING=0 \
    KEYRING_PROBE_CMD="printf '%s\n' '$FALSE_EXIT'" KEYRING_SYSTEMCTL=true bash "$SCRIPT" --check > "$T/out" 2>&1; rc=$?
set -e
ck "no gsd + no DE is genuinely unexposed" grep -q 'not-applicable' "$T/out"
ck "unexposed exits green"                test "$rc" = 0

echo "== 5b. a fast but unparseable answer is deaf, not healthy =="
set +e
env HOME="$A" XDG_CURRENT_DESKTOP=GNOME KEYRING_GSD_RUNNING=1 \
    KEYRING_PROBE_CMD="printf 'garbage-from-a-tool-we-do-not-know\n'" KEYRING_SYSTEMCTL=true \
    bash "$SCRIPT" --check > "$T/out" 2>&1; rc=$?
set -e
ck "unparseable is not called healthy" lacks grep -q 'healthy' "$T/out"
ck "unparseable is reported nonzero"   test "$rc" != 0

echo "== 6. an unexplained stall is reported, never papered over =="
C="$T/deaf"; mkdir -p "$C"
run "$C" "$HANGS" --check
ck "no shadows + timeout is not silent" test "$(cat "$T/rc")" != 0
ck "it is not called drift"             lacks grep -q '^DRIFT' "$T/out"
run "$C" "$HANGS"
ck "apply refuses to write"             lacks test -d "$C/.local/share/dbus-1/services"
ck "apply says it refused"              grep -q 'refusing to write' "$T/out"

echo "== 7. --dry-run never writes =="
D="$T/dry"; mkhome "$D" /bin/true
# DRY_RUN is an env, not a flag - that is the ../INSTALL.sh --dry-run convention.
set +e
env HOME="$D" XDG_CURRENT_DESKTOP=GNOME DRY_RUN=1 \
    KEYRING_PROBE_CMD="printf '%s\n' '$HANGS'" KEYRING_SYSTEMCTL=true \
    bash "$SCRIPT" > "$T/out" 2>&1
set -e
ck "dry-run announces"        grep -q 'DRY-RUN: write' "$T/out"
ck "dry-run left /bin/true"   grep -qs '^Exec=/bin/true' "$D/.local/share/dbus-1/services/org.gnome.keyring.service"

echo "== 8. --help and unknown flags =="
ck "help mentions the modes"  bash "$SCRIPT" --help
ck "help lists --check"       bash -c "bash '$SCRIPT' --help | grep -q -- '--check'"
set +e
env HOME="$T/none" XDG_CURRENT_DESKTOP=GNOME bash "$SCRIPT" --bogus >/dev/null 2>&1
rc=$?
set -e
ck "unknown flag exits 2"     test "$rc" = 2

echo
echo "passed $pass, failed $fail"
[ "$fail" = 0 ]
