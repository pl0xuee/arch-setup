# Arch post-install setup

Runs on **CachyOS (KDE Plasma)** and on **Omarchy (Arch + Hyprland)** — two
Arch-based boxes with very different desktops. The desktop is detected, and the
steps that only exist on one of them are skipped on the other — see
[Two desktops](#two-desktops).

On a fresh box, log into the desktop once, then:

```bash
curl -fsSL https://raw.githubusercontent.com/pl0xuee/arch-setup/master/bootstrap.sh | bash
```

Safe to re-run — a second run is a no-op.

```bash
./install.sh --dry-run             # show what it would do, change nothing
./install.sh --only config         # just the desktop/Brave config
./install.sh --only omarchy        # just the Omarchy bar, theme and Hyprland rules
./install.sh --only protonplus     # just ProtonPlus
./install.sh --only poe2pricer     # just the Path of Exile 2 price checker
./install.sh --desktop omarchy     # force the desktop instead of detecting it
./tests/run.sh                     # 650+ tests, no VM needed
```

**On KDE, log in once before running it.** Plasma doesn't write its panel config
until first login, so the taskbar step has nothing to configure before then.
Omarchy has no such step and no such requirement.

**Close Brave and KeePassXC first.** Both rewrite their own config on exit and
will silently undo the changes.

## Two desktops

The desktop is detected and printed before anything is installed:

- **Which desktop?** — the running session decides whenever there is one:
  `XDG_CURRENT_DESKTOP` says what is on screen, where the installed markers are
  all true at once on a box carrying both. A Hyprland session counts as Omarchy
  only if Omarchy is also installed, since Omarchy sets nothing more specific
  than `Hyprland`; any other session is `other`, however much of KDE or Omarchy
  is sitting on the disk. Only with no session environment at all — an SSH
  command, a TTY — does it fall back to what's installed: Omarchy's path
  (`/usr/share/omarchy`), then `plasmashell`. Override it with
  `--desktop kde|omarchy|other`.

What that changes:

| | KDE Plasma | Omarchy |
|---|---|---|
| Apps, AppImages, PATH, LACT, power profile | ✅ | ✅ |
| Brave policy, filter lists, KeePassXC integration | ✅ | ✅ |
| Taskbar launchers, panel height, tray | ✅ | skipped — omarchy-shell has no pinned launchers |
| Powerdevil idle settings | ✅ | skipped — Omarchy idles through its own shell |
| `kscreen`, `qt6-imageformats` | ✅ | skipped — Plasma-only |
| Dropbox, Proton for Omarchy and `proton-vpn-cli` | skipped — Omarchy-only | ✅ — Omarchy's own Dropbox service and a shell plugin |
| Bar, theme, wallpaper, Hyprland rules, monitors | skipped — no omarchy-shell | ✅ — see [The Omarchy desktop](#the-omarchy-desktop) |
| Brave Origin | ✅ — native CachyOS repos | ✅ — the Omarchy repo |
| Vesktop | ✅ — upstream AppImage | ✅ — upstream AppImage |
| ProtonPlus | ✅ — upstream AppImage | ✅ — upstream AppImage |
| [poe2-pricer](https://github.com/pl0xuee/poe2-pricer) (PoE2 price checker) | ✅ — see [poe2-pricer](#poe2-pricer) | ✅ — plus its Hyprland binds |
| CachyOS gaming packages | ✅ — on native CachyOS | skipped — Omarchy defaults |

Nothing here fails the run. A skipped step says why, and the summary at the end
lists what was left out.

An app that won't download or verify doesn't stop the rest either: the run
carries on, names it in the closing box and exits non-zero. Re-run to try it
again. Only the package step is fatal, since everything after it needs those
packages; if pacman refuses the upgrade, the signing keys are refreshed and it is
tried once more first.

### Package sources

Package selection follows **`ID` in `/etc/os-release`**, independently of the
current desktop or `--desktop` override:

- **Native CachyOS (`ID=cachyos`)** uses its existing repositories for
  `packages/pacman-cachyos.txt`: Brave Origin, both CachyOS
  gaming bundles, and the 32-bit AMD Vulkan driver.
- **Omarchy and plain Arch** install `packages/omarchy-repo.txt`
  ([Brave Origin](https://brave.com/origin/linux/)) with pacman from Omarchy's
  own repo. On plain Arch without that repo it is skipped with a warning. No
  gaming packages or drivers are added; Omarchy keeps its defaults.

Nothing is installed from the AUR, so no AUR helper is needed. **Vesktop** is
the AppImage from [its own GitHub releases](https://github.com/Vencord/Vesktop/releases)
on every distro, checked against the release's sha512; a `vesktop-bin` or
`vesktop` package left by an earlier run is removed once the AppImage is in
place (settings in `~/.config/vesktop` are kept).

**[ProtonPlus](https://github.com/Vysp3r/ProtonPlus)** (Proton, Wine, DXVK and
VKD3D manager) is likewise upstream's x86_64 AppImage, on every distro, checked
against the release's `SHA256SUMS`. It replaces ProtonUp-Qt: a `protonup-qt`
package left by an earlier run is removed once ProtonPlus is in place. Proton
builds it already downloaded stay where they are.

The shared `packages/pacman.txt` and desktop-specific `packages/pacman-kde.txt`
continue to use the existing pacman repositories. Missing CachyOS repos on a
native CachyOS install stop the package step before it changes anything.

### Omarchy's own code

Nothing under `/usr/share/omarchy` is touched, and no Omarchy plugin is cloned
or patched: `omarchy update` owns that code, and a cloned bar runs with fewer
privileges than the built-in one.

## poe2-pricer

The [poe2-pricer](https://github.com/pl0xuee/poe2-pricer) Path of
Exile 2 price checker is installed from its latest GitHub release: the x86_64
tarball, checked against the release's `.sha256` file and the API's digest
before anything is unpacked, with the binary put at `~/.local/bin/poe2-pricer`.
It needs `gtk4` and `gtk4-layer-shell`, which come from `packages/pacman.txt`.
It was made for Hyprland; its own README lists KDE Plasma as supported but not
yet tried on a real session.

`poe2-pricer setup` writes the app launcher entry and icon
(`~/.local/share/applications/poe2-pricer.desktop`) and, on Omarchy, the
Hyprland binds (`~/.config/hypr/poe2-pricer.lua`, loaded from `hyprland.lua`).
On KDE it takes its hotkeys while the game is focused, and Plasma may ask once
per session to allow remote input. Start **poe2-pricer** from
the app launcher (or `poe2-pricer app`) when you play — closing its window stops
it, with nothing running at login (any old `poe2-pricer.service` written by an
earlier run is disabled and removed). In game (Windowed Fullscreen), hover an
item and press **Ctrl+D**; **Ctrl+Alt+D** opens the details view.

There's no self-updater: a re-run installs a newer release and runs `setup`
again for any new binds or launcher changes. `~/.config/poe2-pricer/config.toml`
is the app's own and is never touched here.

## Network shares

SMB/CIFS shares mount on demand through systemd, with folder bookmarks in the
file-manager sidebar. None of the server details are in this repo.
A server address, a login name and a list of share names are facts about one
house — the repo carries the mechanism, the machine carries the values.

This runs last, so its question never holds up the rest of the setup.
The first run with a terminal attached asks for the server, username and
password, lists the shares it can see, and writes two files:

| File | Holds | Mode |
|---|---|---|
| `~/.config/arch-setup/smb.conf` | host, user, and `share -> mount point` list | `0600`, yours |
| `/etc/samba/creds-nas` | username and password | `0600`, root's |

Neither is in the repo, and the password is in neither the config nor
`/etc/fstab` — that gets `credentials=` pointing at the root-only file, because
`/etc/fstab` is world-readable. Every run after the first reads `smb.conf` and
asks nothing.

Shares whose names end in `$` are skipped: `ADMIN$`, `IPC$`, `C$` and the rest
are the administrative shares every Windows box exports, not the ones anyone
means. Mount points are `/mnt/<share name with spaces removed>`; a space in the
share name itself becomes `\040` in `fstab`, which is the only place it is
allowed to appear.

New entries use `x-systemd.automount`, `x-systemd.idle-timeout=60`, `_netdev`,
`nofail`, and `x-gvfs-hide`. The installer reloads systemd and starts each
`.automount` unit so the bookmarks work immediately and after boot. Opening a
bookmark accesses the folder directly and lets systemd mount as root. Hiding
the device entry prevents the competing file-manager mount attempt described
in [NAS-MOUNT-HANDOFF.md](NAS-MOUNT-HANDOFF.md). Credentials remain root-owned
and mode `0600`; no active share is forcibly unmounted.

Bookmarks are added to the desktop user's `~/.config/gtk-3.0/bookmarks` by URI,
preserving custom labels and unrelated entries. Folio, Omarchy's file manager,
ignores that file and keeps its own pins, so wherever Folio is installed the
shares are also pinned in `~/.config/folio/bookmarks.json`, under the same
rules. If a login fails, the warning names the server's reason; a Samba
server keeps its own passwords, so a fresh one needs `smbpasswd -a <user>`
before any account can list its shares. Reruns migrate matching older
fstab entries only when their source, mount point and credentials path match.
They replace `x-gvfs-show`, add automounting, and preserve existing permission,
protocol and idle-timeout settings. The ignored CIFS `device-timeout` option is
removed; no mount timeout is imposed. Changed files are backed up first.

Edit `smb.conf` to add shares. Removing or changing an existing share also
requires removing its old fstab entry and bookmark separately; the installer
does not remove unrelated entries. Delete `smb.conf` to be asked again.

## What goes where

| File | |
|---|---|
| `packages/pacman.txt` | repo packages that exist on CachyOS *and* Arch |
| `packages/omarchy-repo.txt` | Brave Origin on Omarchy/plain Arch, from the Omarchy repo |
| `packages/pacman-cachyos.txt` | native CachyOS apps and gaming additions |
| `packages/pacman-kde.txt` | packages only worth having on Plasma |
| `packages/pacman-omarchy.txt` | packages only worth having on Omarchy |
| `packages/taskbar.txt` | pinned launchers, in order (KDE only) |
| `packages/brave-extensions.txt` | extensions to auto-install |
| `omarchy/hypr/` | window rules, input and monitor layout, installed into `~/.config/hypr/` |
| `omarchy/themes/<theme>/` | custom themes installed into `~/.config/omarchy/themes/`, applied by name |
| `omarchy/backgrounds/<theme>/` | extra wallpapers installed into that theme's user folder |
| `~/.config/arch-setup/smb.conf` | network share settings — **outside the repo**, written on first run |
| `install.sh` | panel height, tray, homepage, power profile, every Omarchy setting — as variables at the top |
