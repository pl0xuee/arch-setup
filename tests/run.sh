#!/usr/bin/env bash
#
# Tests for install.sh. Runs entirely locally — installs nothing, needs no VM.
#
# Covers the parts that can actually be wrong without a fresh machine to try
# them on: argument handling, the package-list parser, the GitHub release-API
# parsing, the generated .desktop file, and that --dry-run really is inert.
#
#   ./tests/run.sh
#
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(dirname "$TESTS_DIR")"
SCRIPT="$REPO_ROOT/install.sh"

PASS=0; FAIL=0
GREEN=$'\e[32m'; RED=$'\e[31m'; DIM=$'\e[2m'; BOLD=$'\e[1m'; RESET=$'\e[0m'

pass() { PASS=$((PASS+1)); printf '  %s✓%s %s\n' "$GREEN" "$RESET" "$1"; }
fail() { FAIL=$((FAIL+1)); printf '  %s✗%s %s\n' "$RED" "$RESET" "$1"
         [[ $# -gt 1 ]] && printf '      %sgot: %s%s\n' "$DIM" "$2" "$RESET"; }
group(){ printf '\n%s%s%s\n' "$BOLD" "$1" "$RESET"; }

check_eq() { # desc, expected, actual
    if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1" "expected [$2], got [$3]"; fi
}
check_contains() { # desc, needle, haystack
    if [[ "$3" == *"$2"* ]]; then pass "$1"; else fail "$1" "no '$2' in: $3"; fi
}

# Pull in the functions without running main().
# shellcheck source=../install.sh
source "$SCRIPT"
# install.sh runs under `set -euo pipefail`, and sourcing leaks all of that into
# this shell. Each part breaks the suite differently:
#   -e         aborts on the first deliberately-failing command
#   pipefail   makes `awk ... | grep -q ...` report failure even on a match,
#              because grep -q exits early and awk dies of SIGPIPE
#   -u         turns any unset variable in a test into a hard error
# Turn the lot off; the tests manage their own exit codes.
set +e +u +o pipefail

# ── argument handling ─────────────────────────────────────────────────────────
group "Argument handling"

out="$(bash "$SCRIPT" --help 2>&1)"; rc=$?
check_eq "--help exits 0" "0" "$rc"
check_contains "--help documents --dry-run" "--dry-run" "$out"

out="$(bash "$SCRIPT" --bogus 2>&1)"; rc=$?
[[ $rc -ne 0 ]] && pass "unknown option is rejected" || fail "unknown option is rejected" "exit $rc"
check_contains "unknown option names the culprit" "--bogus" "$out"

out="$(bash "$SCRIPT" --only nonsense 2>&1)"; rc=$?
[[ $rc -ne 0 ]] && pass "--only rejects an invalid step" || fail "--only rejects an invalid step" "exit $rc"

# ── set -e footguns ───────────────────────────────────────────────────────────
group "set -e cannot silently kill the run"

# A function whose LAST command is `[[ cond ]] && something` returns 1 when the
# condition is false. Called as `wanted x && install_x`, that's the command after
# the final &&, which set -e does NOT exempt — so the script exits, silently,
# with no summary and every later step skipped. This actually happened.
if awk '/^install_packages\(\)/,/^}/' "$SCRIPT" | grep -qE '^\s*\[\[.*\]\] && report'; then
    fail "install_packages doesn't end on a bare [[ ]] && ..." \
         "returns 1 when nothing new was installed; set -e kills the whole run"
else
    pass "install_packages doesn't end on a bare [[ ]] && ..."
fi

# `--only` with no value: `shift 2` fails, set -e exits, user sees nothing.
out="$(bash "$SCRIPT" --only 2>&1)"; rc=$?
[[ $rc -ne 0 ]] && pass "--only with no value exits non-zero" || fail "--only with no value exits non-zero"
check_contains "--only with no value explains itself" "needs a step" "$out"

# ── package-list parser ───────────────────────────────────────────────────────
group "Package-list parser"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

cat > "$tmp/list.txt" <<'EOF'
# a leading comment
alpha

beta      # trailing comment
   # indented comment
gamma
EOF

mapfile -t parsed < <(read_list "$tmp/list.txt")
check_eq "strips comments and blanks" "alpha beta gamma" "${parsed[*]}"
check_eq "yields exactly 3 entries" "3" "${#parsed[@]}"

# The real lists must not be empty and must not smuggle a '#' through.
mapfile -t real < <(read_list "$REPO_ROOT/packages/pacman.txt")
[[ ${#real[@]} -gt 0 ]] && pass "pacman.txt is non-empty (${#real[@]} packages)" \
                        || fail "pacman.txt is non-empty"
if printf '%s\n' "${real[@]}" | grep -q '#'; then
    fail "no '#' survives the parser"
else
    pass "no '#' survives the parser"
fi
# A stray space would silently become two bogus package names.
if printf '%s\n' "${real[@]}" | grep -q ' '; then
    fail "no package name contains a space"
else
    pass "no package name contains a space"
fi

# No program is installed through Flatpak, on any desktop.
if [[ -e "$REPO_ROOT/packages/flatpak.txt" ]] || grep -qE 'flatpak (install|remote-add)' "$SCRIPT"; then
    fail "nothing is installed through Flatpak"
else
    pass "nothing is installed through Flatpak"
fi

mapfile -t om < <(read_list "$REPO_ROOT/packages/pacman-omarchy.txt")
check_eq "pacman-omarchy.txt parses to the Proton CLI" "proton-vpn-cli" "${om[*]}"
if printf '%s\n' "${real[@]}" | grep -qx 'proton-vpn-gtk-app\|proton-vpn-cli'; then
    fail "no Proton client is in the shared list" "it belongs to the Omarchy-only Proton for Omarchy widget"
else
    pass "no Proton client is in the shared list"
fi

# rsync arrived with the desktop-rice step and was kept after it was removed.
if printf '%s\n' "${real[@]}" | grep -qx rsync; then
    pass "pacman.txt installs rsync"
else
    fail "pacman.txt installs rsync" "listed under General desktop"
fi

# kscreen and qt6-imageformats came from the rice too and now live in the
# KDE-only list — both drag a slice of Plasma onto a box that has no use for it.
# Assert they are in exactly one list, so a merge that "tidied" them back into
# pacman.txt doesn't quietly reintroduce that on Omarchy.
# Assert the file exists before reading it. Every check below it is a negative
# ("this name is NOT in that list"), which an empty array satisfies — so without
# this, a list file that was never committed makes the suite go green for
# precisely the deployment it would break.
for f in omarchy-repo pacman-kde pacman-cachyos; do
    if [[ -f "$REPO_ROOT/packages/$f.txt" ]]; then
        pass "packages/$f.txt exists"
    else
        fail "packages/$f.txt exists" "install.sh skips a missing list; the checks below would pass on nothing"
    fi
done

mapfile -t kde_pkgs < <(read_list "$REPO_ROOT/packages/pacman-kde.txt")
for p in kscreen qt6-imageformats; do
    if printf '%s\n' "${kde_pkgs[@]}" | grep -qx "$p"; then
        pass "pacman-kde.txt installs $p"
    else
        fail "pacman-kde.txt installs $p" "the KDE-only list is where these belong"
    fi
    if printf '%s\n' "${real[@]}" | grep -qx "$p"; then
        fail "$p is not also in pacman.txt" "it would be installed on Omarchy too"
    else
        pass "$p is not also in pacman.txt"
    fi
done

# The shared repo list must remain installable from Arch's own repositories.
mapfile -t omarchy_repo_pkgs < <(read_list "$REPO_ROOT/packages/omarchy-repo.txt")
check_eq "the omarchy-repo list contains only Brave Origin" \
    "brave-origin-bin" "${omarchy_repo_pkgs[*]}"
if [[ -e "$REPO_ROOT/packages/aur.txt" ]]; then
    fail "there is no AUR package list any more" "packages/aur.txt is back"
else
    pass "there is no AUR package list any more"
fi
if grep -qE '(^|[^a-z])(yay|paru)( |$)|--aur' "$SCRIPT"; then
    fail "install.sh never calls an AUR helper" "$(grep -nE '(^|[^a-z])(yay|paru)( |$)|--aur' "$SCRIPT" | head -3)"
else
    pass "install.sh never calls an AUR helper"
fi

if arch_only="$(pacman -Sl core extra multilib 2>/dev/null | awk '{print $2}' | sort -u)" \
   && [[ -n "$arch_only" ]]; then
    unavailable=()
    for p in "${real[@]}"; do
        grep -qxF "$p" <<<"$arch_only" || unavailable+=("$p")
    done
    if [[ ${#unavailable[@]} -eq 0 ]]; then
        pass "every one of the ${#real[@]} pacman.txt packages exists in plain Arch's repos"
    else
        fail "every pacman.txt package exists in plain Arch's repos" \
             "Omarchy could not install these, and pacman fails the whole transaction: ${unavailable[*]}"
    fi
else
    printf '  %s·%s core/extra/multilib not all enabled — skipping the plain-Arch availability check\n' "$DIM" "$RESET"
fi

leaked=()
for p in "${omarchy_repo_pkgs[@]}"; do
    printf '%s\n' "${real[@]}" | grep -qx "$p" && leaked+=("$p")
done
if [[ ${#leaked[@]} -eq 0 ]]; then
    pass "no omarchy-repo package leaked into pacman.txt (${#omarchy_repo_pkgs[@]} checked)"
else
    fail "no omarchy-repo package leaked into pacman.txt" \
         "these would break the whole transaction on plain Arch: ${leaked[*]}"
fi


# AgentTileCLI was dropped from the setup, and its build-only dependencies with
# it. Nothing else in the list needs these (gtk4 came back for poe2-pricer).
for p in rust vte4 libadwaita gtksourceview5; do
    if printf '%s\n' "${real[@]}" | grep -qx "$p"; then
        fail "pacman.txt no longer installs $p" "it was only there for AgentTileCLI"
    else
        pass "pacman.txt no longer installs $p"
    fi
done
if grep -qi agenttile "$SCRIPT" "$REPO_ROOT/packages/"*.txt; then
    fail "AgentTileCLI is gone from the script and package lists" "$(grep -il agenttile "$SCRIPT" "$REPO_ROOT/packages/"*.txt | tr '\n' ' ')"
else
    pass "AgentTileCLI is gone from the script and package lists"
fi

# Music AI Player's importer shells out to whatever is on PATH — it doesn't
# bundle either of these. Without them the app starts and plays fine and the
# Import panel simply refuses, which is a silent half-install: the feature the
# app's own README calls the reliable way to fill the library just isn't there.
for p in yt-dlp ffmpeg; do
    if printf '%s\n' "${real[@]}" | grep -qx "$p"; then
        pass "pacman.txt installs $p (Music AI Player)"
    else
        fail "pacman.txt installs $p (Music AI Player)" "the YouTube importer refuses without it"
    fi
done

# ── every package actually resolves in an enabled repo ────────────────────────
group "Package names resolve (live pacman query)"

missing=()
for p in "${real[@]}"; do
    pacman -Si "$p" >/dev/null 2>&1 || missing+=("$p")
done
if [[ ${#missing[@]} -eq 0 ]]; then
    pass "all ${#real[@]} packages found in enabled repos"
else
    fail "all packages resolve" "not found: ${missing[*]}"
fi

# The KDE-only list has to resolve too — it goes through the same pacman
# transaction as pacman.txt on any Plasma box.
missing=()
for p in "${kde_pkgs[@]}"; do
    pacman -Si "$p" >/dev/null 2>&1 || missing+=("$p")
done
if [[ ${#missing[@]} -eq 0 ]]; then
    pass "all ${#kde_pkgs[@]} KDE-only packages found in enabled repos"
else
    fail "all KDE-only packages resolve" "not found: ${missing[*]}"
fi

# ── Omarchy-repo packages, without the AUR or gaming changes ──────────────────
group "Omarchy-repo packages"

conf_before="$(sha256sum /etc/pacman.conf)"
# With the omarchy repo enabled, Brave Origin comes from it through pacman.
out="$( distro_id() { printf arch; }
        pacman-conf() { printf 'omarchy\ncore\nextra\nmultilib\n'; }
        pacman() { [[ "$1" == -Slq && "$2" == omarchy ]] && printf 'brave-bin\nbrave-origin-bin\n'; return 0; }
        DRY_RUN=1 SKIP_UPGRADE=1 DESKTOP=omarchy
        install_packages 2>&1 )"; rc=$?
check_eq "the omarchy-repo plan succeeds with no AUR helper" 0 "$rc"
check_contains "the omarchy repo supplies brave-origin-bin through pacman" \
    "brave-origin-bin" "$(grep -F '[dry-run] sudo pacman' <<<"$out")"
if grep -qE 'cachyos|pacman-key|lib32-vulkan-radeon|protonup-qt|wine|gamescope|mangohud' <<<"$out"; then
    fail "the dry run adds no CachyOS sources or gaming packages" "$out"
else
    pass "the dry run adds no CachyOS sources or gaming packages"
fi

# Plain Arch without the omarchy repo: skipped with a warning, not fatal.
out="$( distro_id() { printf arch; }
        pacman-conf() { printf 'core\nextra\nmultilib\n'; }
        DRY_RUN=1 SKIP_UPGRADE=1 DESKTOP=other
        install_packages 2>&1 )"; rc=$?
check_eq "no omarchy repo is not fatal" 0 "$rc"
check_contains "no omarchy repo warns what was skipped" "not installed: brave-origin-bin" "$out"
if grep -F '[dry-run] sudo pacman' <<<"$out" | grep -qF brave-origin-bin; then
    fail "brave-origin-bin is not requested without the omarchy repo" "$out"
else
    pass "brave-origin-bin is not requested without the omarchy repo"
fi
check_eq "a package dry run leaves pacman.conf untouched" "$conf_before" "$(sha256sum /etc/pacman.conf)"

for p in cachyos-gaming-meta cachyos-gaming-applications protonup-qt \
         proton-cachyos-slr wine-cachyos-opt lib32-vulkan-radeon; do
    if printf '%s\n' "${real[@]}" "${omarchy_repo_pkgs[@]}" | grep -qx "$p"; then
        fail "$p is left out of the Omarchy package lists"
    else
        pass "$p is left out of the Omarchy package lists"
    fi
done

# Package selection must follow the distro, even when another desktop is used.
group "Distro-specific packages"
mapfile -t native_pkgs < <(read_list "$REPO_ROOT/packages/pacman-cachyos.txt")
check_eq "native CachyOS retains its apps and gaming packages" \
    "brave-origin-bin cachyos-gaming-meta cachyos-gaming-applications lib32-vulkan-radeon" \
    "${native_pkgs[*]}"
for distro in omarchy arch cachyos; do
    for desktop in omarchy kde other; do
        out="$( distro_id() { printf '%s' "$distro"; }
                pacman-conf() { printf 'core\nextra\nmultilib\ncachyos\n'; }
                DRY_RUN=1 SKIP_UPGRADE=1 DESKTOP="$desktop"
                install_packages 2>&1 )"; rc=$?
        check_eq "$distro with $desktop desktop has a valid package plan" 0 "$rc"
        if [[ "$distro" == cachyos ]]; then
            check_contains "$distro/$desktop uses the CachyOS package list" \
                "${native_pkgs[*]}" "$out"
        else
            if [[ "$out" == *cachyos-gaming* || "$out" == *protonup-qt* || "$out" == *lib32-vulkan-radeon* ]]; then
                fail "$distro/$desktop keeps its gaming defaults" "$out"
            else
                pass "$distro/$desktop keeps its gaming defaults"
            fi
        fi
    done
done
out="$( distro_id() { printf cachyos; }
        pacman-conf() { printf 'core\nextra\ncachyos\n'; }
        have() { return 1; }
        sudo() { printf 'MOCK_PACMAN %s\n' "$*"; }
        pacman() { [[ "$1" == -Qq ]] && printf 'existing-package\n'; }
        DRY_RUN=0 SKIP_UPGRADE=1 DESKTOP=kde
        install_packages 2>&1 )"; rc=$?
check_eq "native CachyOS installs its packages" 0 "$rc"
check_contains "native CachyOS passes its apps to pacman" "${native_pkgs[*]}" "$out"
out="$( distro_id() { printf cachyos; }
        pacman-conf() { printf 'core\nextra\n'; }
        sudo() { echo UNEXPECTED_SUDO; }
        DRY_RUN=0 SKIP_UPGRADE=0 DESKTOP=kde
        install_packages 2>&1 )"; rc=$?
[[ $rc -ne 0 ]] && pass "missing native CachyOS repos stop the package step" \
                 || fail "missing native CachyOS repos stop the package step"
check_contains "missing native repositories explain the fix" 'restore its repository configuration' "$out"
if [[ "$out" == *UNEXPECTED_SUDO* ]]; then
    fail "missing native repositories are detected before changes" "$out"
else
    pass "missing native repositories are detected before changes"
fi

# ── desktop detection ─────────────────────────────────────────────────────────
group "Desktop detection"

# --desktop is the escape hatch when the guess is wrong, so it must actually
# win over every marker on the box.
for d in kde omarchy other; do
    ( DESKTOP_FORCED="$d"; DESKTOP=""; detect_desktop; [[ "$DESKTOP" == "$d" ]] ) \
        && pass "--desktop $d overrides detection" \
        || fail "--desktop $d overrides detection"
done

out="$(bash "$SCRIPT" --desktop bogus 2>&1)"; rc=$?
[[ $rc -ne 0 ]] && pass "--desktop rejects an unknown desktop" \
                || fail "--desktop rejects an unknown desktop" "exit $rc"
out="$(bash "$SCRIPT" --desktop 2>&1)"; rc=$?
[[ $rc -ne 0 ]] && pass "--desktop with no argument is an error, not a silent exit" \
                || fail "--desktop with no argument is an error" "exit $rc"

# The session on screen beats whatever is installed: a box carrying both KDE and
# Omarchy is judged by the session its owner is logged into.
d="$( DESKTOP_FORCED=""; DESKTOP=""; XDG_CURRENT_DESKTOP="KDE"; detect_desktop; printf '%s' "$DESKTOP" )"
check_eq "XDG_CURRENT_DESKTOP=KDE detects kde" "kde" "$d"
d="$( DESKTOP_FORCED=""; DESKTOP=""; XDG_CURRENT_DESKTOP="plasma"; detect_desktop; printf '%s' "$DESKTOP" )"
check_eq "the session match is case-insensitive" "kde" "$d"

# Omarchy 3.x exports OMARCHY_PATH; Hyprland sets XDG_CURRENT_DESKTOP=Hyprland,
# which must NOT be mistaken for a Plasma session.
d="$( DESKTOP_FORCED=""; DESKTOP=""; XDG_CURRENT_DESKTOP="Hyprland"; DESKTOP_SESSION="hyprland"
      OMARCHY_PATH=/usr/share/omarchy; detect_desktop; printf '%s' "$DESKTOP" )"
check_eq "OMARCHY_PATH under Hyprland detects omarchy" "omarchy" "$d"

# Over SSH or from a TTY there is no session environment at all, so detection
# falls back to the install path — the case that matters most, since that's how
# this script is often run.
d="$( DESKTOP_FORCED=""; DESKTOP=""; XDG_CURRENT_DESKTOP=""; DESKTOP_SESSION=""; OMARCHY_PATH=""
      HOME="$tmp/omahome"; mkdir -p "$HOME/.local/share/omarchy"; detect_desktop; printf '%s' "$DESKTOP" )"
check_eq "an omarchy clone in HOME is found with no session env" "omarchy" "$d"

# Neither KDE nor Omarchy: everything desktop-specific has to skip rather than
# guess. plasmashell is the KDE fallback marker precisely so this holds.
d="$( DESKTOP_FORCED=""; DESKTOP=""; XDG_CURRENT_DESKTOP="GNOME"; DESKTOP_SESSION=""; OMARCHY_PATH=""
      HOME="$tmp/gnomehome"; mkdir -p "$HOME"
      have() { [[ "$1" != plasmashell && "$1" != omarchy-version ]]; }
      detect_desktop; printf '%s' "$DESKTOP" )"
check_eq "a desktop that is neither reports 'other'" "other" "$d"

# ...and it must still report 'other' when the markers for another desktop are
# sitting on disk. This is the normal state of a CachyOS box whose owner added
# GNOME or bare Hyprland and logged into that: Plasma is still installed, but
# configuring its panel and its idle timers would be configuring a desktop
# nobody is looking at. The session is the authority, which is why the
# installed-package fallback only runs when there is no session at all.
#
# omarchy_installed is stubbed false because that is the scenario — a box
# WITHOUT Omarchy — and the suite has to be able to describe it from a machine
# that does have /usr/share/omarchy on it.
for x in GNOME Hyprland XFCE; do
    d="$( DESKTOP_FORCED=""; DESKTOP=""; XDG_CURRENT_DESKTOP="$x"; DESKTOP_SESSION=""; OMARCHY_PATH=""
          HOME="$tmp/gnomehome"; omarchy_installed() { return 1; }
          detect_desktop; printf '%s' "$DESKTOP" )"
    check_eq "a $x session isn't called kde just because plasmashell is installed" "other" "$d"
done

# The converse of the Hyprland case: Omarchy IS a Hyprland session and sets
# nothing more specific, so the session name alone cannot tell the two apart.
# Both facts together can.
d="$( DESKTOP_FORCED=""; DESKTOP=""; XDG_CURRENT_DESKTOP="Hyprland"; DESKTOP_SESSION=""; OMARCHY_PATH=""
      omarchy_installed() { return 0; }
      detect_desktop; printf '%s' "$DESKTOP" )"
check_eq "Hyprland on a box that has Omarchy is omarchy" "omarchy" "$d"

# And the bug this ordering exists to prevent: an Omarchy install is on the
# disk, but the user is logged into something else. Installed markers must not
# beat the session — otherwise every Omarchy-only step runs against a desktop
# that is not on screen.
for x in GNOME XFCE KDE; do
    want=other; [[ "$x" == KDE ]] && want=kde
    d="$( DESKTOP_FORCED=""; DESKTOP=""; XDG_CURRENT_DESKTOP="$x"; DESKTOP_SESSION=""
          OMARCHY_PATH=/usr/share/omarchy
          detect_desktop; printf '%s' "$DESKTOP" )"
    check_eq "a $x session beats an Omarchy install on disk" "$want" "$d"
done

# The converse, so the fix above can't be "solved" by never consulting the
# installed packages: with NO session environment — an SSH command, a TTY — the
# installed-package fallback is all there is, and it must still find KDE.
d="$( DESKTOP_FORCED=""; DESKTOP=""; XDG_CURRENT_DESKTOP=""; DESKTOP_SESSION=""; OMARCHY_PATH=""
      HOME="$tmp/gnomehome"; have() { [[ "$1" == plasmashell ]]; }
      omarchy_installed() { return 1; }
      detect_desktop; printf '%s' "$DESKTOP" )"
check_eq "no session env at all still detects kde from plasmashell" "kde" "$d"

# kwriteconfig6 must NOT be what decides "this is KDE". It ships in kconfig,
# which rides in behind any single KDE app — Omarchy's own package list has
# kdenlive — and using it here would run the Plasma panel step on Hyprland.
if awk '/^detect_desktop\(\)/,/^}/' "$SCRIPT" | sed 's/#.*//' | grep -q 'kwriteconfig6'; then
    fail "detection doesn't key off kwriteconfig6" \
         "kconfig arrives with any KDE app; this would call Omarchy 'kde'"
else
    pass "detection doesn't key off kwriteconfig6"
fi

# ── the KDE-only steps really are gated ───────────────────────────────────────
group "KDE-only steps skip elsewhere"

# Both of these write Plasma's own config files. Off KDE there is nothing there
# to write — and, worse, configure_taskbar stops plasmashell, which on a box
# without one is a pgrep that finds nothing and a config file it would create
# from scratch for no reader.
for fn in configure_powerdevil configure_taskbar; do
    if awk "/^$fn\(\)/,/^}/" "$SCRIPT" | grep -q '\[\[ "\$DESKTOP" != kde \]\]'; then
        pass "$fn returns early off KDE"
    else
        fail "$fn returns early off KDE" "it would write Plasma config on Omarchy"
    fi
done

# The footgun this repo already guards install_packages against, now reachable
# through the new skip paths: configure_system's value is configure_taskbar's,
# and it is called as `wanted config && configure_system` — the command after
# the final &&, which set -e does NOT exempt. A non-zero return there ends the
# run with every step already done, just before the summary prints.
for d in kde omarchy other; do
    if ( set -e
         DESKTOP="$d" DRY_RUN=1
         have() { case "$1" in kwriteconfig6|kreadconfig6|plasmashell) return 1 ;;
                               *) command -v "$1" >/dev/null 2>&1 ;; esac; }
         wanted config && configure_system ) >/dev/null 2>&1; then
        pass "configure_system returns 0 on $d"
    else
        fail "configure_system returns 0 on $d" \
             "set -e would kill the run just before the summary"
    fi
done

if ( set -e
     DESKTOP=omarchy DRY_RUN=1 SKIP_UPGRADE=1
     wanted packages && install_packages ) >/dev/null 2>&1; then
    pass "install_packages returns 0 without adding a repository"
else
    fail "install_packages returns 0 without adding a repository" \
         "set -e would kill the run before any other step"
fi

gate_home="$tmp/gatehome"; mkdir -p "$gate_home/.config"
( HOME="$gate_home" DESKTOP=omarchy DRY_RUN=0 configure_powerdevil ) >/dev/null 2>&1
if [[ -e "$gate_home/.config/powerdevilrc" ]]; then
    fail "no powerdevilrc is written on Omarchy" "the file was created anyway"
else
    pass "no powerdevilrc is written on Omarchy"
fi

out="$( HOME="$gate_home" DESKTOP=omarchy DRY_RUN=1 configure_taskbar 2>&1 )"
check_contains "the taskbar step says why it skipped" "no Plasma panel" "$out"

# ── the Brave profile directory follows the Brave that's installed ────────────
group "Brave profile directory"

# brave-origin-bin and upstream brave-bin are
# different builds with different profile directories. Writing the filter lists
# and the KeePassXC manifest into the wrong one is silent: no error, no effect,
# and the extension simply never reaches the database.
d="$( have() { [[ "$1" == brave-origin ]]; }; brave_profile_dir )"
check_eq "brave-origin installed -> Brave-Origin" "$HOME/.config/BraveSoftware/Brave-Origin" "$d"
d="$( have() { [[ "$1" == brave ]]; }; brave_profile_dir )"
check_eq "upstream brave installed -> Brave-Browser" "$HOME/.config/BraveSoftware/Brave-Browser" "$d"

# Neither installed yet — this run may be about to install one. An existing
# profile is the next best evidence; failing that, Origin is the default.
d="$( have() { false; }; HOME="$tmp/nobrave"; mkdir -p "$HOME/.config/BraveSoftware/Brave-Browser"; brave_profile_dir )"
check_eq "no brave, but a Brave-Browser profile -> Brave-Browser" \
    "$tmp/nobrave/.config/BraveSoftware/Brave-Browser" "$d"
# With no installed browser or profile, use the Origin build in omarchy-repo.txt.
d="$( have() { false; }
      HOME="$tmp/nobrave2"; mkdir -p "$HOME"; brave_profile_dir )"
check_eq "no browser or profile -> Brave-Origin" \
    "$tmp/nobrave2/.config/BraveSoftware/Brave-Origin" "$d"

# ── the KeePassXC step must not need KDE ──────────────────────────────────────
group "INI writing without kwriteconfig6"

# kwriteconfig6 ships in kconfig. KeePassXC is Qt, not KDE, and is exactly as
# useful on Omarchy — but calling kwriteconfig6 there unguarded is exit 127,
# which under set -e ends the whole run on the spot.
ini="$tmp/kp/keepassxc.ini"; mkdir -p "$(dirname "$ini")"
( have() { false; }; ini_set "$ini" Browser Enabled true )
check_contains "creates the file and the group" "[Browser]" "$(cat "$ini" 2>/dev/null)"
check_contains "writes the key"                 "Enabled=true" "$(cat "$ini" 2>/dev/null)"

# Qt writes CamelCase keys and values containing % (percent-encoded paths).
# configparser lowercases keys and interpolates % unless told not to — either
# would corrupt a real keepassxc.ini rather than just failing.
printf '[General]\nLastDir=%%2Fhome%%2Fme\n' > "$ini"
( have() { false; }; ini_set "$ini" Browser Enabled true )
kept="$(cat "$ini" 2>/dev/null)"
check_contains "preserves an existing CamelCase key" "LastDir="        "$kept"
check_contains "preserves a % in an existing value"  "%2Fhome%2Fme"    "$kept"
check_contains "still adds the new group"            "Enabled=true"    "$kept"

if awk '/^configure_keepassxc_browser\(\)/,/^}/' "$SCRIPT" | grep -qE '^\s*kwriteconfig6'; then
    fail "the KeePassXC step calls kwriteconfig6 unguarded" \
         "exit 127 on Omarchy, and set -e ends the run there"
else
    pass "the KeePassXC step never calls kwriteconfig6 unguarded"
fi

# ── taskbar list ──────────────────────────────────────────────────────────────
group "Taskbar launcher list"

mapfile -t tb < <(read_list "$REPO_ROOT/packages/taskbar.txt")
check_eq "taskbar.txt parses to 11 launchers" "11" "${#tb[@]}"

# Every entry must be a .desktop name — 'applications:' prefixes or bare app
# names silently produce a dead tile rather than an error.
bad=()
for e in "${tb[@]}"; do
    [[ "$e" == *.desktop ]] || bad+=("$e")
done
if [[ ${#bad[@]} -eq 0 ]]; then
    pass "every entry is a .desktop file name"
else
    fail "every entry is a .desktop file name" "not .desktop: ${bad[*]}"
fi

# The order IS the feature — assert it, so a careless edit that reshuffles the
# list gets caught rather than silently rearranging the taskbar.
check_eq "launchers are in the intended order" \
    "brave-origin.desktop vesktop.desktop steam.desktop org.keepassxc.KeePassXC.desktop org.kde.dolphin.desktop com.streamhub.app.desktop com.stalkergamma.gui.desktop com.lorerim.autoinstall.desktop com.wowwotlk.autoinstall.desktop music-ai-player.desktop kvistcode.desktop" \
    "${tb[*]}"

# ── KDE power settings ────────────────────────────────────────────────────────
group "KDE power settings (powerdevil)"

if have kwriteconfig6; then
    pd_home="$tmp/pdhome"; mkdir -p "$pd_home/.config"
    # DESKTOP is set explicitly: the step is gated on it now, and the suite
    # never runs preflight, so it would otherwise be empty and skip everything.
    ( HOME="$pd_home" DESKTOP=kde DRY_RUN=0 configure_powerdevil ) >/dev/null 2>&1
    pd="$(cat "$pd_home/.config/powerdevilrc" 2>/dev/null || true)"

    # 0 is "do nothing". Any other value here means the machine suspends itself
    # mid-build, which is the whole thing this setting exists to prevent.
    check_contains "idle suspend is off"        "AutoSuspendAction=0"                  "$pd"
    check_contains "dimming is off"             "DimDisplayWhenIdle=false"             "$pd"
    check_contains "screen still turns off"     "TurnOffDisplayWhenIdle=true"          "$pd"
    check_contains "screen off after 10m"       "TurnOffDisplayIdleTimeoutSec=600"     "$pd"
    check_contains "screen off after 1m locked" "TurnOffDisplayIdleTimeoutWhenLockedSec=60" "$pd"

    # Written under [AC], not at the top level: a key in the wrong group is
    # silently ignored by powerdevil, so the file would look right and do nothing.
    if grep -q '^\[AC\]\[Display\]' "$pd_home/.config/powerdevilrc" 2>/dev/null; then
        pass "keys land in the [AC][Display] group"
    else
        fail "keys land in the [AC][Display] group" "$pd"
    fi

    # kwriteconfig6 parses a bare -1 as a command-line option and exits 1, which
    # under set -e would take the entire run down. The `--` is what stops it.
    if awk '/^configure_powerdevil\(\)/,/^}/' "$SCRIPT" | grep -q -- '--key DimDisplayIdleTimeoutSec -- -1'; then
        pass "the negative dim timeout is passed after --"
    else
        fail "the negative dim timeout is passed after --" \
             "a bare -1 makes kwriteconfig6 exit 1 and set -e kills the run"
    fi
else
    printf '  %s·%s kwriteconfig6 not installed — skipping\n' "$DIM" "$RESET"
fi

# ── nothing may block on stdin ────────────────────────────────────────────────
group "No step can hang waiting for input"

# Run the step against a curl that serves a tiny installer. The installer has to
# actually reach sh: a redirect on the end of that pipe makes sh read nothing,
# exit 0, and get reported as a successful install.
cli_home="$tmp/cli"; mkdir -p "$cli_home"
cli_run() { # function, installer text
    ( set -euo pipefail
      HOME="$cli_home"; BIN_DIR="$cli_home/bin"; DRY_RUN=0; export BIN_DIR
      have() { return 1; }
      curl() { printf '%s\n' "$CLI_BODY"; }
      CLI_BODY="$2"; "$1" 2>&1 )
}
for cli in claude codex; do
    rm -rf "$cli_home/bin"
    out="$(cli_run "ensure_${cli}_cli" "mkdir -p \"\$BIN_DIR\"; : > \"\$BIN_DIR/$cli\"; chmod +x \"\$BIN_DIR/$cli\"")"
    [[ -x "$cli_home/bin/$cli" ]] && pass "the $cli installer is really run" || fail "the $cli installer is really run" "$out"
    rm -rf "$cli_home/bin"
    out="$(cli_run "ensure_${cli}_cli" "true")"
    check_contains "a $cli installer that installs nothing is reported as failed" "install failed" "$out"
done

# Kvistcode runs Claude and Codex in its panes, so its step prepares both CLIs.
if awk '/^install_kvistcode\(\)/' "$SCRIPT" | grep -qF 'ensure_claude_cli' &&
   awk '/^install_kvistcode\(\)/' "$SCRIPT" | grep -qF 'ensure_codex_cli'; then
    pass "Kvistcode setup ensures the Claude and Codex CLIs"
else
    fail "Kvistcode setup ensures the Claude and Codex CLIs" \
         "install_kvistcode never calls ensure_claude_cli / ensure_codex_cli"
fi
if awk '/^ensure_codex_cli\(\)/,/^}/' "$SCRIPT" | grep -qF 'curl -fsSL https://chatgpt.com/codex/install.sh | sh'; then
    pass "Codex uses the official standalone installer"
else
    fail "Codex uses the official standalone installer" \
         "ensure_codex_cli is missing the official install command"
fi

# pacman must never stop to ask either.
if grep -qE 'pacman -S(yu)? .*--noconfirm' "$SCRIPT"; then
    pass "pacman runs with --noconfirm"
else
    fail "pacman runs with --noconfirm"
fi

# ── competing launcher pruning ────────────────────────────────────────────────
# A launcher left behind by a manual install claims the same StartupWMClass as
# ours, so KDE binds the running window to whichever it finds first. When it
# picks the stray, the pinned icon never lights up and the app opens a second
# taskbar entry beside it.
group "Competing launcher pruning"

# The real one shells out to kbuildsycoca6, which would rebuild the running
# session's KDE cache — the suite installs nothing and changes nothing.
# Nothing later in this file calls it in-process (the --dry-run tests run
# install.sh as a subprocess), so a no-op for the rest of the run is safe.
refresh_desktop_db() { :; }

prune_dir="$tmp/prune"
mkdir -p "$prune_dir"
APPS_DIR="$prune_dir"
GAMMAGUI_APPIMAGE="/home/user/.local/bin/StalkerGammaGui.AppImage"
GAMMAGUI_DIR="/home/user/.local/share/stalkergammagui"
write_app_desktop gammagui

# what a manual install leaves behind: same window class, different Exec
cat > "$prune_dir/stalker-gamma-gui.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Stalker GAMMA GUI
Exec="/home/user/.local/bin/StalkerGammaGui-x86_64.appimage"
Icon=stalker-gamma-gui
StartupWMClass=StalkerGamma.Gui
EOF

# an unrelated launcher that must survive untouched
cat > "$prune_dir/com.example.other.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Something Else
Exec=/usr/bin/true
StartupWMClass=Something.Else
EOF

DRY_RUN=0
prune_competing_launchers "com.stalkergamma.gui.desktop"

[[ ! -f "$prune_dir/stalker-gamma-gui.desktop" ]] \
    && pass "removes a stray launcher claiming the same StartupWMClass" \
    || fail "removes a stray launcher claiming the same StartupWMClass" "it survived"
[[ -f "$prune_dir/com.stalkergamma.gui.desktop" ]] \
    && pass "keeps our own launcher" \
    || fail "keeps our own launcher" "it was deleted"
[[ -f "$prune_dir/com.example.other.desktop" ]] \
    && pass "leaves unrelated launchers alone" \
    || fail "leaves unrelated launchers alone" "it was deleted"

# --dry-run must not delete: the suite guarantees a dry run changes nothing.
prune_dry="$tmp/prune-dry"
mkdir -p "$prune_dry"
APPS_DIR="$prune_dry"
write_app_desktop gammagui
cp "$prune_dir/com.example.other.desktop" "$prune_dry/" 2>/dev/null
cat > "$prune_dry/stalker-gamma-gui.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Stalker GAMMA GUI
StartupWMClass=StalkerGamma.Gui
EOF

DRY_RUN=1
prune_competing_launchers "com.stalkergamma.gui.desktop" >/dev/null
DRY_RUN=0

[[ -f "$prune_dry/stalker-gamma-gui.desktop" ]] \
    && pass "--dry-run reports but deletes nothing" \
    || fail "--dry-run reports but deletes nothing" "the stray was removed during a dry run"

# The class is a literal, not a pattern. Every class here contains a dot —
# StalkerGamma.Gui, Lorerim.Gui — and an unescaped dot in a regex matches any
# character, so a launcher for a different app would be deleted.
prune_re="$tmp/prune-regex"
mkdir -p "$prune_re"
APPS_DIR="$prune_re"
printf '[Desktop Entry]\nStartupWMClass=StalkerGammaXGui\n' > "$prune_re/innocent.desktop"
DRY_RUN=0
prune_competing_launchers "com.stalkergamma.gui.desktop" >/dev/null 2>&1
[[ -f "$prune_re/innocent.desktop" ]] \
    && pass "matches the window class literally, not as a regex" \
    || fail "matches the window class literally, not as a regex" \
            "a launcher for StalkerGammaXGui was deleted by the dot in StalkerGamma.Gui"

# Claiming a removal that didn't happen is worse than the duplicate icon: it
# reports the problem fixed while it is still there.
if [[ "$(id -u)" -eq 0 ]]; then
    printf '  %s·%s running as root — skipping the unremovable-file check\n' "$DIM" "$RESET"
else
    prune_ro="$tmp/prune-readonly"
    mkdir -p "$prune_ro"
    APPS_DIR="$prune_ro"
    printf '[Desktop Entry]\nStartupWMClass=StalkerGamma.Gui\n' > "$prune_ro/stuck.desktop"
    chmod 500 "$prune_ro"
    prune_msg="$(prune_competing_launchers "com.stalkergamma.gui.desktop" 2>&1)"
    chmod 700 "$prune_ro"

    if [[ -f "$prune_ro/stuck.desktop" && "$prune_msg" == *"removed stuck.desktop"* ]]; then
        fail "doesn't claim to have removed a file it couldn't" "$prune_msg"
    else
        pass "doesn't claim to have removed a file it couldn't"
    fi
fi

# The class is read from the launcher we wrote rather than passed in at each
# call site. Seven apps would otherwise repeat the literal seven times, and
# these do drift — 63b72a5 changed GridDown's from GridDown to griddown.
prune_derive="$tmp/prune-derive"
mkdir -p "$prune_derive"
APPS_DIR="$prune_derive"
GAMMAGUI_APPIMAGE="/home/user/.local/bin/StalkerGammaGui.AppImage"
GAMMAGUI_DIR="/home/user/.local/share/stalkergammagui"
write_app_desktop gammagui
printf '[Desktop Entry]\nStartupWMClass=StalkerGamma.Gui\n' > "$prune_derive/stray.desktop"
DRY_RUN=0
prune_competing_launchers "com.stalkergamma.gui.desktop" >/dev/null 2>&1
[[ ! -f "$prune_derive/stray.desktop" ]] \
    && pass "reads the window class from the launcher it keeps" \
    || fail "reads the window class from the launcher it keeps" "the stray survived"

# Nothing to compare against must mean nothing is touched. If a missing or
# class-less launcher yielded an empty class, a loose match would sweep the
# whole directory.
prune_none="$tmp/prune-noclass"
mkdir -p "$prune_none"
APPS_DIR="$prune_none"
printf '[Desktop Entry]\nName=Some Other App\nExec=/usr/bin/true\n' > "$prune_none/bystander.desktop"
prune_competing_launchers "com.stalkergamma.gui.desktop" >/dev/null 2>&1
[[ -f "$prune_none/bystander.desktop" ]] \
    && pass "a missing launcher prunes nothing" \
    || fail "a missing launcher prunes nothing" "it deleted an unrelated launcher"

printf '[Desktop Entry]\nName=Ours\nExec=/usr/bin/true\n' > "$prune_none/com.stalkergamma.gui.desktop"
prune_competing_launchers "com.stalkergamma.gui.desktop" >/dev/null 2>&1
[[ -f "$prune_none/bystander.desktop" ]] \
    && pass "a launcher with no StartupWMClass prunes nothing" \
    || fail "a launcher with no StartupWMClass prunes nothing" "an empty class matched everything"

# ...and a missing launcher must RETURN 0, not merely delete nothing. The test
# two above only checks the latter, and this harness clears the -e and pipefail
# it would need to see the difference: under install.sh's real flags, sed exiting
# 2 on the missing file was handed to the assignment by pipefail and killed the
# whole run. It fires on the dry-run path of every app (nothing writes the
# launcher there) on any box where $APPS_DIR already exists. So assert the exit
# status under the flags the script actually runs with, not the harness's.
if ( set -eo pipefail
     APPS_DIR="$prune_none"
     prune_competing_launchers "not-installed-yet.desktop" >/dev/null 2>&1 ); then
    pass "a missing launcher returns 0 under set -e -o pipefail"
else
    fail "a missing launcher returns 0 under set -e -o pipefail" \
         "prune aborts the run instead of pruning nothing"
fi

# ── GitHub API access ─────────────────────────────────────────────────────────
# Unauthenticated callers get 60 requests/hour per IP, and GitHub answers 403 —
# not 429 — once they're spent. Reading that as "couldn't reach the API" sends
# you hunting for a network fault that isn't there.
group "GitHub API access"

GH_TOKEN="from-gh-token"; GITHUB_TOKEN="from-github-token"
check_eq "GH_TOKEN wins over GITHUB_TOKEN" "from-gh-token" "$(github_token)"

unset GH_TOKEN
check_eq "falls back to GITHUB_TOKEN" "from-github-token" "$(github_token)"

GH_TOKEN=$'padded-token\n'
check_eq "strips newlines so the auth header stays valid" "padded-token" "$(github_token)"
unset GH_TOKEN GITHUB_TOKEN

gh() { printf 'tok-from-gh\n'; }          # the real binary exists, so `have gh` is true
check_eq "falls back to the gh CLI" "tok-from-gh" "$(github_token)"
unset -f gh

# `gh` on PATH is not always the gh binary. Omarchy writes a wrapper into
# ~/.local/bin for every mise-managed tool, and each runs `mise use -g <tool>`
# first — which prints a status banner to STDOUT, ahead of the real output.
# Gluing that onto a good token (which is what stripping the newline and
# keeping both does) produces a 401 that reads exactly like a bad token.
gh() { printf 'mise ~/.config/mise/config.toml tools: gh@2.97.0\ngho_realTokenValue123\n'; }
check_eq "a wrapper's status banner is not mistaken for the token" \
         "gho_realTokenValue123" "$(github_token)"
unset -f gh

# ...and the same when a wrapper prints its banner after the command's output.
gh() { printf 'gho_realTokenValue123\nmise ~/.config/mise/config.toml tools: gh@2.97.0\n'; }
check_eq "a trailing banner is ignored too" "gho_realTokenValue123" "$(github_token)"
unset -f gh

# Nothing token-shaped at all must read as "no token" — the unauthenticated
# path — rather than as a token GitHub will reject with a misleading 401.
gh() { printf 'mise ~/.config/mise/config.toml tools: gh@2.97.0\n'; }
check_eq "banner-only output yields no token, not a bad one" "" "$(github_token)"
unset -f gh

# An explicit token is the user's own choice and is passed through as set:
# classic PATs are 40 bare hex characters with no prefix to match on.
GH_TOKEN=0123456789abcdef0123456789abcdef01234567
check_eq "an explicit classic PAT is passed through verbatim" \
         "0123456789abcdef0123456789abcdef01234567" "$(github_token)"
unset GH_TOKEN

rl_body='{"message":"API rate limit exceeded for 1.2.3.4.","documentation_url":"https://docs.github.com/"}'

msg="$(github_api_diagnose 403 "$rl_body" 0 2>&1)"
check_contains "a 403 rate-limit names the rate limit" "rate limit" "$msg"
check_contains "an unauthenticated 403 suggests a token" "GH_TOKEN" "$msg"

msg="$(github_api_diagnose 403 "$rl_body" 1 2>&1)"
if [[ "$msg" != *"gh auth login"* ]]; then
    pass "an authenticated 403 doesn't suggest logging in again"
else
    fail "an authenticated 403 doesn't suggest logging in again" "$msg"
fi

msg="$(github_api_diagnose 403 '{"message":"Resource not accessible"}' 0 2>&1)"
if [[ "$msg" != *"rate limit"* ]]; then
    pass "a non-rate-limit 403 isn't blamed on the rate limit"
else
    fail "a non-rate-limit 403 isn't blamed on the rate limit" "$msg"
fi

msg="$(github_api_diagnose 404 '{"message":"Not Found"}' 0 2>&1)"
check_contains "a 404 is reported as a missing repo or release" "404" "$msg"

# curl's own -w writes the status line even when the transfer fails, so adding
# another on the error path leaves two — and the body then reads "\n000"
# instead of empty. Only the status is parsed today, so this is latent, but any
# caller that reads the body of a failed request would get that garbage.
unreachable="$(github_api_raw "https://nonexistent.invalid.example/x" 2>/dev/null)"
check_eq "an unreachable host reports status 000" "000" "${unreachable##*$'\n'}"
check_eq "an unreachable host leaves an empty body" "" "${unreachable%$'\n'*}"

# Every release lookup must go through the helper, or it stays unauthenticated
# and keeps reporting a rate-limit refusal as a network failure. Matches any
# curl against /repos, not one spelling of it — the first version of this check
# only looked for `curl -fsSL` and sailed past GridDown's `curl -sSL -w`.
bypass="$(grep -n 'curl[^|]*api\.github\.com/repos' "$SCRIPT" || true)"
if [[ -z "$bypass" ]]; then
    pass "no release lookup bypasses the API helper"
else
    fail "no release lookup bypasses the API helper" "$bypass"
fi

# ── prebuilt AppImages ────────────────────────────────────────────────────────
# Six apps share install_appimage(), so they are tested through it: a stubbed
# release and download are pushed through the real install path (under the real
# `set -euo pipefail`), and the verifiers are run against fixtures, rather than
# grepping the source for the text of each app's own function.
APPIMAGE_KEYS=(vesktop streamhub gammagui lorerim wotlk musicai kvistcode protonplus)

# Stand-in for curl. Serves FAKE_BODY[<url suffix>] (the longest matching suffix
# wins; the empty suffix is the default), writes to -o's target or stdout, logs
# every URL asked for, and fails with curl's own 22 for anything unserved.
declare -A FAKE_BODY=()
fake_curl() {
    local out="" url="" key best="" found=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -o) out="$2"; shift 2 ;;
            -*) shift ;;
            *)  url="$1"; shift ;;
        esac
    done
    [[ -z "${FAKE_CURL_LOG:-}" ]] || printf '%s\n' "$url" >> "$FAKE_CURL_LOG"
    for key in "${!FAKE_BODY[@]}"; do
        # "*" is the default body and loses to any real suffix that matches.
        if [[ "$key" == "*" ]]; then
            [[ $found -eq 1 ]] || { best="$key"; found=1; }
        elif [[ "$url" == *"$key" && ( $found -eq 0 || "$best" == "*" || ${#key} -gt ${#best} ) ]]; then
            best="$key"; found=1
        fi
    done
    [[ $found -eq 1 ]] || return 22
    if [[ -n "$out" ]]; then printf '%s' "${FAKE_BODY[$best]}" > "$out"; else printf '%s' "${FAKE_BODY[$best]}"; fi
}

# The asset each app publishes, and the neighbours a sloppy pattern would grab
# instead. The decoys are listed FIRST, so `head -1` picking the wrong one shows.
declare -A AI_ASSET=(
    [vesktop]="Vesktop-1.0.0.AppImage"
    [streamhub]="StreamHub.AppImage"
    [gammagui]="$GAMMAGUI_ASSET"
    [lorerim]="$LORERIM_ASSET"
    [wotlk]="$WOTLK_ASSET"
    [musicai]="Music.AI.Player_1.0.0_amd64.AppImage"
    [kvistcode]="Kvistcode_1.0.0_amd64.AppImage"
    [protonplus]="ProtonPlus-1.0.0-anylinux-x86_64.AppImage"
)
declare -A AI_DECOYS=(
    [vesktop]="Vesktop-1.0.0-arm64.AppImage Vesktop-1.0.0.AppImage.blockmap vesktop-1.0.0.tar.gz vesktop-1.0.0.x86_64.rpm"
    [streamhub]="StreamHub.AppImage.zsync"
    [gammagui]="$GAMMAGUI_ASSET.zsync"
    [lorerim]="$LORERIM_ASSET.zsync"
    [wotlk]="$WOTLK_ASSET.zsync"
    [musicai]="Music.AI.Player_1.0.0_amd64.deb Music.AI.Player_1.0.0_amd64.deb.sig Music.AI.Player_1.0.0_amd64.AppImage.sig"
    [kvistcode]="Kvistcode-1.0.0-1.x86_64.rpm Kvistcode_1.0.0_amd64.deb Kvistcode_1.0.0_amd64.AppImage.sig Kvistcode_1.0.0_x64-setup.exe"
    [protonplus]="ProtonPlus-1.0.0-anylinux-aarch64.AppImage ProtonPlus-1.0.0-anylinux-x86_64.AppImage.zsync ProtonPlus-1.0.0-archlinux-x86_64.pkg.tar.zst SHA256SUMS.sigstore.json"
)

PAYLOAD="the payload"
PAYLOAD_SHA="$(printf '%s' "$PAYLOAD" | sha256sum | awk '{print $1}')"
OTHER_SHA="$(printf 'something else' | sha256sum | awk '{print $1}')"
PAYLOAD_SHA512_B64="$(python -c 'import base64,hashlib,sys;print(base64.b64encode(hashlib.sha512(sys.argv[1].encode()).digest()).decode())' "$PAYLOAD")"

# appimg_json KEY DIGEST > release.json — the API's view of a release.
appimg_json() {
    local key="$1" digest="$2" decoys="${AI_DECOYS[$1]}"
    python - "$key" "${AI_ASSET[$key]}" "$digest" "$decoys" "$WOTLK_SUMS" <<'PY'
import json, sys
key, asset, digest, decoys, sums = sys.argv[1:6]
names = decoys.split() + [asset] + ([sums] if key in ('wotlk', 'protonplus') else [])
def entry(n):
    e = {'name': n, 'browser_download_url': 'https://example.invalid/download/v1.0.0/' + n}
    if n == asset and digest:
        e['digest'] = 'sha256:' + digest
    return e
print(json.dumps({'tag_name': 'v1.0.0', 'assets': [entry(n) for n in names]}, indent=2))
PY
}

# appimg_install KEY CASE_DIR — run install_appimage for KEY in a subshell under
# the script's real flags, against the fixture in CASE_DIR. Knobs, as env:
#   AI_HTTP        status the release lookup returns (default 200)
#   AI_VERIFY_RC   replace the verifier with one returning this; unset = the real one
appimg_install() {
    local key="$1" c="$2"
    (   set -euo pipefail
        local upper="${key^^}"
        DRY_RUN=0; APPS_DIR="$c/apps"; BIN_DIR="$c/bin"
        printf -v "${upper}_DIR" '%s' "$c/data"
        printf -v "${upper}_APPIMAGE" '%s' "$c/bin/app.AppImage"
        FAKE_CURL_LOG="$c/curl.log"
        github_api_raw() { cat "$c/release.json"; printf '\n%s' "${AI_HTTP:-200}"; }
        curl() { fake_curl "$@"; }
        refresh_desktop_db() { :; }
        if [[ -n "${AI_VERIFY_RC:-}" ]]; then appimage_verify() { return "$AI_VERIFY_RC"; }; fi
        install_appimage "$key"
    )
}

group "Prebuilt AppImages: install flow (all apps)"

# Every app must have a spec, a wrapper, a step in main() and a --only name.
for app in "${APPIMAGE_KEYS[@]}"; do
    ( appimage_load "$app" ) >/dev/null 2>&1 && pass "$app has an AppImage spec" || fail "$app has an AppImage spec"
    [[ "$(type -t "install_$app")" == function ]] && pass "install_$app exists" || fail "install_$app exists"
    grep -qE "wanted $app +&& +attempt install_$app" "$SCRIPT" && pass "$app runs from main()" || fail "$app runs from main()"
done

for app in "${APPIMAGE_KEYS[@]}"; do
    c="$tmp/ai-$app"; mkdir -p "$c"
    digest=""; case "$app" in gammagui|lorerim|wotlk) digest="$PAYLOAD_SHA" ;; esac
    appimg_json "$app" "$digest" > "$c/release.json"
    FAKE_BODY=( ["*"]="$PAYLOAD" )
    [[ "$app" == wotlk ]] && FAKE_BODY["/download/v1.0.0/$WOTLK_SUMS"]="$PAYLOAD_SHA  $WOTLK_ASSET"$'\n'
    # ProtonPlus's SHA256SUMS lists every asset; ours must be picked by name.
    [[ "$app" == protonplus ]] && FAKE_BODY["/download/v1.0.0/$PROTONPLUS_SUMS"]="$OTHER_SHA  ProtonPlus-1.0.0-anylinux-aarch64.AppImage"$'\n'"$PAYLOAD_SHA  ${AI_ASSET[protonplus]}"$'\n'
    # Vesktop runs the real electron-builder verifier, path: check included.
    [[ "$app" == vesktop ]] && FAKE_BODY["latest-linux.yml"]="path: ${AI_ASSET[vesktop]}"$'\n'"sha512: $PAYLOAD_SHA512_B64"$'\n'
    stub_verify=""; case "$app" in streamhub|musicai|kvistcode) stub_verify=0 ;; esac

    # 1. A fresh install ends with a runnable, stamped, launchable app.
    out="$(AI_VERIFY_RC="$stub_verify" appimg_install "$app" "$c" 2>&1)"; rc=$?
    check_eq "$app: fresh install succeeds" 0 "$rc"
    [[ -x "$c/bin/app.AppImage" ]] && pass "$app: AppImage is installed and executable" \
        || fail "$app: AppImage is installed and executable" "$out"
    check_eq "$app: version stamp records the tag" "v1.0.0" "$(cat "$c/data/.version" 2>/dev/null)"
    appimage_load "$app"
    [[ -f "$c/data/icon.$APP_ICON_EXT" ]] && pass "$app: icon is fetched" || fail "$app: icon is fetched"
    [[ -f "$c/apps/$APP_DESKTOP" ]] && pass "$app: launcher is written" || fail "$app: launcher is written"
    [[ ! -e "$c/bin/app.AppImage.partial" ]] && pass "$app: no .partial left behind" || fail "$app: no .partial left behind"
    # The pattern must pick the AppImage out of its .sig/.zsync/.deb neighbours.
    want_url="https://example.invalid/download/v1.0.0/${AI_ASSET[$app]}"
    if grep -qxF "$want_url" "$c/curl.log"; then pass "$app: downloads the AppImage, not a lookalike asset"
    else fail "$app: downloads the AppImage, not a lookalike asset" "asked for: $(tr '\n' ' ' < "$c/curl.log")"; fi

    # 2. Same tag again: nothing is downloaded, and it still exits 0.
    : > "$c/curl.log"
    out="$(AI_VERIFY_RC="$stub_verify" appimg_install "$app" "$c" 2>&1)"; rc=$?
    check_eq "$app: re-run at the same version succeeds" 0 "$rc"
    check_contains "$app: re-run says it is already installed" "already installed" "$out"
    if grep -qF "${AI_ASSET[$app]}" "$c/curl.log"; then fail "$app: re-run downloads nothing" "$(cat "$c/curl.log")"
    else pass "$app: re-run downloads nothing"; fi

    # 3. The stamp must not strand a deleted or stale launcher.
    rm -f "$c/apps/$APP_DESKTOP"
    out="$(AI_VERIFY_RC="$stub_verify" appimg_install "$app" "$c" 2>&1)"
    [[ -f "$c/apps/$APP_DESKTOP" ]] && pass "$app: a deleted launcher is recreated on re-run" \
        || fail "$app: a deleted launcher is recreated on re-run" "$out"
    sed -i 's/^StartupWMClass=.*/StartupWMClass=Stale.Class/' "$c/apps/$APP_DESKTOP"
    out="$(AI_VERIFY_RC="$stub_verify" appimg_install "$app" "$c" 2>&1)"
    grep -qxF "StartupWMClass=$APP_WMCLASS" "$c/apps/$APP_DESKTOP" \
        && pass "$app: a launcher with a stale window class is rewritten" \
        || fail "$app: a launcher with a stale window class is rewritten" "$out"

    # 4. A stray claiming our window class goes, on the already-installed path.
    printf '[Desktop Entry]\nName=Stray\nStartupWMClass=%s\n' "$APP_WMCLASS" > "$c/apps/stray.desktop"
    out="$(AI_VERIFY_RC="$stub_verify" appimg_install "$app" "$c" 2>&1)"
    [[ ! -e "$c/apps/stray.desktop" && -f "$c/apps/$APP_DESKTOP" ]] \
        && pass "$app: a competing launcher is pruned when already installed" \
        || fail "$app: a competing launcher is pruned when already installed" "$out"

    # 5. ...and on a fresh install.
    c2="$tmp/ai-$app-fresh"; mkdir -p "$c2/apps"; cp "$c/release.json" "$c2/release.json"
    printf '[Desktop Entry]\nName=Stray\nStartupWMClass=%s\n' "$APP_WMCLASS" > "$c2/apps/stray.desktop"
    out="$(AI_VERIFY_RC="$stub_verify" appimg_install "$app" "$c2" 2>&1)"
    [[ ! -e "$c2/apps/stray.desktop" ]] && pass "$app: a competing launcher is pruned on a fresh install" \
        || fail "$app: a competing launcher is pruned on a fresh install" "$out"

    # 6. An unverifiable download is refused: nothing executable, stamped or
    #    launchable is left, and the failure is stated.
    c3="$tmp/ai-$app-bad"; mkdir -p "$c3"
    bad_digest=""; [[ -n "$digest" ]] && bad_digest="$OTHER_SHA"
    appimg_json "$app" "$bad_digest" > "$c3/release.json"
    if [[ -n "$stub_verify" ]]; then bad_rc=1; else bad_rc=""; fi
    if [[ "$app" == wotlk ]]; then FAKE_BODY["/download/v1.0.0/$WOTLK_SUMS"]="$OTHER_SHA  $WOTLK_ASSET"$'\n'; fi
    if [[ "$app" == protonplus ]]; then FAKE_BODY["/download/v1.0.0/$PROTONPLUS_SUMS"]="$OTHER_SHA  ${AI_ASSET[protonplus]}"$'\n'; fi
    if [[ "$app" == vesktop ]]; then FAKE_BODY["latest-linux.yml"]="path: ${AI_ASSET[vesktop]}"$'\n'"sha512: AAAA"$'\n'; fi
    out="$(AI_VERIFY_RC="$bad_rc" appimg_install "$app" "$c3" 2>&1)"; rc=$?
    [[ $rc -ne 0 ]] && pass "$app: a failed verification aborts the install" \
        || fail "$app: a failed verification aborts the install" "exit 0: $out"
    check_contains "$app: the refusal is stated" "could not be verified" "$out"
    if [[ ! -e "$c3/bin/app.AppImage" && ! -e "$c3/bin/app.AppImage.partial" \
       && ! -e "$c3/data/.version" && ! -e "$c3/apps/$APP_DESKTOP" ]]; then
        pass "$app: a failed verification leaves nothing installed"
    else
        fail "$app: a failed verification leaves nothing installed" "$(find "$c3" -type f | tr '\n' ' ')"
    fi

    # 7. A release with the asset missing says so (set -e + pipefail must not
    #    swallow the message), and a 404 is only forgiven where it is meant to be.
    c4="$tmp/ai-$app-noasset"; mkdir -p "$c4"
    printf '{"tag_name":"v1.0.0","assets":[]}\n' > "$c4/release.json"
    out="$(appimg_install "$app" "$c4" 2>&1)"; rc=$?
    [[ $rc -ne 0 ]] && pass "$app: a release without the asset fails" || fail "$app: a release without the asset fails" "$out"
    check_contains "$app: the missing asset is named, not silently exited on" "AppImage asset in release v1.0.0" "$out"

    printf '{"message":"Not Found"}\n' > "$c4/release.json"
    out="$(AI_HTTP=404 appimg_install "$app" "$c4" 2>&1)"; rc=$?
    [[ $rc -ne 0 ]] && pass "$app: a 404 is fatal" || fail "$app: a 404 is fatal" "$out"
done

# A refused lookup (rate limit) is fatal and says why.
c="$tmp/ai-musicai-403"; mkdir -p "$c"
printf '{"message":"API rate limit exceeded"}\n' > "$c/release.json"
out="$(AI_HTTP=403 appimg_install musicai "$c" 2>&1)"; rc=$?
[[ $rc -ne 0 ]] && pass "a 403 is fatal" || fail "a 403 is fatal" "$out"
check_contains "a refused lookup is diagnosed, not just failed" "rate limit" "$out"

# --dry-run through the same path touches nothing and downloads nothing.
c="$tmp/ai-dry"; mkdir -p "$c"; appimg_json streamhub "" > "$c/release.json"
dry_out="$( set -euo pipefail
            DRY_RUN=1; APPS_DIR="$c/apps"; BIN_DIR="$c/bin"
            STREAMHUB_DIR="$c/data"; STREAMHUB_APPIMAGE="$c/bin/app.AppImage"
            github_api_raw() { cat "$c/release.json"; printf '\n200'; }
            curl() { touch "$c/UNEXPECTED_DOWNLOAD"; return 99; }
            install_appimage streamhub 2>&1 )"; rc=$?
check_eq "dry-run through install_appimage succeeds" 0 "$rc"
check_contains "dry-run shows the verification it would do" "[dry-run] verify sha512" "$dry_out"
check_eq "dry-run through install_appimage writes nothing" "" "$(find "$c" -type f ! -name release.json)"

group "Prebuilt AppImages: release parsing"

REL='{"tag_name":"v2.3.4","assets":[
 {"name":"A.AppImage.sig","browser_download_url":"https://h/download/v2.3.4/A_amd64.AppImage.sig","digest":"sha256:aaaa"},
 {"name":"A_amd64.AppImage","browser_download_url":"https://h/download/v2.3.4/A_amd64.AppImage","digest":"sha256:'"$PAYLOAD_SHA"'"},
 {"name":"SHA256SUMS","browser_download_url":"https://h/download/v2.3.4/SHA256SUMS"}]}'
check_eq "release_tag reads the tag" "v2.3.4" "$(release_tag "$REL")"
check_eq "release_asset_url skips the .sig for the AppImage" "https://h/download/v2.3.4/A_amd64.AppImage" \
    "$(release_asset_url "$REL" '_amd64\.AppImage')"
check_eq "release_asset_url finds the checksum file" "https://h/download/v2.3.4/SHA256SUMS" \
    "$(release_asset_url "$REL" '/download/[^"]*/SHA256SUMS')"
