#!/bin/bash
# Verify symlinks, tools, and environment for these dotfiles.
# Usage: ./scripts/doctor.sh [--ci]
#   --ci  Treat missing home symlinks as warnings (for GitHub Actions / headless).
set -euo pipefail

CI_MODE=0
for arg in "$@"; do
  case "$arg" in
    --ci) CI_MODE=1 ;;
    --help|-h)
      echo "Usage: $0 [--ci]"
      exit 0
      ;;
  esac
done

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh disable=SC1091
# shellcheck source=../lib/common.sh
. "$ROOT/lib/common.sh"

PASS=0
FAIL=0
WARN=0

ok()   { echo -e "\033[0;32mOK\033[0m    $*"; PASS=$((PASS + 1)); }
bad()  { echo -e "\033[31mFAIL\033[0m  $*"; FAIL=$((FAIL + 1)); }
warn() { echo -e "\033[33mWARN\033[0m  $*"; WARN=$((WARN + 1)); }

echo "======== dotfiles doctor ========"
echo "DOTFILES_DIR=$ROOT"
echo "HOME=$HOME"
echo "DE=$(detect_de)  session=$(detect_session)"
echo "CI_MODE=$CI_MODE"
echo ""

# Symlinks expected by INSTALL.sh
check_link() {
  local dst="$1" expected_src="$2"
  if [ -L "$dst" ]; then
    local actual
    actual="$(readlink -- "$dst" 2>/dev/null || true)"
    if [ "$actual" = "$expected_src" ]; then
      ok "symlink $dst -> $actual"
    else
      bad "symlink $dst points to $actual (expected $expected_src)"
    fi
  elif [ -e "$dst" ]; then
    warn "$dst exists but is not a symlink"
  else
    if [ "$CI_MODE" = "1" ]; then
      warn "missing $dst (expected before install in CI)"
    else
      bad "missing $dst"
    fi
  fi
}

check_link "$HOME/.ideavimrc" "$ROOT/.ideavimrc"
check_link "$HOME/.terminal" "$ROOT/.terminal"
check_link "$HOME/.vim" "$ROOT/.vim"
check_link "$HOME/.inputrc" "$ROOT/.terminal/.inputrc"
check_link "$HOME/.alacritty.toml" "$ROOT/.terminal/.alacritty.toml"

echo ""
echo "---- tools ----"
check_cmd() {
  local name="$1"
  local required="${2:-0}"
  if command -v "$name" >/dev/null 2>&1; then
    ok "$name ($(command -v "$name"))"
  else
    if [ "$required" = "1" ] && [ "$CI_MODE" != "1" ]; then
      bad "$name not found"
    else
      warn "$name not found"
    fi
  fi
}

check_cmd bash 1
check_cmd git 1
check_cmd curl
check_cmd vim
check_cmd nvim
check_cmd xsel
check_cmd sxhkd
check_cmd volta
check_cmd node
check_cmd xfconf-query

echo ""
echo "---- root volta share ----"
# scripts/volta-root-share.sh owns /usr/local/lib/volta/env, /etc/profile.d/
# volta.sh and the /root/.bashrc hook. --check is read-only and reports DRIFT if
# the farm symlink (a second spelling of $VOLTA_HOME/bin) is on root's PATH —
# the condition that made volta-shim fork-loop. Needs no root itself except to
# audit /root/.bashrc, which shows up as a DRIFT line rather than a crash.
if command -v volta >/dev/null 2>&1 || [ -d "$HOME/.volta" ]; then
  if vrs_out="$(bash "$ROOT/scripts/volta-root-share.sh" --check 2>&1 | sed 's/\x1b\[[0-9;]*m//g')"; then
    ok "root volta env matches scripts/volta-root-share.sh"
  else
    while IFS= read -r line; do
      case "$line" in
        DRIFT*)
          if [ "$CI_MODE" = "1" ]; then warn "${line#DRIFT }"; else bad "${line#DRIFT }"; fi ;;
        STALE*)
          warn "${line#STALE }" ;;
        ERROR*)
          if [ "$CI_MODE" = "1" ]; then warn "$line"; else bad "$line"; fi ;;
      esac
    done <<<"$vrs_out"
    [ "$CI_MODE" = "1" ] || echo "       fix: bash $ROOT/scripts/volta-root-share.sh"
  fi
else
  warn "volta not installed — skipping root volta share check"
fi

echo ""
echo "---- desktop integration ----"
# keyboard-shortcuts/gnome-keyring.sh --check classifies by measurement, so boxes with no
# GNOME session, no user bus, or no gnome-keyring package report "not-applicable" and are
# left alone; a /bin/true activation shadow (which costs every app launch the full D-Bus
# timeout - 25 s on the autologin desktop box) reports DRIFT with the fix line.
if krg_out="$(bash "$ROOT/keyboard-shortcuts/gnome-keyring.sh" --check 2>&1 | sed 's/\x1b\[[0-9;]*m//g')"; then
  ok "$(head -1 <<<"$krg_out")"
else
  while IFS= read -r line; do
    case "$line" in
      DRIFT*)
        if [ "$CI_MODE" = "1" ]; then warn "${line#DRIFT }"; else bad "${line#DRIFT }"; fi ;;
      ERROR*)
        if [ "$CI_MODE" = "1" ]; then warn "$line"; else bad "$line"; fi ;;
      "      "*) echo "       $line" ;;
    esac
  done <<<"$krg_out"
fi

echo ""
echo "---- submodules ----"
for path in x11-config .terminal .vim; do
  if [ -d "$ROOT/$path" ] && [ -n "$(ls -A "$ROOT/$path" 2>/dev/null || true)" ]; then
    ok "submodule present: $path"
  else
    bad "submodule missing/empty: $path"
  fi
done

echo ""
echo "======== summary: $PASS ok, $WARN warn, $FAIL fail ========"
if [ "$FAIL" -gt 0 ]; then
  exit 1
fi
exit 0
