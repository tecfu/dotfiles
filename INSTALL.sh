#!/bin/bash
# Top-level dotfiles installer.
# Idempotent where practical: safe to re-run.
set -euo pipefail

usage() {
  cat <<EOF
Usage: $0 [OPTIONS]

Installs dotfiles: symlinks configs into \$HOME, then runs each component
installer (x11-config, .terminal, .vim). Optionally applies keyboard shortcuts.

Options:
  --ignore-missing-deps  Skip configs whose dependencies are missing instead of aborting
  --keyboard-shortcuts   Also apply keyboard shortcuts (XFCE + KDE + GNOME)
  --dry-run              Print actions without changing the system
  --skip-volta           Do not install or update Volta / Node
  --update-deps          Upgrade Volta/Node and pi even if already installed
  --help                 Show this help and exit

Environment:
  DOTFILES_DIR           Override repo location (default: directory of this script)
EOF
}

DRY_RUN=0
IGNORE_MISSING_DEPS=0
KEYBOARD_SHORTCUTS=0
SKIP_VOLTA=0
UPDATE_DEPS=0

for ARG in "$@"; do
  case "$ARG" in
    --help|-h) usage; exit 0 ;;
    --ignore-missing-deps) IGNORE_MISSING_DEPS=1 ;;
    --keyboard-shortcuts) KEYBOARD_SHORTCUTS=1 ;;
    --dry-run) DRY_RUN=1 ;;
    --skip-volta) SKIP_VOLTA=1 ;;
    --update-deps) UPDATE_DEPS=1 ;;
    *)
      echo "Unknown option: $ARG" >&2
      usage >&2
      exit 1
      ;;
  esac
done

export IGNORE_MISSING_DEPS
export DRY_RUN

# Resolve repo root (allow override for non-standard clone locations)
__DIR__="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DOTFILES_DIR="${DOTFILES_DIR:-$__DIR__}"

OPENING_MESSAGE="START: $0 (DOTFILES_DIR=$DOTFILES_DIR)"
echo "$OPENING_MESSAGE"
if [ "$DRY_RUN" = "1" ]; then
  echo "DRY-RUN mode: no changes will be made"
fi

# shellcheck source=lib/common.sh
. "$DOTFILES_DIR/lib/common.sh"

# ---------------------------------------------------------------------------
# This installer runs AS THE USER: it symlinks configs into $HOME and installs
# volta/cargo/pi into the user's home. Under sudo, $HOME is /root: the configs
# land in /root and user-owned tools (e.g. xremap in ~user/.cargo/bin) are
# invisible, so dependency checks fail. Privileged steps (apt, udev, the
# /usr/local/bin wrappers) sudo themselves. If invoked via sudo, re-run as the
# invoking user instead.
# ---------------------------------------------------------------------------
if [ "$(id -u)" = "0" ]; then
  if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ] && [ -z "${DOTFILES_DROPPED:-}" ]; then
    REAL_HOME="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
    echo "INFO: invoked via sudo; re-running as $SUDO_USER (this installer targets a user HOME)"
    exec sudo -u "$SUDO_USER" env "DOTFILES_DROPPED=1" "HOME=$REAL_HOME" "USER=$SUDO_USER" "LOGNAME=$SUDO_USER" bash "$__DIR__/INSTALL.sh" "$@"
  fi
  install_error "run this as your regular user, not root: $0 installs into \$HOME and applies sudo internally where needed."
  exit 1
fi

# ---------------------------------------------------------------------------
# Preconditions
# ---------------------------------------------------------------------------
require_submodules() {
  local missing=0
  local expected=(x11-config .terminal .vim)
  for path in "${expected[@]}"; do
    if [ ! -e "$DOTFILES_DIR/$path" ] || [ -z "$(ls -A "$DOTFILES_DIR/$path" 2>/dev/null || true)" ]; then
      install_error "submodule missing or empty: $path"
      missing=1
    fi
  done
  if [ "$missing" -ne 0 ]; then
    install_error "Clone with: git clone --recurse-submodules https://github.com/tecfu/dotfiles \"$DOTFILES_DIR\""
    install_error "Or run:   git -C \"$DOTFILES_DIR\" submodule update --init --recursive"
    exit 1
  fi
}