check_eq "release_asset_digest matches by asset name" "$PAYLOAD_SHA" "$(release_asset_digest "$REL" "A_amd64.AppImage")"
check_eq "release_asset_digest is empty for an asset with none" "" "$(release_asset_digest "$REL" "SHA256SUMS")"
check_eq "release_asset_digest is empty for an unknown asset" "" "$(release_asset_digest "$REL" "nope")"
# Under the script's real flags a no-match is an empty string, never an exit.
nomatch="$( set -euo pipefail; release_tag '{}'; release_asset_url '{}' 'x'; release_asset_digest 'not json' 'x'; echo reached )"
check_eq "a no-match in any parser does not abort under set -e -o pipefail" "reached" "$nomatch"

group "Prebuilt AppImages: verifiers"

vd="$tmp/verify"; mkdir -p "$vd"
printf '%s' "$PAYLOAD" > "$vd/app"
curl() { fake_curl "$@"; }

# minisign: a throwaway keypair stands in for the app's real one.
if have minisign; then
    minisign -G -W -f -p "$vd/k.pub" -s "$vd/k.sec" >/dev/null 2>&1
    minisign -G -W -f -p "$vd/o.pub" -s "$vd/o.sec" >/dev/null 2>&1
    minisign -S -s "$vd/k.sec" -m "$vd/app" -x "$vd/app.minisig" >/dev/null 2>&1
    kpub="$(sed -n 2p "$vd/k.pub")"; opub="$(sed -n 2p "$vd/o.pub")"
    FAKE_BODY=( [".sig"]="$(base64 -w0 "$vd/app.minisig")" )
    verify_minisign "$vd/app" https://h/app.AppImage "$kpub" >/dev/null 2>&1 \
        && pass "minisign: a correctly signed file verifies" || fail "minisign: a correctly signed file verifies"
    printf 'tampered' > "$vd/bad"
    verify_minisign "$vd/bad" https://h/app.AppImage "$kpub" >/dev/null 2>&1 \
        && fail "minisign: a tampered file is refused" || pass "minisign: a tampered file is refused"
    verify_minisign "$vd/app" https://h/app.AppImage "$opub" >/dev/null 2>&1 \
        && fail "minisign: a signature from another key is refused" || pass "minisign: a signature from another key is refused"
    FAKE_BODY=()
    verify_minisign "$vd/app" https://h/app.AppImage "$kpub" >/dev/null 2>&1 \
        && fail "minisign: an unfetchable signature is refused" || pass "minisign: an unfetchable signature is refused"
    FAKE_BODY=( [".sig"]="" )
    verify_minisign "$vd/app" https://h/app.AppImage "$kpub" >/dev/null 2>&1 \
        && fail "minisign: an empty signature is refused" || pass "minisign: an empty signature is refused"
    [[ ! -e "$vd/app.minisig" ]] && pass "minisign: the decoded signature is cleaned up" || fail "minisign: the decoded signature is cleaned up"
