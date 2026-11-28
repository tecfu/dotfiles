# Keyboard Shortcuts (XFCE ↔ KDE ↔ GNOME)

Portable shortcut definitions shared across machines.

## Files

* `shortcuts.conf` — source of truth. TSV: `kind<TAB>accelerator<TAB>action`
  * `kind`: `app` (launch a command) or `window` (window-manager action)
  * `accelerator`: GTK/XFCE syntax, e.g. `<Primary><Alt>t`, `<Super>l`, `<Primary>F1`
  * `action`: shell command (`app`) or an XFCE wm action name minus `_key` (e.g. `tile_left`, `workspace_1`, `move_window_left`)

Edit `shortcuts.conf` (or maintain a private copy) for machine-specific paths such as the Code binary or preferred terminal.

## Usage

```sh
# Save current XFCE shortcuts into shortcuts.conf (run on an XFCE machine)
./export.sh

# Apply shortcuts.conf to the current desktop — auto-detects XFCE vs KDE vs
# GNOME via $XDG_CURRENT_DESKTOP and runs the right importer.
./install.sh

# Or as part of a full dotfiles install:
../INSTALL.sh --keyboard-shortcuts
```

## KDE notes

* **App shortcuts** are bound through **sxhkd**, not KGlobalAccel `[services]`.
  KGlobalAccel silently drops file-based service entries that were not registered
  through its API, so the installer writes a marked section into
  `~/.config/sxhkd/sxhkdrc` and an autostart entry.
  **Install `sxhkd`** (`apt install sxhkd`) for app launches to work.
* Window actions map to the closest KWin equivalents (tiling, maximize,
  workspaces, walk-through-windows). Actions with no KWin equivalent are
  skipped with a warning.
* Log out/in once after install if shortcuts do not take effect immediately.

## GNOME notes