require_submodules

# ---------------------------------------------------------------------------
# Symlinks (source -> target). Uses DOTFILES_DIR; never hard-codes ~/dotfiles.
# ---------------------------------------------------------------------------
declare -A SYMLINKS=(
  ["$DOTFILES_DIR/.ideavimrc"]="$HOME/.ideavimrc"
  ["$DOTFILES_DIR/.terminal"]="$HOME/.terminal"
  ["$DOTFILES_DIR/.vim"]="$HOME/.vim"
  ["$DOTFILES_DIR/bin/mise-debug"]="$HOME/bin/mise-debug"
  # Deliberately NOT linked: ~/.pi/agent/extensions/footer-pwd-host.ts is a
  # tracked file in the pi-agent-config repo. link_one() moves a non-symlink
  # destination aside to <.saved> before linking, so listing it here replaced
  # that tracked extension with this repo's stale copy (Sep 12, before the
  # usage.cost.total sanitizer) and left the real one as
  # footer-pwd-host.ts.saved. pi loads it from pi-agent-config; do not re-add.
)

link_one() {
  local src="$1"
  local dst="$2"

  if [ ! -e "$src" ]; then
    install_skip "source missing, not linking: $src"
    return 0
  fi

  if [ -L "$dst" ]; then
    local current
    current="$(readlink -- "$dst" 2>/dev/null || true)"
    if [ "$current" = "$src" ]; then
      echo "OK   already linked: $dst -> $src"
      return 0
    fi
    echo "INFO replacing existing symlink $dst ($current -> $src)"
    if [ "$DRY_RUN" = "1" ]; then
      echo "DRY  ln -sfn \"$src\" \"$dst\""
      return 0
    fi
    ln -sfn "$src" "$dst"
    return 0
  fi

  if [ -e "$dst" ]; then
    local backup="${dst}.saved"
    echo "INFO backing up existing path: $dst -> $backup"
    if [ "$DRY_RUN" = "1" ]; then
      echo "DRY  mv \"$dst\" \"$backup\""
      echo "DRY  ln -sfn \"$src\" \"$dst\""
      return 0
    fi
    mv "$dst" "$backup"
  fi

  echo "INFO linking $dst -> $src"
  if [ "$DRY_RUN" = "1" ]; then
    echo "DRY  ln -sfn \"$src\" \"$dst\""
    return 0
  fi
  ln -sfn "$src" "$dst"
}

mkdir -p "$HOME/.pi/agent/extensions" "$HOME/bin"

for src in "${!SYMLINKS[@]}"; do
  link_one "$src" "${SYMLINKS[$src]}"
done

# ---------------------------------------------------------------------------
# Volta (optional)
# ---------------------------------------------------------------------------
volta_has_stable_node() {
  local node_bin version
  node_bin="$(volta which node 2>/dev/null || true)"
  [ -n "$node_bin" ] && [ -x "$node_bin" ] || return 1
  version="$("$node_bin" -v 2>/dev/null || true)"
  case "$version" in
    v[0-9]*) ;;
    *) return 1 ;;
  esac
  case "$version" in
    *-*) return 1 ;;
  esac
  return 0
}