else
    printf '  %s·%s minisign not installed — skipping the signature fixtures\n' "$DIM" "$RESET"
fi

# The keys are compiled in, never fetched from the release they vouch for.
if awk '/^verify_minisign\(\)/,/^}/' "$SCRIPT" | grep -qi 'pubkey.*curl\|curl.*pubkey\|tauri.conf'; then
    fail "the minisign public key is embedded, not fetched at runtime"
else
    pass "the minisign public key is embedded, not fetched at runtime"
fi

# StreamHub: base64 sha512 from latest-linux.yml.
sh512="$(python -c 'import base64,hashlib,sys;print(base64.b64encode(hashlib.sha512(sys.argv[1].encode()).digest()).decode())' "$PAYLOAD")"
FAKE_BODY=( ["latest-linux.yml"]=$'version: 1\nsha512: '"$sh512"$'\n' )
verify_electron_sha512 "$vd/app" v1 owner/repo >/dev/null 2>&1 && pass "StreamHub: a matching sha512 verifies" || fail "StreamHub: a matching sha512 verifies"
FAKE_BODY=( ["latest-linux.yml"]=$'path: Other-1.AppImage\nsha512: '"$sh512"$'\n' )
verify_electron_sha512 "$vd/app" v1 owner/repo App-1.AppImage >/dev/null 2>&1 \
    && fail "electron: a yml describing another file is refused" || pass "electron: a yml describing another file is refused"