* **Tiling** (halves + corners) is enforced by **our own layer**: the
  installer drops `dotfiles-tile` into `~/.local/bin` and binds each
  `tile_*` action to it via media-keys custom keybindings (same mechanism as
  app launches). The script moves the focused window into that region of the
  monitor it currently occupies (frame geometry via xdotool/wmctrl, dock-aware
  via the WM workarea); pressing the same key again restores the previous
  geometry. **X11 only** — on Wayland the tile bindings are skipped
  (xdotool/wmctrl can't move Wayland windows). Mutter half-tiling and the
  Tiling Assistant extension are intentionally not used — the installer
  also **removes the bindings the old Mutter/Tiling-Assistant setup left
  behind** (our accels are stripped from Mutter's `toggle-tiled-*` and TA's
  quarter keys, and the extension is disabled again) so nothing fires twice.
  Other bindings and extensions are preserved.
  Sanity check without a WM: `~/.local/bin/dotfiles-tile --selftest`.
* **Other window actions** (maximize, workspaces) map to Mutter's own
  bindings (`org.gnome.desktop.wm.keybindings`). Bindings are appended —
  existing defaults (e.g. `Super+Left`) are kept, and re-running never
  duplicates.
* **App shortcuts** use media-keys custom keybindings (`gsettings`); no sxhkd.
  A built-in `terminal` binding claiming the same accelerator (Ubuntu binds
  Ctrl+Alt+T to gnome-terminal) is released so the custom binding works.
  On a GNOME box whose keyring was disabled, the launch path also has to clear
  gnome-keyring's D-Bus activation — see [`gnome-keyring.sh`](gnome-keyring.sh)
  below, because a `/bin/true` shadow there costs every binding 25 seconds.
* Bindings apply live via dconf; log out/in only if one didn't take.

## Dependencies

| DE   | Tools                                      |
|------|--------------------------------------------|
| XFCE | `xfconf-query` (package `xfconf`)          |
| KDE  | `sxhkd` for app launches; coreutils for KWin edits |
| GNOME | `gsettings` (always present); `wmctrl`, `xdotool`, `x11-xserver-utils` for the tiling layer (X11 only); `busctl` (systemd) for the keyring check |

## A keyring shadow can make every binding take 25 seconds

`gnome-settings-daemon` asks `org.gnome.keyring` for the session environment **before
every app launch** — so it sits on the critical path of the `app` bindings above. On
boxes where gnome-keyring was disabled by a D-Bus activation shadow (GDM autologin
cannot unlock `login.keyring`, so the daemon only ever serves a locked collection that
prompts), that shadow must exit **nonzero**:

```
~/.local/share/dbus-1/services/org.gnome.keyring.service    ->  Exec=/bin/false
```

A child that exits `0` without claiming the name leaves dbus unable to report the
failure, and each caller waits out its own timeout instead — measured on the desktop
box at **25.03 s** per launch, which is GDBus' default timeout, with the keypress and
the `StartTransientUnit` for `app-gnome-alacritty-*.scope` 25 s apart in the bus trace.
Same probe, four `Exec=` values: `/bin/true` 25 035 ms, `/bin/false` 6-9 ms, missing
binary 7 ms, and the packaged daemon 17 ms (that one *works*, and re-arms the prompt).

### The full switch set (for the box that needs it)

GDM `AutomaticLogin` never hands PAM a password, so `pam_gnome_keyring.so` cannot derive
the key for `~/.local/share/keyrings/login.keyring`. The journal says
`gkr-pam: no password is available for user` at every boot, the daemon starts anyway, and
the collection stays locked for the session — so any Secret Service read becomes a GUI
prompt. Disabling it takes four switches; the first is the load-bearing one:

1. `systemctl --user mask gnome-keyring-daemon.service gnome-keyring-daemon.socket`.
   Both are `WantedBy=graphical-session-pre.target` (socket: `sockets.target`), so they
   start on their own and **a `kill` is always undone** — by the socket on the next
   connection, or by D-Bus activation on the next `org.freedesktop.secrets` request. A
   text audit misses it too: `list-unit-files` greps empty unless it runs on the *user* bus.
2. Comment both `pam_gnome_keyring.so` lines in `/etc/pam.d/gdm-autologin` **and**
   `gdm-password` — root's files, so `gnome-keyring.sh` only prints the command.
3. The four D-Bus shadows, each `Exec=/bin/false` (the script writes these).
4. `~/.config/autostart/gnome-keyring-{secrets,ssh,pkcs11}.desktop` with `Hidden=true`
   (the script's `autostart_hide` does this from the packaged entries).

Two things that are easy to get wrong from the other direction:

* **Never `apt remove gnome-keyring`:** `ubuntu-desktop-minimal`, `ubuntu-desktop`,
  `gnome-session` and `gvfs-backends` depend on it, so it takes the desktop with it.
* **`gcr-ssh-agent` is a different unit — leave it running.** gnome-keyring's own ssh
  component held 0 identities (a locked keyring stores nothing) while gcr's agent held the
  box's real keys. `SSH_AUTH_SOCK` used to come from gkr-pam and is now unset, so `ssh`
  falls back to identity files — which is what it effectively did before. Don't repoint it
  at `%t/gcr/ssh` casually: an agent's keys are offered *before* identity files, so a clone
  could authenticate as a different key than it used to.

Verify it stayed disabled: `systemctl --user is-enabled gnome-keyring-daemon.socket` →
`masked`, `org.freedesktop.secrets` absent from `busctl --user list`, and
`bash keyboard-shortcuts/gnome-keyring.sh --check` → `disabled-ok` with a single-digit
probe. Nothing on the fleet consumes the Secret Service — pi keeps OAuth in an
encrypted file, this browser profile uses `--password-store=basic`, ssh keys live in
`gcr-ssh-agent`, and `gh` keeps its token in `~/.config/gh/hosts.yml` — so a fast failure
costs nothing but a journal line per launch (`Spawn.ChildExited`), which is the intended
steady state, not a fault.

Exposure is decided by *the asker*, not by the package: a box is reachable when this
session is GNOME (then the next login runs gsd, so the shadow files matter now) **or**
`gsd-media-keys` is running (how an ssh session into a desktop box still measures). A
machine with gnome-session installed that you use from XFCE/KDE has the binaries and no
asker, so it is `not-applicable` - and an answer that arrives fast but is not the `a{ss}`
dict `GetEnvironment` returns is reported as `deaf` rather than waved through as `healthy`.
`gnome-keyring.sh` classifies by measurement rather than by policy, so it will not touch a
keyring that answers:

| mode | what it does |
|------|--------------|
| `--check` | read-only: `not-applicable` / `healthy` / `disabled-ok` / `shadow-hangs` / `deaf`, plus the probe time. Wired into `scripts/doctor.sh` |
| (apply) | only fixes `shadow-hangs`: rewrites the four shadows to `/bin/false`, masks the two user units, hides the three autostart entries. Called at the end of `install_gnome` |
| `--disable` | opt in to the whole switch set on a box that never had it |

`/etc/pam.d` is root's and is only ever *reported*, with the one-line fix. And note the
one delay this cannot undo: a stuck activation for a name is reaped only after dbus'
`service_start_timeout` (120 s), so calls that land during that window still time out —
re-check after two minutes, no re-login needed.