if [ "$SKIP_VOLTA" = "0" ]; then
  if ! command -v volta >/dev/null 2>&1; then
    if [ "$DRY_RUN" = "1" ]; then
      echo "DRY  would install Volta and node@lts"
    else
      apt_install curl || true
      echo "Installing volta (node version manager)..."
      curl -sSf https://get.volta.sh | bash
      export PATH="${HOME}/.volta/bin:${PATH}"
    fi
  fi
  if command -v volta >/dev/null 2>&1 && [ "$DRY_RUN" = "0" ]; then
    # node@lts, not node@latest: Volta resolves `latest` to the first row of
    # nodejs.org/dist/index.json, which can be a prerelease (Node 27 alphas sat
    # above stable 26 on that index). The `lts` alias filters on the lts field
    # and tracks the stable LTS line.
    #
    # Re-running INSTALL.sh is not an implicit upgrade: node is installed only
    # when there is no stable default runtime yet, or when --update-deps asks
    # for the latest LTS. A pre-release default fails the stable check and is
    # repaired by the same install.
    NODE_INSTALLED=0
    if [ "$UPDATE_DEPS" = "1" ] || ! volta_has_stable_node; then
      volta install node@lts
      NODE_INSTALLED=1
    fi
    NODE_BIN="$(volta which node)"
    NODE_VERSION="$("$NODE_BIN" -v)"
    case "$NODE_VERSION" in
      *-*)
        install_error "volta installed a pre-release Node ($NODE_VERSION from $NODE_BIN); refusing to leave it as default"
        exit 1
        ;;
    esac
    if [ "$NODE_INSTALLED" = "1" ]; then
      echo "OK   node $NODE_VERSION (LTS)"
    else
      echo "OK   node $NODE_VERSION already installed (stable; --update-deps to upgrade)"
    fi
  fi
else
  install_skip "Volta/Node (--skip-volta)"
fi

# ---------------------------------------------------------------------------
# fzf (fuzzy finder). .terminal's profile-autocompletion.sh sources ~/.fzf.bash
# and fzf registers the per-command completions (ssh host picker, Ctrl-R, ...).
# Without fzf those completions silently do nothing on a fresh machine, so
# install it unconditionally (CLI tool: needed on headless servers too).
# ---------------------------------------------------------------------------
if command -v fzf >/dev/null 2>&1; then
  echo "OK   fzf already installed: $(command -v fzf)"
elif [ "$DRY_RUN" = "1" ]; then
  echo "DRY  would install fzf: git clone --depth 1 https://github.com/junegunn/fzf ~/.fzf && ~/.fzf/install --all"
else
  apt_install git || true
  # Re-run safe: clone into an existing (non-empty) ~/.fzf fails; fall through
  # to the installer either way.
  git clone --depth 1 https://github.com/junegunn/fzf "$HOME/.fzf" 2>/dev/null || true
  if [ -x "$HOME/.fzf/install" ] && "$HOME/.fzf/install" --all; then
    echo "OK   fzf installed (~/.fzf; key bindings + completion wired into ~/.bashrc)"
  else
    install_skip "fzf (git clone/install failed; check network and re-run)"
  fi
fi

# ---------------------------------------------------------------------------
# pi coding agent (@earendil-works/pi-coding-agent)
# Installs pi into the user's Volta toolchain. Also installs snapshot wrappers
# in /usr/local/bin (pi, vim, nvim): when run via sudo they first copy the
# INVOKING user's config (if it exists, e.g. /home/base/.pi) into root's home,
# then run the root-owned binary. Root reads the user's config but writes ONLY
# root-owned files under /root — the user's config can never be polluted or
# locked out. Root-side changes survive until the user's copy of the same
# file changes (rsync merge, no --delete).
# 'sudo pi update ...' is re-executed as the invoking user instead: pi's
# package dir is $HOME/.pi/agent, so updating as root would only touch the
# /root/.pi snapshot (or write root-owned files into the user's home/volta).
# Invoke as 'sudo pi' — never 'sudo -E pi' (leaks HOME and env between users).
# ---------------------------------------------------------------------------
PI_PKG="@earendil-works/pi-coding-agent"
PI_BUNDLE="$HOME/.volta/tools/image/packages/$PI_PKG/lib/node_modules/$PI_PKG/dist/bundle/cli.js"
if [ "$DRY_RUN" = "1" ]; then
  if [ "$UPDATE_DEPS" = "0" ] && [ -f "$PI_BUNDLE" ] && command -v pi >/dev/null 2>&1; then
    echo "DRY  pi $PI_PKG already installed; would refresh snapshot wrappers (pass --update-deps to upgrade)"
  else
    echo "DRY  would install pi (volta install $PI_PKG) + snapshot wrappers in /usr/local/bin (pi, vim, nvim)"
  fi