FAKE_BODY=( ["latest-linux.yml"]=$'path: App-1.AppImage\nsha512: '"$sh512"$'\n' )
verify_electron_sha512 "$vd/app" v1 owner/repo App-1.AppImage >/dev/null 2>&1 \
    && pass "electron: a yml describing the downloaded file verifies" || fail "electron: a yml describing the downloaded file verifies"
FAKE_BODY=( ["latest-linux.yml"]=$'sha512: AAAA\n' )
verify_electron_sha512 "$vd/app" v1 owner/repo >/dev/null 2>&1 && fail "StreamHub: a mismatched sha512 is refused" || pass "StreamHub: a mismatched sha512 is refused"
FAKE_BODY=( ["latest-linux.yml"]=$'version: 1\n' )
verify_electron_sha512 "$vd/app" v1 owner/repo >/dev/null 2>&1 && fail "StreamHub: a yml with no sha512 is refused" || pass "StreamHub: a yml with no sha512 is refused"
FAKE_BODY=()
verify_electron_sha512 "$vd/app" v1 owner/repo >/dev/null 2>&1 && fail "StreamHub: an unfetchable yml is refused" || pass "StreamHub: an unfetchable yml is refused"

# GAMMA GUI / LoreRim: the API digest.
verify_sha256_digest "$vd/app" "$PAYLOAD_SHA" >/dev/null 2>&1 && pass "sha256 digest: a match verifies" || fail "sha256 digest: a match verifies"
verify_sha256_digest "$vd/app" "$OTHER_SHA" >/dev/null 2>&1 && fail "sha256 digest: a mismatch is refused" || pass "sha256 digest: a mismatch is refused"
verify_sha256_digest "$vd/app" "" >/dev/null 2>&1 && fail "sha256 digest: no digest is refused" || pass "sha256 digest: no digest is refused"

# WotLK: SHA256SUMS, exercised for real against local files over file:// — the
# parsing rules below decide whether a bad download gets chmod'd.
unset -f curl
wkv="$tmp/wotlk-verify"; mkdir -p "$wkv"
printf 'the payload\n' > "$wkv/app.AppImage"
wk_real="$(sha256sum "$wkv/app.AppImage" | awk '{print $1}')"
wk_other="$(printf 'something else\n' | sha256sum | awk '{print $1}')"
wk_verify() { verify_sha256sums "$wkv/app.AppImage" "$1" "$2" "$WOTLK_ASSET" "$WOTLK_SUMS" >/dev/null 2>&1; }

printf '%s  %s\n' "$wk_real" "$WOTLK_ASSET" > "$wkv/good.sums"
wk_verify "file://$wkv/good.sums" "" && pass "a matching sha256 verifies" || fail "a matching sha256 verifies" "a good download was refused"

printf '%s  %s\n' "$wk_other" "$WOTLK_ASSET" > "$wkv/bad.sums"
wk_verify "file://$wkv/bad.sums" "" && fail "a mismatched sha256 is refused" "a corrupt download would be chmod'd and run" \
    || pass "a mismatched sha256 is refused"

# A second binary in the release must not stand in for ours: the line is picked
# by asset name, not by being first in the file.
{ printf '%s  SomeOtherThing.AppImage\n' "$wk_other"
  printf '%s  %s\n' "$wk_real" "$WOTLK_ASSET"; } > "$wkv/multi.sums"
wk_verify "file://$wkv/multi.sums" "" && pass "the sha256 is matched to our asset by name, not by position" \
    || fail "the sha256 is matched to our asset by name" "it read the first line instead of ours"

# No line for our asset at all is "couldn't check", which must fail closed.
printf '%s  SomeOtherThing.AppImage\n' "$wk_other" > "$wkv/absent.sums"
wk_verify "file://$wkv/absent.sums" "" && fail "a SHA256SUMS with no line for our asset is refused" "couldn't-check was treated as passed" \
    || pass "a SHA256SUMS with no line for our asset is refused"

wk_verify "" "$wk_real" && fail "a missing $WOTLK_SUMS asset is refused" "couldn't-check was treated as passed" \
    || pass "a missing $WOTLK_SUMS asset is refused"
wk_verify "file://$wkv/nope.sums" "" && fail "an unfetchable $WOTLK_SUMS is refused" "couldn't-check was treated as passed" \
    || pass "an unfetchable $WOTLK_SUMS is refused"

# SHA256SUMS says one thing, the releases API another — an asset nobody
# re-hashed. It fails rather than picking a winner.
wk_verify "file://$wkv/good.sums" "$wk_other" && fail "a SHA256SUMS/API digest disagreement is refused" "one record silently overrode the other" \
    || pass "a SHA256SUMS/API digest disagreement is refused"

# sha256sum's binary-mode marker ('*name') is still our asset's line.
printf '%s *%s\n' "$wk_real" "$WOTLK_ASSET" > "$wkv/binmode.sums"
wk_verify "file://$wkv/binmode.sums" "" && pass "a binary-mode ('*name') SHA256SUMS line is understood" \
    || fail "a binary-mode ('*name') SHA256SUMS line is understood" "a valid release would be refused"

group "Prebuilt AppImages: launchers"

lc="$tmp/launchers"; mkdir -p "$lc"
declare -A AI_EXPECT_WM=(
    [streamhub]="StreamHub"
    [gammagui]="StalkerGamma.Gui" [lorerim]="Lorerim.Gui" [wotlk]="WowWotlk.Gui" [musicai]="music-ai-player"
    [kvistcode]="kvistcode" [protonplus]="com.vysp3r.ProtonPlus"
)
for app in "${APPIMAGE_KEYS[@]}"; do
    upper="${app^^}"
    ( APPS_DIR="$lc"
      printf -v "${upper}_APPIMAGE" '%s' "/home/user/.local/bin/$app.AppImage"
      printf -v "${upper}_DIR" '%s' "/home/user/.local/share/$app"
      write_app_desktop "$app" )
    appimage_load "$app"
    f="$lc/$APP_DESKTOP"
    content="$(cat "$f" 2>/dev/null || true)"
    [[ -f "$f" ]] && pass "$app: .desktop file is written" || fail "$app: .desktop file is written"
    check_contains "$app: has [Desktop Entry] header" "[Desktop Entry]" "$content"
    check_contains "$app: Type=Application" "Type=Application" "$content"
    check_contains "$app: Exec points at the AppImage" "Exec=/home/user/.local/bin/$app.AppImage" "$content"
    check_contains "$app: Icon uses an absolute path" "Icon=/home/user/.local/share/$app/icon.$APP_ICON_EXT" "$content"
    # A drift here brings back the duplicate-taskbar-icon problem.
    check_contains "$app: StartupWMClass is the window's class" "StartupWMClass=${AI_EXPECT_WM[$app]}" "$content"
    if have desktop-file-validate; then
        if err="$(desktop-file-validate "$f" 2>&1)"; then pass "$app: passes desktop-file-validate"
        else fail "$app: passes desktop-file-validate" "$err"; fi
    fi
    # The name pinned in taskbar.txt has to be the name actually written, or the
    # taskbar step skips the tile with a warning.
    if [[ "$app" == protonplus ]]; then
        : # a tool opened now and then, deliberately not pinned
    elif grep -qxF "$APP_DESKTOP" <(read_list "$REPO_ROOT/packages/taskbar.txt"); then
        pass "$app: taskbar.txt pins the launcher that gets written"
    else
        fail "$app: taskbar.txt pins the launcher that gets written" "$APP_DESKTOP is not pinned"
    fi
done
# LoreRim registers the jackify: scheme (Nexus download links); dropping it
# silently breaks click-to-download. WotLK registers none, so a %u would be noise.
check_contains "lorerim: registers the jackify: scheme handler" "MimeType=x-scheme-handler/jackify;" "$(cat "$lc/com.lorerim.autoinstall.desktop")"
check_contains "lorerim: Exec takes the URL argument (%u)" "%u" "$(cat "$lc/com.lorerim.autoinstall.desktop")"
if grep -q '%u\|MimeType' "$lc/com.wowwotlk.autoinstall.desktop"; then
    fail "wotlk: Exec takes no URL argument" "a scheme handler was added for an app that registers none"
else
    pass "wotlk: Exec takes no URL argument (this app registers no scheme)"
fi
# musicai's file NAME is part of the contract: on Wayland the compositor matches
# the window to a .desktop named for its app-id (the Tauri crate name).
[[ -f "$lc/music-ai-player.desktop" ]] && pass "musicai: named for the Wayland app-id" || fail "musicai: named for the Wayland app-id"

# Each app installs before the config step pins the taskbar, or the pin is
# skipped with a warning for a launcher that doesn't exist yet.
cfg_line="$(grep -n -m1 'wanted config' "$SCRIPT" | cut -d: -f1)"
for app in "${APPIMAGE_KEYS[@]}"; do
    l="$(grep -n -m1 "wanted $app " "$SCRIPT" | cut -d: -f1)"
    if [[ -n "$l" && -n "$cfg_line" && "$l" -lt "$cfg_line" ]]; then pass "$app installs before the config step"
    else fail "$app installs before the config step" "$app=$l config=$cfg_line"; fi
