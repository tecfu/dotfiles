# Dotfiles

Personal Ubuntu / Xubuntu development environment configs (bash vi-mode, Vim/Neovim, X11 key remaps, XFCE/KDE shortcuts).

## Prerequisites

- Git with submodule support
- Ubuntu/Debian recommended (installer uses `apt` when available)
- For full desktop features: XFCE or KDE Plasma (X11 preferred for x11-config)
- Optional: `curl`, `sudo` for package auto-install

## Installation

```sh
git clone --recurse-submodules https://github.com/tecfu/dotfiles ~/dotfiles
~/dotfiles/INSTALL.sh
```

You can clone anywhere; the installer uses its own directory (or `DOTFILES_DIR`) instead of hard-coding `~/dotfiles`.

### Installer flags

| Flag | Purpose |
|------|---------|
| `--help` | Show usage |
| `--dry-run` | Print actions without changing the system |
| `--ignore-missing-deps` | Skip components whose dependencies are missing |
| `--keyboard-shortcuts` | Apply portable XFCE/KDE shortcuts from `keyboard-shortcuts/` |
| `--skip-volta` | Do not install/update Volta or Node |
| `--update-deps` | Upgrade Volta/Node and pi even if already installed (default: install only when missing) |

Examples:

```sh
./INSTALL.sh --dry-run
./INSTALL.sh --ignore-missing-deps --keyboard-shortcuts
DOTFILES_DIR=/opt/dotfiles ./INSTALL.sh --skip-volta
```

### After install checklist

1. Log out and back in (or reboot) so group/udev changes and desktop shortcuts take effect.
2. Confirm Caps Lock → Esc (BIOS, `/etc/default/keyboard`, or x11-config / custom.kmap).
3. Run `./scripts/doctor.sh` to verify symlinks and tools.
4. Open a new terminal and check vi-mode (`set -o | grep vi`) and editor plugins.

## Updating

Preferred (records current submodule SHAs in the parent commit):

```sh
./scripts/update-submodules.sh
git add -A && git commit -m "chore: update submodules"
git push
```

Manual equivalent:

```sh
git submodule update --init --recursive
git submodule update --remote --recursive
git pull --recurse-submodules
```

Pin policy: the parent repo records exact submodule commits. Prefer committing after `--remote` updates rather than always floating on branch tips in production machines.

## Contents

| Component | Path / submodule | Notes |
|-----------|------------------|--------|
| Terminal (bash, Alacritty, Kitty, tmux, …) | [`.terminal`](https://github.com/tecfu/.terminal) | vi-mode, git prompt, bashmarks, fonts |
| Vim / Neovim | [`.vim`](https://github.com/tecfu/.vim) | Cross-platform; some tweaks may be needed on macOS/Windows |
| X11 key remaps & display scaling | [`x11-config`](https://github.com/tecfu/x11-config) | Browser C-j/C-k, Caps→Esc via xremap/sxhkd; denser desktop on the low-DPI external monitor |
| Keyboard shortcuts | `keyboard-shortcuts/` | Portable TSV; XFCE + KDE + GNOME (sxhkd for app launches on KDE) |
| XFCE panel/themes | [`.xfce`](https://github.com/tecfu/.xfce) | Optional; not auto-run by INSTALL.sh |
| IdeaVim | `.ideavimrc` | Symlinked into `$HOME` |
| Surfingkeys (archived) | [`.surfingkeys`](https://github.com/tecfu/.surfingkeys) | Abandoned in favor of Vimium; kept for reference |

### Terminal

Sets bash to vi editing mode. Background reading:

- [Working Productively in Bash's Vi Command Line Editing Mode](http://www.catonmat.net/blog/bash-vi-editing-mode-cheat-sheet)
- [Vi mode in Bash](https://sanctum.geek.nz/arabesque/vi-mode-in-bash)

### X11 config

Remaps keys that browsers do not expose (e.g. `<C-j>`, `<C-k>`). See the submodule README for xremap vs xmodmap vs sxhkd.

Also ships `scale-external-monitor` + an autostart entry that gives the low-DPI
external monitor a denser desktop on a mixed-DPI extended display (X11 has one
`Xft.dpi` for every output). Rationale, numbers and both alternatives are in the
submodule README under "Display scaling".

### Keyboard shortcuts (XFCE ↔ KDE)

Source of truth: `keyboard-shortcuts/shortcuts.conf` (TSV).

```sh
# Capture current XFCE bindings
./keyboard-shortcuts/export.sh

# Apply to current DE (auto-detects XFCE vs KDE)
./keyboard-shortcuts/install.sh
# or: ./INSTALL.sh --keyboard-shortcuts
```

**KDE notes:** App shortcuts are bound via **sxhkd** (KGlobalAccel ignores file-only `[services]` entries). Window actions map to the closest KWin equivalents. Install `sxhkd` for app launches. Log out/in if bindings do not appear immediately.

Machine-specific app paths (e.g. Code, terminal emulator) live in `shortcuts.conf`; edit that file or maintain a private overlay before applying on a new host.

### CAPS LOCK → ESC (no BIOS, e.g. Radxa ROCK 5B)

```sh
sudo sed -i 's/^XKBOPTIONS=.*/XKBOPTIONS="caps:escape"/' /etc/default/keyboard
```

Log out/in. For virtual consoles, use `.terminal/custom.kmap` with `loadkeys`.

## Doctor / verification

```sh
./scripts/doctor.sh
```

Checks symlinks, session/DE detection, and common tools (xsel, sxhkd, volta, vim/nvim, …).

### Sharing the toolchain with root (`sudo pi`, `sudo npm`)

`sudo` strips the environment, and Volta's shims find their toolchain through
`$VOLTA_HOME` only — never from their own path — so root needs a `VOLTA_HOME`
that points at the installing user's `~/.volta`. This repo provides it:

```sh
./scripts/volta-root-share.sh            # apply (writes /usr/local + /etc via sudo)
./scripts/volta-root-share.sh --check    # read-only audit; exit 1 on drift
bash scripts/test-volta-root-share.sh    # the harness, against a temp tree
```

The farm (`/usr/local/lib/volta/home -> ~/.volta`) is the *indirection point*, so
switching users means repointing one symlink instead of editing `/etc`. It must
never appear on `PATH`: Volta's anti-recursion guard removes the literal
`"$VOLTA_HOME/bin"` from a child's `PATH` and execs the next `node` it finds, so a
second spelling of that directory resolves straight back to the shim — an
uncapped fork loop (`_VOLTA_TOOL_RECURSION=1` + aliased PATH = ~1,000 stopped
`node` processes/second; see the 2026-10-17 incident). The snippet therefore
resolves the farm with `readlink`, puts the real `tools/image/node/*/bin` first,
and appends the canonical shim dir last. `INSTALL.sh` runs it after pi installs,
`doctor.sh` audits it, and CI runs the harness.

User-side, the matching guard is `.terminal/scripts/volta-path-doctor.sh` plus
`.terminal/profile-path-safety.sh`, which prunes any aliased spelling of the shim
dir from *your* PATH before the first `node` can run (sourced above the
interactivity check, so `bash -lc` and `ssh host cmd` are covered too).

## Archived / historical

- **Vimperator** — project is dead; config was removed from active install paths. Prefer Vimium.
- **Surfingkeys** — abandoned here due to tab-switch performance and PDF reader limitations; prefer Vimium. Submodule retained as a historical reference only.

## License

**The MIT License (MIT)**

**Copyright (c) 2010 - 2025 Tecfu**

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