elif command -v volta >/dev/null 2>&1; then
  # Only install pi when missing, or when --update-deps asks for an upgrade.
  # Otherwise every dotfiles update forced a network round trip (and an
  # implicit pi upgrade) even when the runtime was already present.
  if [ "$UPDATE_DEPS" = "1" ] || [ ! -f "$PI_BUNDLE" ] || ! command -v pi >/dev/null 2>&1; then
    volta install "$PI_PKG"
  else
    echo "OK   pi already installed ($PI_PKG; --update-deps to upgrade)"
  fi
  command -v rsync >/dev/null 2>&1 || apt_install rsync || true
  if [ -f "$PI_BUNDLE" ]; then
    # Stage via mktemp: fixed names in world-writable /tmp collide with
    # leftovers from other users and can be pre-created/hijacked.
    WRAPPER_TMP="$(mktemp)"
    cat >"$WRAPPER_TMP" <<'WRAPPER'
#!/usr/bin/env bash
# Generated by dotfiles INSTALL.sh. Runs __USER__'s Volta-managed pi via
# absolute paths (no Volta shim -> no shim recursion). Via sudo: snapshot the
# invoking user's ~/.pi into /root/.pi first (rsync mirror WITH --delete,
# save for the excludes), then run root's own pi. Root reads the user's config
# but writes ONLY root-owned files under /root — the user's config is never
# written by root, so it can never be polluted or locked out. --delete
# matters: without it, a file the user later deletes or MOVES (e.g.
# extensions/footer-pwd-host.ts, since fixed and relocated to agent/*.ts)
# survives in /root forever and keeps auto-loading against a newer core — the
# crash class this wrapper exists to prevent. Common files still merge by
# mtime; root's agent/sessions are excluded and survive.
# 'sudo pi update ...' is re-executed as the invoking user instead: pi's
# package dir is $HOME/.pi/agent, so updating as root would only touch the
# /root/.pi snapshot (or write root-owned files into the user's home/volta).
VH="__VOLTA_HOME__"
PI_BUNDLE="$VH/tools/image/packages/@earendil-works/pi-coding-agent/lib/node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js"
NODE="$(ls -1d "$VH"/tools/image/node/*/bin/node 2>/dev/null | grep -Ev '/node/[^/]*-' | sort -V | tail -n1)"
[ -f "$PI_BUNDLE" ] && [ -x "$NODE" ] || { echo "pi not installed for '__USER__'; run dotfiles INSTALL.sh as __USER__" >&2; exit 127; }
# Spawned tools (npm, git) must resolve: prepend the real node/npm bin dir
# (not Volta shims — those resolve against the invoking user's VOLTA_HOME).
export PATH="$(dirname "$NODE"):$PATH"
# Git must never hang the TUI on an unattended prompt: BatchMode fails fast
# instead of asking; accept-new trusts first-contact keys (TOFU) but still
# rejects keys that CHANGED. Seed /root/.ssh/known_hosts for git: sources.
export GIT_TERMINAL_PROMPT=0
export GIT_SSH_COMMAND="ssh -oBatchMode=yes -oStrictHostKeyChecking=accept-new"
# 'update' edits $HOME/.pi/agent — run it as the invoking user (their npm,
# their SSH keys for git: sources), never as root.
if [ "$(id -u)" = "0" ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ] && [ "${1:-}" = "update" ]; then
  UHOME="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
  exec runuser -u "$SUDO_USER" -- env "PATH=$(dirname "$NODE"):$PATH" "$NODE" "$PI_BUNDLE" "$@"