done

# --only musicai is accepted on a box without it. Run against a HOME that has an
# applications dir but none of our launchers: under the tester's real HOME this
# would pass or fail on whether they happen to have the app already.
ma_home="$tmp/musicai-home"; mkdir -p "$ma_home/.local/share/applications"
printf '[Desktop Entry]\nName=Unrelated\nExec=/usr/bin/true\n' > "$ma_home/.local/share/applications/unrelated.desktop"
out="$(HOME="$ma_home" GH_TOKEN="$(github_token)" bash "$SCRIPT" --only musicai --dry-run 2>&1)"; rc=$?
check_eq "--only musicai is accepted on a box without it installed" "0" "$rc"
check_contains "the dry run reaches the end of the step" "stamp version" "$out"

# The post-install hint fires only when the importer's tools are missing.
out="$( have() { return 1; }; warn() { echo "WARN: $*"; }; musicai_post_install )"
check_contains "musicai warns when yt-dlp/ffmpeg are missing" "yt-dlp and/or ffmpeg" "$out"
out="$( have() { return 0; }; warn() { echo "WARN: $*"; }; musicai_post_install )"
check_eq "musicai stays quiet when they are present" "" "$out"

if grep -q '^Actions=' "$lc/music-ai-player.desktop"; then fail "apps without an action get no Actions= line"
else pass "apps without an action get no Actions= line"; fi

# Kvistcode: named for its Wayland app-id like musicai — the binary name, not
# the leftover bundle id dev.armada.app — and the New Agent action has to be
# declared AND defined, or desktop menus drop it.
[[ -f "$lc/kvistcode.desktop" ]] && pass "kvistcode: named for the Wayland app-id" || fail "kvistcode: named for the Wayland app-id"
kd="$(cat "$lc/kvistcode.desktop" 2>/dev/null || true)"
check_contains "kvistcode: declares the New Agent action" "Actions=NewAgent;" "$kd"
check_contains "kvistcode: defines the New Agent action" "[Desktop Action NewAgent]" "$kd"
check_contains "kvistcode: New Agent runs the AppImage with --new-agent" "Exec=/home/user/.local/bin/kvistcode.AppImage --new-agent" "$kd"
if grep -q 'dev.armada.app' "$lc/kvistcode.desktop"; then fail "kvistcode: desktop does not use the bundle id"
else pass "kvistcode: desktop does not use the bundle id"; fi

kr="$tmp/kvistcode-link"; mkdir -p "$kr/bin"
( BIN_DIR="$kr/bin"; KVISTCODE_APPIMAGE="$kr/bin/Kvistcode.AppImage"; kvistcode_post_install ) >/dev/null 2>&1
check_eq "kvistcode: post-install links kvistcode onto PATH" "$kr/bin/Kvistcode.AppImage" "$(readlink "$kr/bin/kvistcode" 2>/dev/null)"
ln -sfn "$kr/elsewhere/Kvistcode.AppImage" "$kr/bin/kvistcode"
( BIN_DIR="$kr/bin"; KVISTCODE_APPIMAGE="$kr/bin/Kvistcode.AppImage"; kvistcode_post_install ) >/dev/null 2>&1
check_eq "kvistcode: a stale symlink is repointed at this install" "$kr/bin/Kvistcode.AppImage" "$(readlink "$kr/bin/kvistcode" 2>/dev/null)"
rm -f "$kr/bin/kvistcode"; printf 'mine\n' > "$kr/bin/kvistcode"
out="$( BIN_DIR="$kr/bin"; KVISTCODE_APPIMAGE="$kr/bin/Kvistcode.AppImage"; warn() { echo "WARN: $*"; }; kvistcode_post_install )"
check_eq "kvistcode: a real file named kvistcode is left alone" "mine" "$(cat "$kr/bin/kvistcode")"
check_contains "kvistcode: and it says so" "isn't a symlink" "$out"

# Armada was Kvistcode's old name. Its leftovers go once Kvistcode is there, and
# only those: the app data dir (dev.armada.app) and a real `armada` file stay.
ra="$tmp/retire-armada"
retire_setup() {
    rm -rf "$ra"; mkdir -p "$ra/bin" "$ra/apps" "$ra/share/armada" "$ra/share/dev.armada.app"
    printf 'x' > "$ra/bin/Armada.AppImage"
    ln -s "$ra/bin/Armada.AppImage" "$ra/bin/armada"
    printf 'x' > "$ra/apps/armada.desktop"
    printf 'x' > "$ra/share/armada/icon.png"; printf 'v1\n' > "$ra/share/armada/.version"
}
retire_run() {
    ( BIN_DIR="$ra/bin"; APPS_DIR="$ra/apps"; DRY_RUN=0
      ARMADA_DIR="$ra/share/armada"; ARMADA_APPIMAGE="$ra/bin/Armada.AppImage"
      KVISTCODE_APPIMAGE="$ra/bin/Kvistcode.AppImage"
      refresh_desktop_db() { :; }; report() { :; }; ok() { :; }
      retire_armada ) >/dev/null 2>&1
}
retire_setup; retire_run
[[ -e "$ra/bin/Armada.AppImage" ]] && pass "armada: kept while Kvistcode isn't installed" \
    || fail "armada: kept while Kvistcode isn't installed" "it was removed with no replacement"
printf 'x' > "$ra/bin/Kvistcode.AppImage"; retire_run
if [[ ! -e "$ra/bin/Armada.AppImage" && ! -L "$ra/bin/armada" && ! -e "$ra/apps/armada.desktop" && ! -e "$ra/share/armada" ]]; then
    pass "armada: removed once Kvistcode is installed"
else fail "armada: removed once Kvistcode is installed"; fi
[[ -d "$ra/share/dev.armada.app" && -f "$ra/bin/Kvistcode.AppImage" ]] \
    && pass "armada: app data and Kvistcode are untouched" || fail "armada: app data and Kvistcode are untouched"
retire_setup; printf 'x' > "$ra/bin/Kvistcode.AppImage"; rm "$ra/bin/armada"; printf 'mine\n' > "$ra/bin/armada"; retire_run
check_eq "armada: a real file named armada is left alone" "mine" "$(cat "$ra/bin/armada" 2>/dev/null)"

group "Prebuilt AppImages: live releases"

# Only the contract with the real GitHub releases, which nothing local can prove:
# the asset is still published under the name the patterns expect, the checksum
# or signature material exists, and the verify path accepts the real binary.
live_release() { # repo -> body on 200, nothing otherwise
    local r; r="$(github_api_raw "https://api.github.com/repos/$1/releases/latest" 2>/dev/null)"
    [[ "${r##*$'\n'}" == 200 ]] && printf '%s' "${r%$'\n'*}"
}
for app in "${APPIMAGE_KEYS[@]}"; do
    appimage_load "$app"
    rel="$(live_release "$APP_REPO")"
    if [[ -z "$rel" ]]; then
        printf '  %s·%s %s: no published release (or rate-limited) — skipping live checks\n' "$DIM" "$RESET" "$app"
        continue
    fi
    tag="$(release_tag "$rel")"; url="$(release_asset_url "$rel" "$APP_ASSET_RE")"
    [[ -n "$APP_ASSET" ]] || APP_ASSET="${url##*/}"   # versioned assets, as the installer does
    [[ "$tag" =~ ^v[0-9]+\.[0-9]+ ]] && pass "$app: tag parses as a version ($tag)" || fail "$app: tag parses as a version" "$tag"
    check_contains "$app: asset URL is a GitHub download URL" "github.com" "$url"
    case "$url" in *.sig|*.zsync|*.deb) fail "$app: asset URL is the AppImage itself" "$url" ;; *) pass "$app: asset URL is the AppImage itself" ;; esac
    matches="$(printf '%s' "$rel" | grep -o "https://[^\"]*$APP_ASSET_RE\"" | wc -l)"
    check_eq "$app: exactly one asset URL matches the pattern" "1" "$matches"
    code="$(curl -sIL -o /dev/null -w '%{http_code}' "$url" 2>/dev/null)"
    check_eq "$app: asset URL is reachable (HTTP 200)" "200" "$code"
    code="$(curl -sIL -o /dev/null -w '%{http_code}' "$APP_ICON_URL" 2>/dev/null)"
    check_eq "$app: icon URL is reachable (HTTP 200)" "200" "$code"

    case "$APP_VERIFY:$app" in
    sums:protonplus) : ;;   # versioned upstream asset, and the API reports no digest for it
    sha256:*|sums:*)
        # The unversioned name is load-bearing: a versioned one breaks the grep
        # and every re-run's update path.
        [[ "${url##*/}" =~ -[0-9]+\.[0-9] ]] && fail "$app: asset name carries no version" "$url" || pass "$app: asset name carries no version"
        d="$(release_asset_digest "$rel" "$APP_ASSET")"
        [[ "$d" =~ ^[0-9a-f]{64}$ ]] && pass "$app: releases API carries a sha256 digest" || fail "$app: releases API carries a sha256 digest" "got: ${d:-nothing}"
        ;;
    esac
    if [[ "$APP_VERIFY" == sums ]]; then
        check_contains "$app: release publishes $WOTLK_SUMS" "/$WOTLK_SUMS" "$(release_asset_url "$rel" "/download/[^\"]*/$APP_SUMS")"
    fi
    if [[ "$APP_VERIFY" == minisign ]]; then
        # The key compiled in here must be the one the app ships in its Tauri
        # config (base64 of the whole minisign key file), or every download fails.
        branch=main; case "$app" in musicai) branch="$MUSICAI_BRANCH" ;; esac
        tauri_dir=src-tauri
        case "$app" in
            kvistcode) tauri_dir="$KVISTCODE_TAURI_DIR" ;;
        esac
        conf="$(curl -fsSL "https://raw.githubusercontent.com/$APP_REPO/$branch/$tauri_dir/tauri.conf.json" 2>/dev/null || true)"
        ckey="$(printf '%s' "$conf" | grep -m1 '"pubkey"' | cut -d'"' -f4 | base64 -d 2>/dev/null | tail -1 || true)"
        if [[ -n "$ckey" ]]; then check_eq "$app: embedded pubkey matches the app's tauri.conf.json" "$ckey" "$APP_PUBKEY"
        else printf '  %s·%s %s: couldn'\''t read tauri.conf.json — skipping the pubkey cross-check\n' "$DIM" "$RESET" "$app"; fi
    fi

    # The real binary must pass the installer's own verification — a failure
    # means a bad release or a broken verify path, and either refuses every install.
    case "$app" in
    streamhub) : ;;   # fetched on a real run; not downloaded here
    *)
        dl="$(mktemp -d)"
        if curl -fsSL "$url" -o "$dl/app.AppImage" 2>/dev/null; then
            sums_url=""; [[ "$APP_VERIFY" == sums ]] && sums_url="$(release_asset_url "$rel" "/download/[^\"]*/$APP_SUMS")"
            if appimage_verify "$dl/app.AppImage" "$tag" "$url" "$(release_asset_digest "$rel" "$APP_ASSET")" "$sums_url" >/dev/null 2>&1; then
                pass "$app: the real release verifies through the installer's own check"
            else
                fail "$app: the real release verifies through the installer's own check" "the published binary does not match its published checksum/signature"
            fi
        else
            printf '  %s·%s %s: couldn'\''t download the release — skipping the live verify\n' "$DIM" "$RESET" "$app"
        fi
        rm -rf "$dl"
        ;;
    esac
done