fi
if [ "$(id -u)" = "0" ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
  UHOME="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
  if [ -d "$UHOME/.pi/" ]; then
    mkdir -p /root/.pi
    # ~/.pi/agent is often a SYMLINK into the config repo. Without -L, rsync
    # either lays the link down as-is (root would write INTO the repo) or, if
    # /root/.pi/agent already exists as a real dir, dies on "could not make
    # way for new symlink" — stderr dropped below, so root silently froze on
    # a stale snapshot forever. -L copies THROUGH the link into a real dir;
    # drop a legacy agent symlink first so the slot is a plain dir, and skip
    # the repo's dangling agent/agent link and the user's session history.
    [ -L /root/.pi/agent ] && rm -f /root/.pi/agent
    if command -v rsync >/dev/null 2>&1; then
      rsync -aL --delete --exclude agent/agent --exclude agent/sessions --no-o --no-g "$UHOME/.pi/" /root/.pi/ 2>/dev/null
    else
      cp -aL "$UHOME/.pi/." /root/.pi/ 2>/dev/null
    fi
  fi
fi
exec "$NODE" "$PI_BUNDLE" "$@"
WRAPPER
    sed -i "s|__VOLTA_HOME__|$HOME/.volta|g; s|__USER__|$USER|g" "$WRAPPER_TMP"
    # Best-effort like apt_install: a sudo failure (no TTY / no NOPASSWD) must
    # not abort the whole installer under set -e. Skip sudo entirely when the
    # generated wrapper is byte-identical to the installed one.
    if cmp -s "$WRAPPER_TMP" /usr/local/bin/pi; then
      echo "OK   snapshot wrapper /usr/local/bin/pi up to date"
    elif sudo install -m 0755 "$WRAPPER_TMP" /usr/local/bin/pi; then
      echo "OK   pi installed (volta) + snapshot wrapper /usr/local/bin/pi"
    else
      install_skip "pi snapshot wrapper (sudo install /usr/local/bin/pi failed; re-run with sudo)"
    fi
    rm -f "$WRAPPER_TMP"
  else
    install_skip "pi wrapper (bundle not found after volta install)"
  fi
  # vim/nvim: same sudo behavior as pi (snapshot invoking user's config into
  # /root, then run root's own binary). One generator; only the snapshot body
  # differs. Distros binaries only (avoids clobbering e.g. brew on mac).
  install_sudo_snapshot_wrapper() {
    local name="$1" exec_bin="$2" snapshot="$3" tmp
    tmp="$(mktemp)"
    cat >"$tmp" <<WRAPPER
#!/usr/bin/env bash
# Generated by dotfiles INSTALL.sh. Via sudo: snapshot the invoking user's
# config into root's home first, then run root's own binary. Root writes ONLY
# root-owned files under /root — the user's config is never written by root,
# so it can never be polluted or locked out.
UHOME=""
if [ "\$(id -u)" = "0" ] && [ -n "\${SUDO_USER:-}" ] && [ "\$SUDO_USER" != "root" ]; then
  UHOME="\$(getent passwd "\$SUDO_USER" | cut -d: -f6)"
fi
if [ -n "\$UHOME" ]; then
$snapshot
fi
exec $exec_bin "\$@"
WRAPPER
    if cmp -s "$tmp" "/usr/local/bin/$name"; then
      echo "OK   snapshot wrapper /usr/local/bin/$name up to date"
    elif sudo install -m 0755 "$tmp" "/usr/local/bin/$name"; then
      echo "OK   snapshot wrapper /usr/local/bin/$name"
    else
      install_skip "snapshot wrapper $name (sudo install /usr/local/bin/$name failed; re-run with sudo)"
    fi
    rm -f "$tmp"
  }
  # Which binary root should run for a tool. apt's neovim trails upstream by
  # months (Ubuntu 26.04 ships 0.11.6 while the current release is 0.12.6), so
  # an upstream release tarball installed under /opt/<name>-v<ver>/ wins when
  # present, and the distro binary stays installed as the rollback. To move
  # root onto a new upstream release:
  #   V=v0.12.6; curl -fL -o /tmp/nvim.tar.gz \
  #     https://github.com/neovim/neovim/releases/download/$V/nvim-linux-x86_64.tar.gz
  #   mkdir -p /opt/nvim-$V && tar -C /opt/nvim-$V --strip-components=1 -xzf /tmp/nvim.tar.gz
  #   sha256sum /tmp/nvim.tar.gz > /opt/nvim-$V/SHA256SUMS.txt
  # then re-run this installer (or re-generate the wrapper) so exec_bin retakes.
  root_tool_bin() {
    local name="$1" cand=""
    local -a found=(/opt/"$name"-v*/bin/"$name")
    # An unmatched glob stays literal, so the -e test is what makes "no upstream
    # release installed" mean it; a shell glob also avoids the `ls` parse problem
    # SC2012 describes, and the version sort still runs on the paths themselves.
    if [ -e "${found[0]}" ]; then
      cand="$(printf '%s\n' "${found[@]}" | sort -V | tail -n1)"
    fi
    if [ -n "$cand" ] && [ -x "$cand" ]; then printf '%s' "$cand"; else printf '/usr/bin/%s' "$name"; fi
  }
  if [ "$(command -v vim 2>/dev/null)" = "/usr/bin/vim" ]; then
    # The snapshot body below is single-quoted on purpose: $UHOME must expand
    # when the generated wrapper runs under sudo, not when this file is written.
    # shellcheck disable=SC2016
    install_sudo_snapshot_wrapper vim /usr/bin/vim '  [ -e "$UHOME/.vimrc" ] && cp -f "$UHOME/.vimrc" /root/.vimrc
  if [ -d "$UHOME/.vim/" ]; then
    if command -v rsync >/dev/null 2>&1; then
      rsync -a --no-o --no-g "$UHOME/.vim/" /root/.vim/ 2>/dev/null
    else
      mkdir -p /root/.vim && cp -a "$UHOME/.vim/." /root/.vim/ 2>/dev/null
    fi
  fi'
  fi
  # Regenerate when PATH's nvim is the distro binary, OR when /usr/local/bin/nvim
  # is already one of our own generated wrappers: that is the case that must
  # reconverge after root moves /opt/nvim-v<ver> to a new release, else the
  # wrapper would pin whichever binary it was first written with. The marker
  # test keeps the original reason for the guard intact - a Homebrew
  # /usr/local/bin/nvim on a mac is not ours and is never clobbered.
  NVIM_RESOLVED="$(command -v nvim 2>/dev/null)"
  if [ "$NVIM_RESOLVED" = "/usr/bin/nvim" ] || { [ "$NVIM_RESOLVED" = "/usr/local/bin/nvim" ] && grep -q 'Generated by dotfiles INSTALL.sh' /usr/local/bin/nvim 2>/dev/null; }; then
    # Single-quoted snapshot body on purpose: see the vim case above.
    # The rsync -aL / cp -aL dereference source symlinks so root's snapshot holds
    # real copies, and the `[ -L ]` test on the DESTINATION skips the copy
    # entirely when /root/.config/nvim is itself a link into the shared dotfiles
    # checkout (what .vim/INSTALL.sh makes when run as root). Without that test
    # the copy writes THROUGH the link into the user's repo: rsyncing
    # $UHOME/.config/nvim/init.vim, a symlink to <repo>/init.vim, into <repo>/
    # made <repo>/init.vim point at ITSELF, and every nvim on the box then
    # started with ELOOP and no config loaded (measured 2026-11-29).
    # shellcheck disable=SC2016
    install_sudo_snapshot_wrapper nvim "$(root_tool_bin nvim)" '  if [ -L /root/.config/nvim ]; then
    :  # root reads the shared repo config already; a copy would land in the repo
  elif [ -d "$UHOME/.config/nvim/" ]; then
    if command -v rsync >/dev/null 2>&1; then
      mkdir -p /root/.config && rsync -aL --no-o --no-g "$UHOME/.config/nvim/" /root/.config/nvim/ 2>/dev/null
    else
      mkdir -p /root/.config/nvim && cp -aL "$UHOME/.config/nvim/." /root/.config/nvim/ 2>/dev/null
    fi
  fi'
  fi
else
  install_skip "pi (volta unavailable)"
fi

# ---------------------------------------------------------------------------
# Root's access to that toolchain ('sudo pi', 'sudo npm', bare `node` as root).
# Owns /usr/local/lib/volta/env + /etc/profile.d/volta.sh + the /root/.bashrc
# hook. Best-effort: a sudo failure must not abort the install under set -e,
# but a DRIFT report is loud — the aliased shim dir it prevents is what made
# `node` fork-loop at ~1,000 processes/second on 2026-10-17.
# ---------------------------------------------------------------------------
if [ "$SKIP_VOLTA" = "1" ]; then
  install_skip "shared root volta env (--skip-volta)"
elif [ "$DRY_RUN" = "1" ]; then
  echo "DRY  would write /usr/local/lib/volta/env + /etc/profile.d/volta.sh (scripts/volta-root-share.sh)"
elif bash "$DOTFILES_DIR/scripts/volta-root-share.sh" --quiet; then
  echo "OK   root volta env shared without an aliased shim dir on PATH"
else
  install_skip "root volta env (needs sudo — re-run: sudo bash $DOTFILES_DIR/scripts/volta-root-share.sh)"
fi

# ---------------------------------------------------------------------------
# Headless detection: skip UI components (alacritty) on servers.
# GUI = live X11/Wayland session, or an X server actually running on this
# machine (X sockets in /tmp/.X11-unix — covers SSH installs on desktops,
# where session env vars are absent). Mere presence of the Xorg binary is
# NOT GUI evidence: Ubuntu servers often carry it unused.
# ---------------------------------------------------------------------------
HEADLESS=1
case "$(detect_session)" in
  x11|wayland) HEADLESS=0 ;;
esac
ls /tmp/.X11-unix/X* >/dev/null 2>&1 && HEADLESS=0

# ---------------------------------------------------------------------------
# Alacritty (tecfu fork)
# https://github.com/tecfu/alacritty — install via cargo, skip if present.
# ---------------------------------------------------------------------------
ALACRITTY_REPO="https://github.com/tecfu/alacritty"
if [ "$HEADLESS" = "1" ]; then
  install_skip "headless server (no GUI session, no Xorg); skipping alacritty (UI component)"
elif [ -x "$HOME/.cargo/bin/alacritty" ]; then
  # Fork check specifically — a distro alacritty (/usr/bin) must NOT satisfy
  # this, or the fork (with the keyboard/copy patches) never installs.
  echo "OK   alacritty (tecfu fork) already installed: $HOME/.cargo/bin/alacritty"
elif [ "$DRY_RUN" = "1" ]; then
  echo "DRY  would install alacritty: cargo install --git $ALACRITTY_REPO alacritty"
else
  apt_install cmake g++ pkg-config libfontconfig1-dev libxcb-xfixes0-dev libxkbcommon-dev python3 || true
  if ! command -v cargo >/dev/null 2>&1; then
    apt_install curl || true
    echo "Installing rustup (cargo)..."
    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y
    export PATH="${HOME}/.cargo/bin:${PATH}"
  fi
  if command -v cargo >/dev/null 2>&1; then
    # Low-RAM devices (fork README: IoT e.g. Radxa 5b) need -j 2 to avoid OOM.
    # Use AVAILABLE memory — total can be large while cache pressure leaves little.
    JOBS=""
    total_mb="$(free -m 2>/dev/null | awk '/^Mem:/{print ($7 != "" && $7 + 0 > 0) ? $7 : $2; exit}')"
    if [ -n "$total_mb" ] && [ "$total_mb" -lt 4000 ]; then
      echo "INFO: low RAM detected (${total_mb}MB), building with -j 2"
      JOBS="-j 2"
    fi
    # Cargo's built-in (libgit2) SSH can only authenticate through ssh-agent;
    # it ignores IdentityFile in ~/.ssh/config, so on headless boxes with no
    # agent it fails with "failed to authenticate when downloading repository"
    # even though plain git works (url.insteadOf -> git@github.com resolves via
    # the OpenSSH client config). Fetching with the git CLI fixes that.
    # $JOBS is either empty or "-j 2"; word-splitting it into args is the point.
    # shellcheck disable=SC2086
    CARGO_NET_GIT_FETCH_WITH_CLI=true cargo install --git "$ALACRITTY_REPO" alacritty $JOBS
  else
    install_skip "cargo unavailable; install manually: cargo install --git $ALACRITTY_REPO alacritty"
  fi