# StreamHub publishes a base64 sha512 (88 characters) in latest-linux.yml.
sh_rel="$(live_release "$STREAMHUB_REPO")"
if [[ -n "$sh_rel" ]]; then
    sha="$(curl -fsSL "https://github.com/$STREAMHUB_REPO/releases/download/$(release_tag "$sh_rel")/latest-linux.yml" 2>/dev/null | grep -m1 '^sha512:' | awk '{print $2}')"
    [[ ${#sha} -eq 88 ]] && pass "streamhub: release publishes a base64 sha512 we can check against" \
        || fail "streamhub: release publishes a base64 sha512" "got ${#sha} chars: ${sha:0:20}..."
fi

# ── poe2-pricer ───────────────────────────────────────────────────────────────
# A tarball with a .sha256 beside it rather than an AppImage, so it has its own
# installer. Pushed through the real install_poe2pricer under the script's real
# flags, against a real tarball whose "binary" logs how it is called.
group "poe2-pricer"

PP_VER="1.0.0"
PP_ASSET="poe2-pricer-$PP_VER-x86_64-linux.tar.gz"

# pp_fixture DIR [SUMS_SHA] [API_DIGEST] [NO_SUMS] — builds DIR/$PP_ASSET and
# DIR/release.json. The .sha256 line and the API digest default to the real hash.
pp_fixture() {
    local d="$1" root="$1/src/poe2-pricer-$PP_VER-x86_64-linux"
    mkdir -p "$root"
    cat > "$root/poe2-pricer" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "$HOME/poe2-calls.log"
printf '%s\n' "$XDG_CURRENT_DESKTOP" >> "$HOME/poe2-desktop.log"
[ -n "$XDG_CURRENT_DESKTOP" ] || { echo "poe2-pricer: setup does not recognise this desktop"; exit 1; }
if [ "$1" = setup ]; then
    mkdir -p "$HOME/.config/hypr" "$HOME/.local/share/applications"
    [ "$XDG_CURRENT_DESKTOP" != Hyprland ] || : > "$HOME/.config/hypr/poe2-pricer.lua"
    : > "$HOME/.local/share/applications/poe2-pricer.desktop"
fi
SH
    chmod +x "$root/poe2-pricer"
    printf 'unit\n' > "$root/poe2-pricer.service"
    tar -czf "$d/$PP_ASSET" -C "$d/src" "poe2-pricer-$PP_VER-x86_64-linux"
    local sha; sha="$(sha256sum "$d/$PP_ASSET" | awk '{print $1}')"
    printf '%s  %s\n' "${2:-$sha}" "$PP_ASSET" > "$d/sums"
    python - "$d/release.json" "$PP_ASSET" "${3:-$sha}" "${4:-}" <<'PY'
import json, sys
out, asset, digest, no_sums = sys.argv[1:5]
# Decoys first, so a pattern that grabs the first near-match shows.
names = ['PKGBUILD', 'poe2-pricer-1.0.0-aarch64-linux.tar.gz', asset + '.sha256', asset]
if no_sums:
    names.remove(asset + '.sha256')
def entry(n):
    e = {'name': n, 'browser_download_url': 'https://example.invalid/download/v1.0.0/' + n}
    if n == asset:
        e['digest'] = 'sha256:' + digest
    return e
json.dump({'tag_name': 'v1.0.0', 'assets': [entry(n) for n in names]}, open(out, 'w'), indent=2)
PY
}

# pp_install DIR — run install_poe2pricer against the fixture in DIR, with HOME
# at DIR/home. Knobs, as env: PP_DESKTOP (default omarchy).
pp_install() {
    local c="$1"
    (   set -euo pipefail
        HOME="$c/home"; DRY_RUN=0; DESKTOP="${PP_DESKTOP:-omarchy}"
        XDG_CURRENT_DESKTOP="${PP_SESSION:-}"      # empty: an SSH or TTY run
        BIN_DIR="$HOME/.local/bin"; APPS_DIR="$HOME/.local/share/applications"
        POE2PRICER_BIN="$BIN_DIR/poe2-pricer"
        POE2PRICER_DIR="$HOME/.local/share/poe2-pricer"
        POE2PRICER_UNIT="$HOME/.config/systemd/user/poe2-pricer.service"
        github_api_raw() { cat "$c/release.json"; printf '\n200'; }
        curl() {
            local a out="" url=""
            while [[ $# -gt 0 ]]; do case "$1" in -o) out="$2"; shift 2 ;; -*) shift ;; *) url="$1"; shift ;; esac; done
            printf '%s\n' "$url" >> "$c/curl.log"
            case "$url" in
                */download/v1.0.0/"$PP_ASSET")        cp "$c/$PP_ASSET" "$out" ;;
                */download/v1.0.0/"$PP_ASSET".sha256) [[ -n "$out" ]] && cp "$c/sums" "$out" || cat "$c/sums" ;;
                *) return 22 ;;
            esac
        }
        pacman() { return 0; }
        systemctl() { printf '%s\n' "$*" >> "$c/systemctl.log"; }
        refresh_desktop_db() { return 0; }
        install_poe2pricer
    )
}

pp="$tmp/pp-fresh"; mkdir -p "$pp/home"; pp_fixture "$pp"
out="$(pp_install "$pp" 2>&1)"; rc=$?
check_eq "fresh install exits 0" "0" "$rc"
[[ -x "$pp/home/.local/bin/poe2-pricer" ]] && pass "the binary lands in ~/.local/bin, executable" || fail "the binary lands in ~/.local/bin, executable" "$out"
check_eq "the version is stamped" "v1.0.0" "$(cat "$pp/home/.local/share/poe2-pricer/.version" 2>/dev/null)"
if grep -q 'aarch64' "$pp/curl.log"; then fail "downloads the x86_64 tarball, not a near-match" "$(cat "$pp/curl.log")"; else pass "downloads the x86_64 tarball, not a near-match"; fi
[[ ! -e "$pp/home/.config/systemd/user/poe2-pricer.service" ]] && pass "no systemd unit is installed" || fail "no systemd unit is installed"
[[ ! -s "$pp/systemctl.log" ]] && pass "systemctl is not touched on a fresh install" || fail "systemctl is not touched on a fresh install" "$(cat "$pp/systemctl.log")"
check_eq "setup runs once" "setup" "$(cat "$pp/home/poe2-calls.log" 2>/dev/null)"
[[ -z "$(find "$pp/home/.local/share/poe2-pricer" -name '.download.*')" ]] && pass "no download leftovers" || fail "no download leftovers"

: > "$pp/curl.log"
out="$(pp_install "$pp" 2>&1)"; rc=$?
check_eq "a re-run exits 0" "0" "$rc"
check_contains "a re-run says it's already installed" "already installed" "$out"
if grep -q "$PP_ASSET" "$pp/curl.log"; then fail "a re-run downloads nothing"; else pass "a re-run downloads nothing"; fi
check_eq "a re-run doesn't run setup (and reload Hyprland) again" "setup" "$(cat "$pp/home/poe2-calls.log")"

# A deleted snippet or launcher entry is repaired on a re-run, without a new download.
rm -f "$pp/home/.config/hypr/poe2-pricer.lua"
pp_install "$pp" >/dev/null 2>&1
check_eq "a re-run puts back missing Hyprland binds" "2" "$(grep -c '^setup$' "$pp/home/poe2-calls.log")"
rm -f "$pp/home/.local/share/applications/poe2-pricer.desktop"
pp_install "$pp" >/dev/null 2>&1
check_eq "a re-run puts back a missing launcher entry" "3" "$(grep -c '^setup$' "$pp/home/poe2-calls.log")"

# An update re-runs setup for any new binds or launcher changes.
printf 'v0.9.0\n' > "$pp/home/.local/share/poe2-pricer/.version"
pp_install "$pp" >/dev/null 2>&1
check_eq "an update runs setup again" "4" "$(grep -c '^setup$' "$pp/home/poe2-calls.log")"

# An old systemd unit written by an earlier arch-setup run is disabled and removed;
# a hand-written unit is left alone.
mkdir -p "$pp/home/.config/systemd/user"
printf '# Written by arch-setup (install.sh). Rewritten on every run; edit there.\n[Unit]\n' \
    > "$pp/home/.config/systemd/user/poe2-pricer.service"
: > "$pp/systemctl.log"
pp_install "$pp" >/dev/null 2>&1
[[ ! -e "$pp/home/.config/systemd/user/poe2-pricer.service" ]] \
    && pass "retires the old arch-setup systemd unit" \
    || fail "retires the old arch-setup systemd unit"
check_contains "disables and stops the retired unit" "--user disable --now poe2-pricer.service" "$(cat "$pp/systemctl.log")"
check_contains "reloads systemd after removing the unit" "--user daemon-reload" "$(cat "$pp/systemctl.log")"

printf '# my custom unit\n[Unit]\n' > "$pp/home/.config/systemd/user/poe2-pricer.service"
: > "$pp/systemctl.log"
pp_install "$pp" >/dev/null 2>&1
[[ -f "$pp/home/.config/systemd/user/poe2-pricer.service" ]] \
    && pass "leaves a hand-written systemd unit alone" \
    || fail "leaves a hand-written systemd unit alone"
[[ ! -s "$pp/systemctl.log" ]] \
    && pass "doesn't touch systemctl for a hand-written unit" \
    || fail "doesn't touch systemctl for a hand-written unit" "$(cat "$pp/systemctl.log")"

# Every verification failure refuses the install and leaves nothing behind.
pp_refused() { # desc, fixture args...
    local desc="$1"; shift
    local c="$tmp/pp-bad-$RANDOM"; mkdir -p "$c/home"; pp_fixture "$c" "$@"
    local o; o="$(pp_install "$c" 2>&1)"; local r=$?
    if [[ $r -ne 0 && ! -e "$c/home/.local/bin/poe2-pricer" && ! -e "$c/home/.local/bin/poe2-pricer.partial" ]]; then pass "$desc"; else fail "$desc" "rc=$r: $o"; fi
}
pp_refused "a .sha256 that doesn't match refuses the install" "$OTHER_SHA"
pp_refused "an API digest that disagrees refuses the install" "" "$OTHER_SHA"
pp_refused "a release without the .sha256 refuses the install" "" "" nosums

pp="$tmp/pp-kde"; mkdir -p "$pp/home"; pp_fixture "$pp"
out="$(PP_DESKTOP=kde pp_install "$pp" 2>&1)"; rc=$?
check_eq "KDE: exits 0" "0" "$rc"
[[ -x "$pp/home/.local/bin/poe2-pricer" ]] && pass "KDE: the binary is installed" || fail "KDE: the binary is installed" "$out"
check_eq "KDE: setup is told the desktop when the session doesn't say" "KDE" "$(cat "$pp/home/poe2-desktop.log")"
PP_DESKTOP=kde pp_install "$pp" >/dev/null 2>&1
check_eq "KDE: a re-run doesn't wait for Hyprland binds that never come" "setup" "$(cat "$pp/home/poe2-calls.log")"
pp="$tmp/pp-sess"; mkdir -p "$pp/home"; pp_fixture "$pp"
PP_DESKTOP=other PP_SESSION=sway pp_install "$pp" >/dev/null 2>&1
check_eq "a session that names itself is passed through" "sway" "$(cat "$pp/home/poe2-desktop.log")"

out="$(HOME="$tmp/pp-only" GH_TOKEN="$(github_token)" bash "$SCRIPT" --only poe2pricer --desktop omarchy --dry-run 2>&1)"; rc=$?
check_eq "--only poe2pricer is a valid step" "0" "$rc"
check_contains "--only poe2pricer --dry-run would run setup" "poe2-pricer setup" "$out"
[[ ! -e "$tmp/pp-only" ]] && pass "--only poe2pricer --dry-run writes nothing" || fail "--only poe2pricer --dry-run writes nothing" "$(find "$tmp/pp-only")"

check_contains "gtk4-layer-shell is installed on every desktop" "gtk4-layer-shell" "$(read_list "$REPO_ROOT/packages/pacman.txt")"

# The contract with the real release: one asset matches, its .sha256 exists,
# and the published tarball passes the installer's own check.
pp_rel="$(live_release "$POE2PRICER_REPO")"
if [[ -z "$pp_rel" ]]; then
    printf '  %s·%s poe2-pricer: no published release (or rate-limited) — skipping live checks\n' "$DIM" "$RESET"
else
    matches="$(printf '%s' "$pp_rel" | grep -o "https://[^\"]*$POE2PRICER_ASSET_RE\"" | wc -l)"
    check_eq "poe2-pricer: exactly one live asset matches the pattern" "1" "$matches"
    url="$(release_asset_url "$pp_rel" "$POE2PRICER_ASSET_RE")"; asset="${url##*/}"
    sums_url="$(release_asset_url "$pp_rel" "/download/[^\"]*/${asset//./\\.}\\.sha256")"
    check_contains "poe2-pricer: the release publishes $asset.sha256" "$asset.sha256" "$sums_url"
    dl="$(mktemp -d)"
    if curl -fsSL "$url" -o "$dl/$asset" 2>/dev/null; then
        verify_sha256sums "$dl/$asset" "$sums_url" "$(release_asset_digest "$pp_rel" "$asset")" "$asset" "$asset.sha256" >/dev/null 2>&1 \
            && pass "poe2-pricer: the real release verifies through the installer's own check" \
            || fail "poe2-pricer: the real release verifies through the installer's own check"
        tar -tzf "$dl/$asset" 2>/dev/null | grep -qx "${asset%.tar.gz}/poe2-pricer" \
            && pass "poe2-pricer: the tarball has the binary where the installer looks" \
            || fail "poe2-pricer: the tarball has the binary where the installer looks"
    else
        printf '  %s·%s poe2-pricer: couldn'\''t download the release — skipping the live verify\n' "$DIM" "$RESET"
    fi
    rm -rf "$dl"
fi

# ── the Omarchy step ──────────────────────────────────────────────────────────
group "Omarchy desktop step"

# Same gate, same reason as the KDE-only steps: this one writes omarchy-shell's
# config and clones its plugins, none of which exist anywhere else.
if awk '/^configure_omarchy\(\)/,/^}/' "$SCRIPT" | grep -q '\[\[ "\$DESKTOP" != omarchy \]\]'; then
    pass "configure_omarchy returns early off Omarchy"
else
    fail "configure_omarchy returns early off Omarchy" "it would write shell.json on KDE"
fi

# `wanted omarchy && configure_omarchy` puts this after the final && in main(),
# where a non-zero return is NOT exempt from set -e — the footgun this suite
# already guards install_packages and configure_system against.
for d in kde omarchy other; do
    om_home="$tmp/omhome-$d"; mkdir -p "$om_home"
    if ( set -e
         HOME="$om_home" DESKTOP="$d" DRY_RUN=1
         wanted omarchy && configure_omarchy ) >/dev/null 2>&1; then
        pass "configure_omarchy returns 0 on $d"
    else
        fail "configure_omarchy returns 0 on $d" \
             "set -e would kill the run just before the summary"
    fi
done

om_gate="$tmp/omgate"; mkdir -p "$om_gate/.config"
( HOME="$om_gate" DESKTOP=kde DRY_RUN=0 configure_omarchy ) >/dev/null 2>&1
if [[ -e "$om_gate/.config/omarchy" || -e "$om_gate/.config/hypr" ]]; then
    fail "no Omarchy config is written on KDE" "the step wrote to a Plasma box's HOME"
else
    pass "no Omarchy config is written on KDE"
fi

out="$( HOME="$om_gate" DESKTOP=kde DRY_RUN=1 configure_omarchy 2>&1 )"
check_contains "the Omarchy step says why it skipped" "not Omarchy" "$out"

# ── shell.toml: the shell's own text size ─────────────────────────────────────
#
# This file is a hand-editable override that the user may already have other
# sections in, so the upsert has to be surgical — the whole reason it mirrors
# omarchy-display-text-size's awk instead of rewriting the file.
sf_home="$tmp/sfhome"; mkdir -p "$sf_home/.config/omarchy"
printf '[bar]\nsize-horizontal = 30\n\n[font]\nbase-size = 12\nbody = 13\n' \
    > "$sf_home/.config/omarchy/shell.toml"
( HOME="$sf_home" DESKTOP=omarchy DRY_RUN=0 OMARCHY_SHELL_FONT_PX=16 omarchy_shell_font ) >/dev/null 2>&1
sf="$(cat "$sf_home/.config/omarchy/shell.toml" 2>/dev/null || true)"

check_contains "base-size is updated in place"     "base-size = 16"    "$sf"
check_contains "other [font] keys are left alone"  "body = 13"         "$sf"
check_contains "other sections are left alone"     "size-horizontal = 30" "$sf"
check_eq "base-size is written exactly once" "1" "$(grep -c 'base-size' <<<"$sf")"

# ...and the file gets created when the machine has none.
sf2_home="$tmp/sfhome2"; mkdir -p "$sf2_home"
( HOME="$sf2_home" DESKTOP=omarchy DRY_RUN=0 OMARCHY_SHELL_FONT_PX=16 omarchy_shell_font ) >/dev/null 2>&1
sf2="$(cat "$sf2_home/.config/omarchy/shell.toml" 2>/dev/null || true)"
check_contains "a missing shell.toml is created with [font]" "[font]" "$sf2"
check_contains "a missing shell.toml gets the size"          "base-size = 16" "$sf2"

# A dry run must not create it at all.
sf3_home="$tmp/sfhome3"; mkdir -p "$sf3_home"
( HOME="$sf3_home" DESKTOP=omarchy DRY_RUN=1 OMARCHY_SHELL_FONT_PX=16 omarchy_shell_font ) >/dev/null 2>&1
if [[ -e "$sf3_home/.config/omarchy/shell.toml" ]]; then
    fail "a dry run writes no shell.toml" "the file was created anyway"
else
    pass "a dry run writes no shell.toml"
fi

# ── shell.json: the bar layout ────────────────────────────────────────────────
#
# Edited, never overwritten: dragging a widget along the bar writes this same
# file, and a setup script that clobbers it would undo that on every run.
bj_home="$tmp/bjhome"
bj_user="${USER:-$(id -un)}"
mkdir -p "$bj_home/.config/omarchy/plugins/$bj_user.bar" \
         "$bj_home/.config/omarchy/plugins/crmne.hyprmoncfg"
# The island clone an earlier run selected, with its monitor list: the layout
# step has to put both back to stock.
bj_repo="$tmp/bjrepo"; mkdir -p "$bj_repo"
cat > "$bj_home/.config/omarchy/shell.json" <<'JSON'
{
  "version": 1,
  "bar": {
    "id": "BJ_USER.bar",
    "monitors": ["DP-1"],
    "position": "top",
    "layout": {
      "left": [ { "id": "omarchy.menu" } ],
      "center": [ { "id": "omarchy.clock", "format": "dddd HH:mm" } ],
      "right": [ { "id": "omarchy.tray" }, { "id": "omarchy.power" } ]
    }
  }
}
JSON
sed -i "s/BJ_USER/$bj_user/" "$bj_home/.config/omarchy/shell.json"
( HOME="$bj_home"; DESKTOP=omarchy; DRY_RUN=0
  OMARCHY_CLOCK_FORMAT="ddd d MMM h:mm AP"; OMARCHY_CLOCK_FORMAT_VERTICAL="h"
  OMARCHY_BAR_RIGHT_EXTRA=(omarchy.dropbox crmne.hyprmoncfg acme.not-installed)
  REPO_DIR="$bj_repo" omarchy_bar_layout ) >/dev/null 2>&1

bj_read() { python -c "
import json,sys
d=json.load(open('$bj_home/.config/omarchy/shell.json'))
r=[e['id'] for e in d['bar']['layout']['right']]
c=[e for e in d['bar']['layout']['center'] if e['id']=='omarchy.clock']
print(d['bar'].get('id',''))
print(','.join(r))
print(c[0]['format'] if c else '')
" 2>/dev/null; }

check_eq "the island clone's bar.id is dropped (stock bar)" "" "$(bj_read | sed -n 1p)"
check_eq "the stock tray stays, and extras follow it" \
         "omarchy.tray,omarchy.dropbox,crmne.hyprmoncfg,omarchy.power" "$(bj_read | sed -n 2p)"
check_eq "the clock format is applied" "ddd d MMM h:mm AP" "$(bj_read | sed -n 3p)"
# (acme.not-installed is in the extras list too: a third-party widget whose
# plugin never landed must not be written into the bar as a dangling id.)

if grep -q '"monitors"' "$bj_home/.config/omarchy/shell.json"; then
    fail "the clone's monitor list is removed" "only the retired clone read it"
else
    pass "the clone's monitor list is removed"
fi

# Widgets the user has since moved must not be re-added, and a second run must
# not stack a second copy of the extras next to the tray.
bj_once="$(cat "$bj_home/.config/omarchy/shell.json")"
( HOME="$bj_home"; DESKTOP=omarchy; DRY_RUN=0
  OMARCHY_CLOCK_FORMAT="ddd d MMM h:mm AP"; OMARCHY_CLOCK_FORMAT_VERTICAL="h"
  OMARCHY_BAR_RIGHT_EXTRA=(omarchy.dropbox crmne.hyprmoncfg acme.not-installed)
  REPO_DIR="$bj_repo" omarchy_bar_layout ) >/dev/null 2>&1
check_eq "a second run changes nothing" "$bj_once" "$(cat "$bj_home/.config/omarchy/shell.json")"

# A layout left over from when the tray was cloned must come back to the stock
# widget. The clone no longer carries a patch, so leaving the id in place would
# keep a frozen copy of an old tray on the bar.
python - "$bj_home/.config/omarchy/shell.json" "$bj_user.tray" <<'PY'
import json, sys
p, clone = sys.argv[1], sys.argv[2]
d = json.load(open(p))
for entry in d["bar"]["layout"]["right"]:
    if entry.get("id") == "omarchy.tray":
        entry["id"] = clone
        break
json.dump(d, open(p, "w"), indent=2, sort_keys=True)
open(p, "a").write("\n")
PY
( HOME="$bj_home"; DESKTOP=omarchy; DRY_RUN=0
  OMARCHY_CLOCK_FORMAT="ddd d MMM h:mm AP"; OMARCHY_CLOCK_FORMAT_VERTICAL="h"
  OMARCHY_BAR_RIGHT_EXTRA=(omarchy.dropbox crmne.hyprmoncfg acme.not-installed)
  REPO_DIR="$bj_repo" omarchy_bar_layout ) >/dev/null 2>&1
check_eq "a leftover tray clone id is put back on the stock tray" \
         "omarchy.tray,omarchy.dropbox,crmne.hyprmoncfg,omarchy.power" "$(bj_read | sed -n 2p)"

# A custom bar id that isn't the island clone is the user's and stays.
bj2_home="$tmp/bjhome2"; mkdir -p "$bj2_home/.config/omarchy"
cp "$bj_home/.config/omarchy/shell.json" "$bj2_home/.config/omarchy/shell.json"
python - "$bj2_home/.config/omarchy/shell.json" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d["bar"]["id"]="acme.bar"
json.dump(d,open(p,"w"),indent=2,sort_keys=True)
PY
( HOME="$bj2_home"; DESKTOP=omarchy; DRY_RUN=0
  OMARCHY_CLOCK_FORMAT="x"; OMARCHY_CLOCK_FORMAT_VERTICAL="x"
  OMARCHY_BAR_RIGHT_EXTRA=()
  REPO_DIR="$bj_repo" omarchy_bar_layout ) >/dev/null 2>&1
if grep -q '"id": "acme.bar"' "$bj2_home/.config/omarchy/shell.json"; then
    pass "a user's own custom bar id is left alone"
else
    fail "a user's own custom bar id is left alone" "$(cat "$bj2_home/.config/omarchy/shell.json")"
fi

# The old clone is removed once the layout no longer selects it, and kept while
# it still does (removing a selected bar would leave the shell without it).
rb_bin="$tmp/rbbin"; rb_log="$tmp/rb.log"; mkdir -p "$rb_bin"
printf '#!/bin/sh\necho "$*" >> %q\n' "$rb_log" > "$rb_bin/omarchy"; chmod +x "$rb_bin/omarchy"
: > "$rb_log"
( HOME="$bj_home"; PATH="$rb_bin:$PATH"; DRY_RUN=0; omarchy_retire_bar_clone ) >/dev/null 2>&1
check_eq "the unselected island clone is removed" "plugin remove $bj_user.bar --yes" "$(cat "$rb_log")"
rb_home="$tmp/rbhome"; mkdir -p "$rb_home/.config/omarchy/plugins/$bj_user.bar"
printf '{"bar":{"id":"%s.bar"}}\n' "$bj_user" > "$rb_home/.config/omarchy/shell.json"
: > "$rb_log"
( HOME="$rb_home"; PATH="$rb_bin:$PATH"; DRY_RUN=0; omarchy_retire_bar_clone ) >/dev/null 2>&1
check_eq "a clone shell.json still selects is kept" "" "$(cat "$rb_log")"

# A plugin installed by hand from its README usually has an origin without the
# .git suffix. That is still the same plugin, and `omarchy plugin add` on it
# would fail with "already installed" and a warning on every run.
pg_home="$tmp/pghome"; pg_bin="$tmp/pgbin"; pg_log="$tmp/pg.log"
mkdir -p "$pg_home/.config/omarchy/plugins" "$pg_bin"
git init -q "$pg_home/.config/omarchy/plugins/acme.widget"
git -C "$pg_home/.config/omarchy/plugins/acme.widget" remote add origin https://example.com/acme/widget/
printf '#!/bin/sh\necho "$*" >> %q\n' "$pg_log" > "$pg_bin/omarchy"
chmod +x "$pg_bin/omarchy"
: > "$pg_log"
( HOME="$pg_home"; PATH="$pg_bin:$PATH"; DRY_RUN=0
  OMARCHY_PLUGINS_GIT=(https://example.com/acme/widget.git https://example.com/acme/other.git)
  omarchy_plugins ) >/dev/null 2>&1
if grep -q 'acme/widget' "$pg_log"; then
    fail "a plugin cloned without the .git suffix counts as installed" "$(cat "$pg_log")"
else
    pass "a plugin cloned without the .git suffix counts as installed"
fi
if grep -q '^plugin add https://example.com/acme/other.git --yes$' "$pg_log"; then
    pass "a missing plugin is added without --enable (the layout step places it)"
else
    fail "a missing plugin is added without --enable (the layout step places it)" "$(cat "$pg_log")"
fi
# With no shell running the CLI clones the plugin, then exits 1. It is installed.
cat > "$pg_bin/omarchy" <<'SH'
#!/bin/sh
[ "$3" = https://example.com/acme/other.git ] || exit 1
git init -q "$HOME/.config/omarchy/plugins/acme.other"
git -C "$HOME/.config/omarchy/plugins/acme.other" remote add origin "$3"
exit 1
SH
out="$( HOME="$pg_home"; PATH="$pg_bin:$PATH"; DRY_RUN=0
  OMARCHY_PLUGINS_GIT=(https://example.com/acme/other.git https://example.com/acme/broken.git)
  omarchy_plugins 2>&1 )"
check_contains "a plugin that landed counts, whatever the CLI's exit status" "installed other" "$out"
check_contains "a plugin that didn't land is still a warning" "couldn't install the shell plugin from https://example.com/acme/broken.git" "$out"

# ── retired QML patches ───────────────────────────────────────────────────────
# Omarchy 4.6 gives a replacement bar's widgets no first-party services (the
# agents panel loses local models), so the island clone and its patch are gone.
for f in bar-islands.patch tray-collapse.patch; do
    if [[ -f "$REPO_ROOT/omarchy/patches/$f" ]]; then
        fail "$f stays retired" "the stock bar is used now"
    else
        pass "$f stays retired"
    fi
done

# The background named in install.sh has to be one of the files this repo
# actually carries, or the step warns and leaves the stock wallpaper up. Either
# of the two places it can be carried counts, the same two omarchy_background
# looks in: loose under omarchy/backgrounds/<theme>/, or inside a vendored
# theme's own backgrounds/, which is where a self-contained theme keeps them.
if [[ -z "$OMARCHY_BACKGROUND" ]]; then
    pass "no background pinned — nothing to vendor"
elif [[ -f "$REPO_ROOT/omarchy/backgrounds/$OMARCHY_THEME/$OMARCHY_BACKGROUND" \
     || -f "$REPO_ROOT/omarchy/themes/$OMARCHY_THEME/backgrounds/$OMARCHY_BACKGROUND" ]]; then
    pass "the pinned background is vendored for the $OMARCHY_THEME theme"
else
    fail "the pinned background is vendored for the $OMARCHY_THEME theme" \
         "OMARCHY_BACKGROUND is in neither omarchy/backgrounds/$OMARCHY_THEME/ nor omarchy/themes/$OMARCHY_THEME/backgrounds/"
fi

# Hyprland rules live in a file this repo owns, loaded by one dofile line, so
# the user's own hyprland.lua is never rewritten. Both halves have to be there.
if [[ -f "$REPO_ROOT/omarchy/hypr/personal.lua" ]]; then
    pass "the Hyprland rules file is vendored"
else
    fail "the Hyprland rules file is vendored" "the dofile line would point at nothing"
fi
if awk '/^omarchy_hypr\(\)/,/^}/' "$SCRIPT" | grep -q 'grep -qF .hypr/arch-setup.lua'; then
    pass "the dofile line is only appended when it isn't already there"
else
    fail "the dofile line is only appended when it isn't already there" \
         "every run would add another copy to hyprland.lua"
fi

# Omarchy's input.lua documents accel_profile inside a comment. A search that
# matches that comment never appends the real setting, so the pointer stays
# adaptive. Only an uncommented assignment counts.
accel_home="$tmp/accelhome"
mkdir -p "$accel_home/.config/hypr"
cat > "$accel_home/.config/hypr/input.lua" <<'EOF'
-- Keep only your personal input overrides here.
-- hl.config({
--   input = {
--     accel_profile = "flat",
--   },
-- })
EOF
( HOME="$accel_home" DRY_RUN=0 HYPRLAND_INSTANCE_SIGNATURE= REPO_DIR="$REPO_ROOT" omarchy_hypr ) >/dev/null 2>&1
accel_lines="$(grep -cE '^[[:space:]]*accel_profile[[:space:]]*=' "$accel_home/.config/hypr/input.lua" || true)"
check_eq "a commented accel_profile does not count as set" "1" "$accel_lines"
( HOME="$accel_home" DRY_RUN=0 HYPRLAND_INSTANCE_SIGNATURE= REPO_DIR="$REPO_ROOT" omarchy_hypr ) >/dev/null 2>&1
accel_lines="$(grep -cE '^[[:space:]]*accel_profile[[:space:]]*=' "$accel_home/.config/hypr/input.lua" || true)"
check_eq "a second run does not append accel_profile again" "1" "$accel_lines"

# A new machine can have ~/.config/hypr before input.lua has been copied.
# The flat profile still has to be written, once.
fresh_home="$tmp/freshaccel"
mkdir -p "$fresh_home/.config/hypr"
( HOME="$fresh_home" DRY_RUN=0 HYPRLAND_INSTANCE_SIGNATURE= REPO_DIR="$REPO_ROOT" omarchy_hypr ) >/dev/null 2>&1
fresh_lines="$(grep -cE '^[[:space:]]*accel_profile[[:space:]]*=' "$fresh_home/.config/hypr/input.lua" || true)"
check_eq "a new machine with no input.lua still gets flat accel" "1" "$fresh_lines"
( HOME="$fresh_home" DRY_RUN=0 HYPRLAND_INSTANCE_SIGNATURE= REPO_DIR="$REPO_ROOT" omarchy_hypr ) >/dev/null 2>&1
fresh_lines="$(grep -cE '^[[:space:]]*accel_profile[[:space:]]*=' "$fresh_home/.config/hypr/input.lua" || true)"
check_eq "a second run on a new machine does not append accel_profile again" "1" "$fresh_lines"
dry_home="$tmp/dryaccel"
mkdir -p "$dry_home/.config/hypr"
( HOME="$dry_home" DRY_RUN=1 HYPRLAND_INSTANCE_SIGNATURE= REPO_DIR="$REPO_ROOT" omarchy_hypr ) >/dev/null 2>&1
if [[ -e "$dry_home/.config/hypr/input.lua" ]]; then
    fail "a dry run does not create input.lua" "the file was written"
else
    pass "a dry run does not create input.lua"
fi

# ── mise's banner ─────────────────────────────────────────────────────────────
#
# The setting has to land INSIDE an existing [settings] table: TOML rejects the
# same table twice, and a config mise refuses to parse is worse than the banner.
if have mise; then
    mq_home="$tmp/mqhome"; mkdir -p "$mq_home/.config/mise"
    printf '[tools]\ngh = "latest"\n\n[settings]\nidiomatic_version_file_enable_tools = []\n' \
        > "$mq_home/.config/mise/config.toml"
    ( HOME="$mq_home"; DRY_RUN=0; omarchy_mise_quiet ) >/dev/null 2>&1
    mq="$(cat "$mq_home/.config/mise/config.toml" 2>/dev/null || true)"

    check_contains "quiet lands in the existing [settings]" "quiet = true" "$mq"
    check_eq "no second [settings] table is written" "1" "$(grep -c '^\[settings\]' <<<"$mq")"
    check_contains "the settings already there survive" "idiomatic_version_file_enable_tools" "$mq"

    mq_once="$mq"
    ( HOME="$mq_home"; DRY_RUN=0; omarchy_mise_quiet ) >/dev/null 2>&1
    check_eq "a second run adds nothing" "$mq_once" "$(cat "$mq_home/.config/mise/config.toml")"

    mq2_home="$tmp/mqhome2"; mkdir -p "$mq2_home/.config/mise"
    printf '[tools]\ngh = "latest"\n' > "$mq2_home/.config/mise/config.toml"
    ( HOME="$mq2_home"; DRY_RUN=0; omarchy_mise_quiet ) >/dev/null 2>&1
    mq2="$(cat "$mq2_home/.config/mise/config.toml" 2>/dev/null || true)"
    check_contains "[settings] is appended when the config has none" "[settings]" "$mq2"
    check_contains "...with the quiet setting in it" "quiet = true" "$mq2"
    check_contains "the tools section is left alone" 'gh = "latest"' "$mq2"
else
    printf '  %s·%s mise not installed — skipping the banner setting\n' "$DIM" "$RESET"
fi

# ── vendored themes ───────────────────────────────────────────────────────────
#
# The theme is applied by name in the very next step, so if these files don't
# land first, `omarchy theme set nebula` has nothing to set and the run ends on
# a warning about a theme that is sitting right there in the repo.
tf_home="$tmp/tfhome"; mkdir -p "$tf_home"
( HOME="$tf_home" DESKTOP=omarchy DRY_RUN=0 omarchy_theme_files ) >/dev/null 2>&1

for f in colors.toml hyprland.lua backgrounds/nebula.jpg; do
    if [[ -f "$tf_home/.config/omarchy/themes/nebula/$f" ]]; then
        pass "the vendored nebula theme installs $f"
    else
        fail "the vendored nebula theme installs $f" "not in ~/.config/omarchy/themes/nebula/"
    fi
done

# The rounding is the whole point of the theme carrying its own hyprland.lua —
# a colors.toml alone gets a generated one with borders and nothing else.
check_contains "the theme sets a corner radius" "rounding = 14" \
    "$(cat "$tf_home/.config/omarchy/themes/nebula/hyprland.lua" 2>/dev/null)"

# Re-running must be quiet, or every run reports files it didn't really install.
out="$( HOME="$tf_home" DESKTOP=omarchy DRY_RUN=0 omarchy_theme_files 2>&1 )"
check_contains "a second run copies nothing" "already installed" "$out"

# Nothing of the user's own is thrown away — a preview or an extra wallpaper
# dropped into the theme by hand is theirs.
printf 'mine\n' > "$tf_home/.config/omarchy/themes/nebula/preview.png"
( HOME="$tf_home" DESKTOP=omarchy DRY_RUN=0 omarchy_theme_files ) >/dev/null 2>&1
if [[ -f "$tf_home/.config/omarchy/themes/nebula/preview.png" ]]; then
    pass "files the repo doesn't carry are left alone"
else
    fail "files the repo doesn't carry are left alone" "the step deleted preview.png"
fi

tf2_home="$tmp/tfhome2"; mkdir -p "$tf2_home"
( HOME="$tf2_home" DESKTOP=omarchy DRY_RUN=1 omarchy_theme_files ) >/dev/null 2>&1
if [[ -e "$tf2_home/.config/omarchy/themes" ]]; then
    fail "a dry run installs no theme" "the files were copied anyway"
else
    pass "a dry run installs no theme"
fi

# The wallpaper lives in the theme's own backgrounds/, not in
# omarchy/backgrounds/<theme>/, so the selection half of omarchy_background has
# to keep going after finding nothing vendored under that name.
bg_home="$tmp/bghome"; mkdir -p "$bg_home"
( HOME="$bg_home" DESKTOP=omarchy DRY_RUN=0 omarchy_theme_files ) >/dev/null 2>&1
out="$( HOME="$bg_home" DESKTOP=omarchy DRY_RUN=1 \
        OMARCHY_THEME=nebula OMARCHY_BACKGROUND=nebula.jpg omarchy_background 2>&1 )"
check_contains "the background is selected from the theme's own folder" \
    "themes/nebula/backgrounds/nebula.jpg" "$out"

# Applying a theme symlinks the current background out of the copy under
# ~/.local/state, never out of the folder the file was installed to, so a path
# comparison alone always says "not set yet" and re-sets the wallpaper on every
# single run.
mkdir -p "$bg_home/.local/state/omarchy/current/theme/backgrounds"
cp "$bg_home/.config/omarchy/themes/nebula/backgrounds/nebula.jpg" \
   "$bg_home/.local/state/omarchy/current/theme/backgrounds/nebula.jpg"
ln -sfn "$bg_home/.local/state/omarchy/current/theme/backgrounds/nebula.jpg" \
        "$bg_home/.local/state/omarchy/current/background"
out="$( HOME="$bg_home" DESKTOP=omarchy DRY_RUN=1 \
        OMARCHY_THEME=nebula OMARCHY_BACKGROUND=nebula.jpg omarchy_background 2>&1 )"
check_contains "the wallpaper isn't re-set when it's already up" \
    "background already nebula.jpg" "$out"

# ── foot alpha ────────────────────────────────────────────────────────────────
#
# foot.ini is a file worth hand-editing, and the section alpha belongs in is the
# same one the theme fills with colours through an include at the top of [main].
# So the upsert has to be surgical in three different starting shapes.
fa_write() { mkdir -p "$1/.config/foot"; cat > "$1/.config/foot/foot.ini"; }
fa_read()  { cat "$1/.config/foot/foot.ini" 2>/dev/null; }
# ${3-0.85} rather than ${3:-0.85}: an empty third argument is the "no alpha
# pinned" case and has to reach the function as an empty string, not be
# swallowed by the default.
fa_run()   { ( HOME="$1" DESKTOP=omarchy DRY_RUN="${2:-0}" FOOT_ALPHA="${3-0.85}" \
               omarchy_terminal_alpha ) 2>&1; }

# 1. No [colors-dark] at all — the section is appended.
fa1="$tmp/fa1"; fa_write "$fa1" <<'INI'
[main]
include=~/.local/state/omarchy/current/theme/foot.ini
font=JetBrainsMono Nerd Font:size=11

[cursor]
style=block
INI
fa_run "$fa1" >/dev/null
fa="$(fa_read "$fa1")"
check_contains "a missing [colors-dark] is appended" "[colors-dark]" "$fa"
check_contains "...with the alpha in it"             "alpha=0.85"    "$fa"
check_contains "the include is left alone"           "include=~/.local/state" "$fa"
check_contains "other sections survive"              "style=block"   "$fa"

# The section must land after the include, or the theme's own [colors-dark]
# overrides it and the terminal stays opaque.
inc_line="$(grep -n 'include=' <<<"$fa" | cut -d: -f1)"
sec_line="$(grep -n '^\[colors-dark\]' <<<"$fa" | cut -d: -f1)"
if [[ -n "$inc_line" && -n "$sec_line" && $sec_line -gt $inc_line ]]; then
    pass "the alpha section is written after the include"
else
    fail "the alpha section is written after the include" \
         "include at $inc_line, [colors-dark] at $sec_line — the theme would win"
fi

# 2. [colors-dark] exists with a different alpha — replaced in place, once.
fa2="$tmp/fa2"; fa_write "$fa2" <<'INI'
[main]
font=JetBrainsMono Nerd Font:size=11

[colors-dark]
alpha=0.95
background=0a1621

[cursor]
style=block
INI
fa_run "$fa2" >/dev/null
fa="$(fa_read "$fa2")"
check_contains "an existing alpha is updated"   "alpha=0.85"      "$fa"
check_eq "the alpha is written exactly once" "1" "$(grep -c '^alpha=' <<<"$fa")"
check_contains "sibling keys are left alone"    "background=0a1621" "$fa"
check_contains "later sections are left alone"  "style=block"     "$fa"

# 3. [colors-dark] exists with no alpha — inserted into that section, not a new one.
fa3="$tmp/fa3"; fa_write "$fa3" <<'INI'
[colors-dark]
background=0a1621

[cursor]
style=block
INI
fa_run "$fa3" >/dev/null
fa="$(fa_read "$fa3")"
check_eq "no second [colors-dark] is written" "1" "$(grep -c '^\[colors-dark\]' <<<"$fa")"
check_contains "the alpha joins the existing section" "alpha=0.85" "$fa"
if [[ "$(grep -n 'alpha=0.85' <<<"$fa" | cut -d: -f1)" -lt "$(grep -n '^\[cursor\]' <<<"$fa" | cut -d: -f1)" ]]; then
    pass "the alpha lands inside [colors-dark], not after it"
else
    fail "the alpha lands inside [colors-dark], not after it" "it fell into [cursor]"
fi

# Re-running is quiet, and a dry run writes nothing.
check_contains "a second run reports no change" "already 0.85" "$(fa_run "$fa2")"

fa4="$tmp/fa4"; fa_write "$fa4" <<'INI'
[main]
font=JetBrainsMono Nerd Font:size=11
INI
before_fa="$(fa_read "$fa4")"
fa_run "$fa4" 1 >/dev/null
check_eq "a dry run changes no foot.ini" "$before_fa" "$(fa_read "$fa4")"

# An empty FOOT_ALPHA means "leave whatever is there", not "write nothing".
check_contains "an unset alpha is left alone" "left alone" "$(fa_run "$fa4" 0 "")"

# ── blur ──────────────────────────────────────────────────────────────────────
#
# The transparency above is only readable because the wallpaper behind it is
# blurred, and Omarchy ships blur off. The two are set in different files, so
# nothing but this check ties them together.
if grep -q "FOOT_ALPHA=" "$SCRIPT" && [[ -n "$FOOT_ALPHA" ]]; then
    if grep -qE '^\s*enabled = true' "$REPO_ROOT/omarchy/hypr/personal.lua" \
       && grep -q 'blur' "$REPO_ROOT/omarchy/hypr/personal.lua"; then
        pass "a transparent terminal comes with blur enabled"
    else
        fail "a transparent terminal comes with blur enabled" \
             "FOOT_ALPHA is set but personal.lua never turns blur on"
    fi
fi

out="$(HOME="$tmp/omonly" bash "$SCRIPT" --only omarchy --dry-run 2>&1)"; rc=$?
check_eq "--only omarchy is a valid step" "0" "$rc"
check_contains "--only omarchy runs the Omarchy step" "Omarchy desktop" "$out"

# ── --dry-run is genuinely inert ──────────────────────────────────────────────
group "--dry-run changes nothing"

fake_home="$tmp/home"
mkdir -p "$fake_home"
before="$(find "$fake_home" | sort)"

# Hand the child a token explicitly. It runs under a fake HOME, so `gh` can't
# find its config and the run would fall back to the 60/hour unauthenticated
# budget — making this assertion about dry-run inertness fail for an unrelated
# reason whenever that budget happens to be spent.
#
# Resolve it BEFORE the command rather than as an assignment prefix: earlier
# prefixes are visible to later expansions, so `HOME=... GH_TOKEN="$(github_token)"`
# would look the token up under the fake HOME and find nothing.
gh_tok="$(github_token)"
out="$(HOME="$fake_home" GH_TOKEN="$gh_tok" \
       bash "$SCRIPT" --dry-run 2>&1)"; rc=$?
after="$(find "$fake_home" | sort)"

check_eq "--dry-run exits 0" "0" "$rc"
check_eq "--dry-run creates no files in HOME" "$before" "$after"
check_contains "--dry-run announces itself" "DRY RUN" "$out"
check_contains "--dry-run would upgrade and install in one transaction" "[dry-run] sudo pacman -Syu --needed" "$out"
check_contains "--dry-run never invokes sudo" "no sudo needed" "$out"

# A dry run must not leave a half-downloaded AppImage anywhere.
if [[ -e "$fake_home/.local/bin/StreamHub.AppImage" \
   || -e "$fake_home/.local/bin/StalkerGammaGui.AppImage" || -e "$fake_home/.local/bin/LorerimAutoinstall.AppImage" \
   || -e "$fake_home/.local/bin/WowWotlkAutoinstall.AppImage" ]]; then
    fail "--dry-run downloads no AppImage"
else
    pass "--dry-run downloads no AppImage"
fi

# ── regression cases from the script review ──────────────────────────────────
group "Review regressions"

# Dropbox is Omarchy's own service. With the old Flatpak still on disk it is
# skipped, since two clients would sync one folder, and in a dry run the
# installer is only shown.
db_home="$tmp/dbhome"; mkdir -p "$db_home/.local/share/flatpak/app/com.dropbox.Client"
out="$( HOME="$db_home"; DRY_RUN=1; FLATPAK_SYSTEM_DIR="$tmp/no-such-dir"
        omarchy-install-service-dropbox() { echo UNEXPECTED_INSTALL; }
        omarchy_dropbox 2>&1 )"
check_contains "Dropbox waits while the Flatpak version is installed" "flatpak uninstall com.dropbox.Client" "$out"
if [[ "$out" == *UNEXPECTED_INSTALL* ]]; then
    fail "the Flatpak Dropbox blocks Omarchy's installer" "$out"
else
    pass "the Flatpak Dropbox blocks Omarchy's installer"
fi
out="$( HOME="$tmp/dbhome-empty"; DRY_RUN=1; FLATPAK_SYSTEM_DIR="$tmp/no-such-dir"
        pacman() { return 1; }
        have() { [[ "$1" == omarchy-install-service-dropbox ]] || command -v "$1" >/dev/null 2>&1; }
        omarchy_dropbox 2>&1 )"
check_contains "Dropbox uses Omarchy's own installer" "omarchy-install-service-dropbox" "$out"

# A matching version stamp selects the repair branch, not the download branch.
# Test every AppImage caller with both their launcher and icon absent.
repair_json="$tmp/repair-release.json"
python - "$repair_json" <<'PY'
import json, sys
names = ['Vesktop-1.AppImage', 'StreamHub.AppImage',
         'StalkerGammaGui-x86_64.AppImage', 'LorerimAutoinstall-x86_64.AppImage',
         'WowWotlkAutoinstall-x86_64.AppImage', 'Music.AI.Player_1_amd64.AppImage',
         'Kvistcode_1_amd64.AppImage', 'ProtonPlus-1-anylinux-x86_64.AppImage',
         'SHA256SUMS']
with open(sys.argv[1], 'w') as f:
    json.dump({'tag_name': 'v1', 'assets': [
        {'name': n, 'browser_download_url': 'https://example.invalid/download/v1/' + n}
        for n in names]}, f, indent=2)
PY
for app in vesktop streamhub gammagui lorerim wotlk musicai kvistcode protonplus; do
    repair_case="$tmp/repair-$app"
    mkdir -p "$repair_case/data"
    touch "$repair_case/app.AppImage"
    printf 'v1\n' > "$repair_case/data/.version"
    before="$(find "$repair_case" -type f -exec sha256sum {} + | sort)"
    out="$( set -euo pipefail
            DRY_RUN=1; APPS_DIR="$repair_case/apps"
            prefix="${app^^}"
            printf -v "${prefix}_DIR" '%s' "$repair_case/data"
            printf -v "${prefix}_APPIMAGE" '%s' "$repair_case/app.AppImage"
            github_api() { cat "$repair_json"; }
            github_api_raw() { cat "$repair_json"; printf '\n200'; }
            curl() { touch "$repair_case/UNEXPECTED_DOWNLOAD"; return 99; }
            refresh_desktop_db() { touch "$repair_case/UNEXPECTED_REFRESH"; }
            "install_$app" 2>&1 )"; rc=$?
    check_eq "$app repair dry-run succeeds" 0 "$rc"
    check_contains "$app dry-run reaches launcher repair" "Launcher would be recreated" "$out"
    check_eq "$app repair dry-run changes no files" "$before" \
        "$(find "$repair_case" -type f -exec sha256sum {} + | sort)"
    [[ ! -d "$repair_case/apps" ]] && pass "$app repair dry-run creates no launcher directory" \
        || fail "$app repair dry-run creates no launcher directory"
done

# Real repair must still write the launcher and icon; stub only the network
# transfer and the system desktop index, keeping all writes in the fixture.
repair_live="$tmp/repair-live"
mkdir -p "$repair_live"
( DRY_RUN=0; APPS_DIR="$repair_live/apps"
  STREAMHUB_DIR="$repair_live/data"; STREAMHUB_APPIMAGE="$repair_live/app.AppImage"
  curl() { printf 'icon' > "$3"; }
  refresh_desktop_db() { touch "$repair_live/refreshed"; }
  repair_app_launcher streamhub
) >/dev/null 2>&1
if [[ -f "$repair_live/apps/com.streamhub.app.desktop" && -f "$repair_live/data/icon.png" \
   && -f "$repair_live/refreshed" ]]; then
    pass "real launcher repair still writes files and refreshes the index"
else
    fail "real launcher repair still writes files and refreshes the index"
fi

if printf '%s\n' "${real[@]}" | grep -qx smbclient; then
    pass "the package list includes the share-discovery dependency"
else
    fail "the package list includes the share-discovery dependency"
fi
out="$( have() { return 1; }
        sudo() { echo UNEXPECTED_SUDO; return 99; }
        smb_ask 2>&1 )"; rc=$?
check_eq "missing smbclient reports failure" 1 "$rc"
check_contains "missing smbclient is diagnosed before prompting" "smbclient is not installed" "$out"
if [[ "$out" == *UNEXPECTED_SUDO* || "$out" == *'Server (name or address)'* ]]; then
    fail "missing smbclient neither prompts nor writes credentials" "$out"
else
    pass "missing smbclient neither prompts nor writes credentials"
fi

# NAS rendering tests exercise exact fstab matching, option preservation,
# bookmark URI handling, atomic writes, ownership and dry-run behavior.
if python -B "$TESTS_DIR/test_nas_mounts.py" > "$tmp/nas-python.log" 2>&1; then
    pass "NAS configuration unit tests (11 cases)"
else
    fail "NAS configuration unit tests" "$(cat "$tmp/nas-python.log")"
fi

# Execute the installer orchestration with only privilege/systemd calls mocked.
# Redirect its fstab path to a fixture; no real mount or daemon is touched.
nas_case="$tmp/nas-integration"
mkdir -p "$nas_case/home/.config/gtk-3.0"
printf '# unrelated\nUUID=root / ext4 defaults 0 1\n' > "$nas_case/fstab"
printf 'root-only-placeholder\n' > "$nas_case/creds"
chmod 600 "$nas_case/creds"
printf 'file://%s/mnt/More%%20Storage My custom NAS label\n' "$nas_case" \
    > "$nas_case/home/.config/gtk-3.0/bookmarks"
{
    printf 'SMB_HOST=nas\nSMB_USER=example\nSMB_SHARES=(\n'
    printf '  %q\n' "Storage:$nas_case/mnt/Storage" "More Storage:$nas_case/mnt/More Storage"
    printf ')\n'
} > "$nas_case/smb.conf"
nas_run_fixture() (
    HOME="$nas_case/home"
    SMB_CONFIG="$nas_case/smb.conf"; SMB_CREDS="$nas_case/creds"
    DRY_RUN="$1"
    have() { [[ "$1" == mount.cifs ]] || command -v "$1" >/dev/null 2>&1; }
    python() {
        local script="$1" mode="$2"; shift 2
        if [[ "$mode" == fstab ]]; then
            shift
            command python "$script" "$mode" "$nas_case/fstab" "$@"
        else
            command python "$script" "$mode" "$@"
        fi
    }
    sudo() {
        printf '%s\n' "$*" >> "$nas_case/commands"
        case "$1" in
            python) shift; python "$@" ;;
            mkdir) shift; command mkdir "$@" ;;
            systemctl) return 0 ;;
            *) echo "UNEXPECTED privileged command: $*"; return 99 ;;
        esac
    }
    configure_network_shares
)
creds_before="$(sha256sum "$nas_case/creds")"
nas_run_fixture 0 > "$tmp/nas-integration.log" 2>&1; rc=$?
check_eq "NAS installer configures a fresh fixture" 0 "$rc"
check_eq "NAS setup preserves credentials content" "$creds_before" "$(sha256sum "$nas_case/creds")"
check_eq "NAS setup preserves credentials permissions" 600 "$(stat -c %a "$nas_case/creds")"
expected_unit="$(systemd-escape --path --suffix=automount -- "$nas_case/mnt/More Storage")"
check_contains "NAS starts the escaped automount unit" "systemctl start $expected_unit" "$(cat "$nas_case/commands")"
python - "$nas_case" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1]); commands = (p / 'commands').read_text().splitlines()
reload = commands.index('systemctl daemon-reload')
starts = [i for i, line in enumerate(commands) if line.startswith('systemctl start ')]
assert len(starts) == 2 and all(i > reload for i in starts)
assert not any(line.startswith(('mount ', 'umount ', 'systemctl restart ')) for line in commands)
fstab = (p / 'fstab').read_text()
assert fstab.count('x-systemd.automount') == 2
assert fstab.count('x-gvfs-hide') == 2
assert 'x-gvfs-show' not in fstab
assert fstab.startswith('# unrelated\nUUID=root / ext4 defaults 0 1\n')
bookmarks = (p / 'home/.config/gtk-3.0/bookmarks').read_text()
assert bookmarks.count('My custom NAS label') == 1
assert bookmarks.count('More%20Storage') == 1
assert bookmarks.count('/mnt/Storage Storage') == 1
PY
check_eq "NAS reloads before activation and preserves custom bookmarks" 0 "$?"
before="$(cat "$nas_case/fstab" "$nas_case/home/.config/gtk-3.0/bookmarks")"
nas_run_fixture 0 > "$tmp/nas-integration-rerun.log" 2>&1
check_eq "NAS rerun duplicates neither fstab entries nor bookmarks" "$before" \
    "$(cat "$nas_case/fstab" "$nas_case/home/.config/gtk-3.0/bookmarks")"