fi

# ---------------------------------------------------------------------------
# Alacritty terminfo. cargo installs the binary but not the terminfo entry;
# without it tmux aborts with: "missing or unsuitable terminal: alacritty".
# Installs user-level (~/.terminfo), no sudo needed.
# Installed even on headless servers: ~2KB, and needed there when SSH clients
# connect FROM alacritty ($TERM=alacritty arrives over SSH) and run tmux.
# ---------------------------------------------------------------------------
if infocmp alacritty >/dev/null 2>&1; then
  echo "OK   alacritty terminfo already present"
elif [ "$DRY_RUN" = "1" ]; then
  echo "DRY  would install alacritty terminfo via tic (~/.terminfo)"
elif ! command -v tic >/dev/null 2>&1; then
  install_skip "tic unavailable; run: curl -fsSL $ALACRITTY_REPO/raw/master/extra/alacritty.info | tic -x -"
else
  apt_install curl || true
  TERMINFO_SRC="$(mktemp)"
  curl -fsSL "$ALACRITTY_REPO/raw/master/extra/alacritty.info" -o "$TERMINFO_SRC"
  tic -xe alacritty,alacritty-direct "$TERMINFO_SRC"
  rm -f "$TERMINFO_SRC"
  echo "OK   alacritty terminfo installed to ~/.terminfo"