before="$(find "$nas_case" -type f -exec sha256sum {} + | sort)"
nas_run_fixture 1 > "$tmp/nas-integration-dry.log" 2>&1; rc=$?
check_eq "NAS dry-run completes" 0 "$rc"
check_eq "NAS dry-run changes no files or privileged-command log" "$before" \
    "$(find "$nas_case" -type f -exec sha256sum {} + | sort)"

# ── Vesktop: the old package goes once the AppImage is in ──────────────────────
group "Vesktop package retirement"
# vesktop-bin provides "vesktop", so `pacman -Q vesktop` would match it too;
# only exact installed names may be removed.
out="$( DRY_RUN=0; VESKTOP_APPIMAGE="$tmp/vesk.AppImage"; touch "$VESKTOP_APPIMAGE"
        pacman() { [[ "$1" == -Qq ]] && printf 'foo\nvesktop-bin\n'; return 0; }
        sudo() { echo "MOCK_SUDO $*"; }
        retire_vesktop_packages 2>&1 )"
check_contains "the AUR vesktop-bin is removed" "MOCK_SUDO pacman -R --noconfirm vesktop-bin" "$out"
if grep -q 'vesktop-bin vesktop' <<<"$out"; then
    fail "a provided name is not treated as an installed package" "$out"
else
    pass "a provided name is not treated as an installed package"
fi
out="$( DRY_RUN=0; VESKTOP_APPIMAGE="$tmp/no-such.AppImage"
        pacman() { [[ "$1" == -Qq ]] && printf 'vesktop-bin\n'; return 0; }
        sudo() { echo UNEXPECTED_SUDO; }
        retire_vesktop_packages 2>&1 )"
[[ "$out" != *UNEXPECTED_SUDO* ]] && pass "the package stays until the AppImage is installed" \
    || fail "the package stays until the AppImage is installed" "$out"

group "ProtonUp-Qt retirement"
out="$( DRY_RUN=0; PROTONPLUS_APPIMAGE="$tmp/pp.AppImage"; touch "$PROTONPLUS_APPIMAGE"
        pacman() { [[ "$1" == -Qq ]] && printf 'foo\nprotonup-qt\n'; return 0; }
        sudo() { echo "MOCK_SUDO $*"; }
        retire_protonupqt 2>&1 )"
check_contains "protonup-qt is removed once ProtonPlus is in" "MOCK_SUDO pacman -R --noconfirm protonup-qt" "$out"
out="$( DRY_RUN=0; PROTONPLUS_APPIMAGE="$tmp/no-such.AppImage"
        pacman() { [[ "$1" == -Qq ]] && printf 'protonup-qt\n'; return 0; }
        sudo() { echo UNEXPECTED_SUDO; }
        retire_protonupqt 2>&1 )"
[[ "$out" != *UNEXPECTED_SUDO* ]] && pass "protonup-qt stays until ProtonPlus is installed" \
    || fail "protonup-qt stays until ProtonPlus is installed" "$out"
out="$( DRY_RUN=0; PROTONPLUS_APPIMAGE="$tmp/pp.AppImage"
        pacman() { [[ "$1" == -Qq ]] && printf 'foo\n'; return 0; }
        sudo() { echo UNEXPECTED_SUDO; }
        retire_protonupqt 2>&1 )"
[[ "$out" != *UNEXPECTED_SUDO* ]] && pass "nothing is removed where protonup-qt isn't installed" \
    || fail "nothing is removed where protonup-qt isn't installed" "$out"
if grep -qx 'protonup-qt' <(read_list "$REPO_ROOT/packages/pacman-cachyos.txt"); then
    fail "protonup-qt is no longer installed on CachyOS"
else
    pass "protonup-qt is no longer installed on CachyOS"
fi

# ── one failure doesn't take the rest with it ─────────────────────────────────
group "A failed step is contained and reported"

# The whole of main(), with every step replaced by one that logs its name.
main_run() { # env knobs: FAIL_STEP (an app that fails), ABORT_STEP (a step that dies)
    ( set -euo pipefail
      preflight() { step Preflight; DESKTOP=omarchy; }
      github_token() { :; }
      s() { echo "RAN $1"; if [[ "${FAIL_STEP:-}" == "$1" ]]; then app_fail "$1" "no download"; return 1; fi; }
      install_packages() { step "Repo packages"; echo "RAN packages"; [[ "${ABORT_STEP:-}" != packages ]] || false; }
      for a in vesktop streamhub gammagui lorerim wotlk musicai kvistcode protonplus poe2pricer; do
          eval "install_$a() { s $a; }"
      done
      configure_system() { s config; }; configure_omarchy() { s omarchy; }; configure_network_shares() { s shares; }
      main ) 2>&1      # out here, so the EXIT trap's message is caught too
}
out="$(main_run)"; rc=$?
check_eq "a clean run exits 0" 0 "$rc"
check_eq "every step runs, and the network share question comes last" \
    "packages vesktop streamhub gammagui lorerim wotlk musicai kvistcode protonplus poe2pricer config omarchy shares" \
    "$(sed -n 's/^RAN //p' <<<"$out" | paste -sd' ')"

out="$(FAIL_STEP=vesktop main_run)"; rc=$?
[[ $rc -ne 0 ]] && pass "a run with a failed app exits non-zero" || fail "a run with a failed app exits non-zero"
check_contains "the steps after a failed app still run" "RAN poe2pricer" "$out"
check_contains "...the desktop config included" "RAN omarchy" "$out"
check_contains "the closing box names what failed" "Failed: vesktop" "$out"
if [[ "$out" == *"✓ Done"* ]]; then fail "a run with a failure isn't called done"; else pass "a run with a failure isn't called done"; fi

out="$(ABORT_STEP=packages main_run)"; rc=$?
[[ $rc -ne 0 ]] && pass "a step that dies ends the run" || fail "a step that dies ends the run"
check_contains "...and says where it stopped, rather than just stopping" 'stopped early' "$out"
check_contains "...naming the step" '"Repo packages"' "$out"

# pacman refusing the upgrade (an old image's keyring) gets fresh keys and a retry.
pk_run() { # PK_FAILS: how many times the big transaction fails
    ( set -euo pipefail
      DESKTOP=omarchy; DRY_RUN=0; SKIP_UPGRADE=0; : > "$tmp/pk.log"
      distro_id() { printf arch; }
      pacman-conf() { printf 'core\nomarchy\n'; }
      sudo() { "$@"; }
      pacman() {
          case "$*" in
              "-Qq archlinux-keyring"|"-Qq omarchy-keyring") return 0 ;;
              "-Qq "*) return 1 ;; -Qq) echo base ;; -Slq*) echo brave-origin-bin ;;
              *) printf '%s\n' "$*" >> "$tmp/pk.log"
                 [[ "$*" != *keepassxc* || $(grep -c keepassxc "$tmp/pk.log") -gt ${PK_FAILS:-0} ]] ;;
          esac
      }
      install_packages 2>&1 )
}
out="$(PK_FAILS=1 pk_run)"; rc=$?
check_eq "a package install that fails once is retried and succeeds" 0 "$rc"
check_contains "the keyrings are refreshed before the retry" "-Sy --needed --noconfirm archlinux-keyring omarchy-keyring" "$(cat "$tmp/pk.log")"
out="$(PK_FAILS=9 pk_run)"; rc=$?
[[ $rc -ne 0 ]] && pass "a package install that keeps failing ends the run" || fail "a package install that keeps failing ends the run"
check_contains "...with a reason" "pacman couldn't install the packages" "$out"

# ── second review pass ────────────────────────────────────────────────────────
group "Second review pass"

# One step per `wanted` line in main(), plus the preflight.
steps_in_script="$(( $(grep -c '^    wanted [a-z0-9]* *&& ' "$SCRIPT") + 1 ))"
check_eq "STEP_TOTAL counts every step main() runs" "$steps_in_script" "$STEP_TOTAL"

# A plugin directory that is a git clone with no origin remote: git exits 2, and
# under set -e the bare assignment used to end the whole run.
rev_home="$tmp/rev-origin"; mkdir -p "$rev_home/.config/omarchy/plugins/local.one"
git init -q "$rev_home/.config/omarchy/plugins/local.one"
out="$( set -euo pipefail
        HOME="$rev_home"
        OMARCHY_PLUGINS_GIT=(https://example.invalid/x.git)
        run() { :; }; pacman() { return 1; }
        omarchy_plugins >/dev/null 2>&1; echo survived )"
check_eq "a plugin clone with no origin remote does not abort the run" "survived" "$out"

# config_tmp/config_replace: same mode as the original, and a symlinked dotfile
# keeps its link while the target behind it is updated.
rev_cfg="$tmp/rev-cfg"; mkdir -p "$rev_cfg/dots"
printf 'old\n' > "$rev_cfg/dots/real.conf"; chmod 644 "$rev_cfg/dots/real.conf"
ln -s "$rev_cfg/dots/real.conf" "$rev_cfg/link.conf"
t="$(config_tmp "$rev_cfg/link.conf")"; printf 'new\n' > "$t"; config_replace "$t" "$rev_cfg/link.conf"
check_eq "config_replace keeps a symlinked config a symlink" "yes" "$([[ -L "$rev_cfg/link.conf" ]] && echo yes || echo no)"
check_eq "config_replace updates the file behind the link" "new" "$(cat "$rev_cfg/dots/real.conf")"
check_eq "config_replace keeps the original mode, not mktemp's 600" "644" "$(stat -c %a "$rev_cfg/dots/real.conf")"
check_eq "config_replace leaves no temp file behind" "1" "$(find "$rev_cfg/dots" -type f | wc -l)"

# The shell.toml edit goes through it, so it must not turn 644 into 600 either.
rev_home="$tmp/rev-font"; mkdir -p "$rev_home/.config/omarchy"
printf '[font]\nbase-size = 12\n' > "$rev_home/.config/omarchy/shell.toml"; chmod 644 "$rev_home/.config/omarchy/shell.toml"
( HOME="$rev_home"; DRY_RUN=0; omarchy_shell_font >/dev/null 2>&1 )
check_contains "omarchy_shell_font rewrites base-size" "base-size = $OMARCHY_SHELL_FONT_PX" "$(cat "$rev_home/.config/omarchy/shell.toml")"
check_eq "omarchy_shell_font keeps shell.toml's mode" "644" "$(stat -c %a "$rev_home/.config/omarchy/shell.toml")"

# A shell.json that is not valid JSON used to kill the run with a traceback,
# skipping Hyprland, the terminal and everything after the bar.
rev_home="$tmp/rev-bar"; mkdir -p "$rev_home/.config/omarchy"
printf '{not json' > "$rev_home/.config/omarchy/shell.json"
out="$( set -euo pipefail
        HOME="$rev_home"; DRY_RUN=0; OMARCHY_SHELL_DIRTY=0
        omarchy_bar_layout 2>&1; echo "survived rc=$?" )"
check_contains "an unparsable shell.json is reported, not fatal" "survived rc=0" "$out"
check_contains "an unparsable shell.json is left alone" "{not json" "$(cat "$rev_home/.config/omarchy/shell.json")"

# ── summary ───────────────────────────────────────────────────────────────────
printf '\n%s%d passed, %d failed%s\n' "$BOLD" "$PASS" "$FAIL" "$RESET"
[[ $FAIL -eq 0 ]]