fi

# ---------------------------------------------------------------------------
# Component installers
# ---------------------------------------------------------------------------
INSTALL_SCRIPTS=(
  "$DOTFILES_DIR/x11-config/INSTALL.sh"
  "$DOTFILES_DIR/.terminal/INSTALL.sh"
  "$DOTFILES_DIR/.vim/INSTALL.sh"
)

if [ "$KEYBOARD_SHORTCUTS" = "1" ]; then
  INSTALL_SCRIPTS+=("$DOTFILES_DIR/keyboard-shortcuts/install.sh")
fi

FAILED=0
SUCCEEDED=()
SKIPPED=()

for SCRIPT in "${INSTALL_SCRIPTS[@]}"; do
  echo ""
  echo "START SUBSCRIPT: $SCRIPT"

  if [ ! -x "$SCRIPT" ] && [ ! -f "$SCRIPT" ]; then
    install_error "installer not found: $SCRIPT"
    FAILED=1
    continue
  fi

  if [ "$DRY_RUN" = "1" ]; then
    echo "DRY  would run: $SCRIPT"
    SUCCEEDED+=("$SCRIPT")
    continue
  fi

  # Run in a subshell so a child exit does not kill the whole installer
  # unless we choose to abort.
  set +e
  bash "$SCRIPT"
  return_code=$?
  set -e

  if [ "$return_code" -ne 0 ]; then
    echo -e "\033[31mERROR: $SCRIPT (exit $return_code)\033[0m"
    if [ "$IGNORE_MISSING_DEPS" = "1" ]; then
      install_skip "continuing because --ignore-missing-deps is set"
      SKIPPED+=("$SCRIPT")
    else
      FAILED=1
      exit 1
    fi
  else
    echo -e "\033[0;32mSUCCESS: $SCRIPT\033[0m"
    SUCCEEDED+=("$SCRIPT")
  fi
done

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
echo ""
echo "======== install summary ========"
echo "Succeeded (${#SUCCEEDED[@]}):"
for s in "${SUCCEEDED[@]:-}"; do echo "  + $s"; done
if [ "${#SKIPPED[@]}" -gt 0 ]; then
  echo "Skipped (${#SKIPPED[@]}):"
  for s in "${SKIPPED[@]}"; do echo "  ~ $s"; done
fi
if [ "$FAILED" -ne 0 ]; then
  echo -e "\033[31mDONE WITH ERRORS: $0\033[0m"
  exit 1
fi
echo -e "\033[0;32mDONE: $0\033[0m"
