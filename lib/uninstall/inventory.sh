#!/bin/bash
# Mole CLI (Linux) - installed apps and their exact-ID leftovers.
#
# An app is something with a launcher: a pacman package (repo or AUR) that was
# explicitly installed and ships a .desktop file, a Flatpak app, or an Omarchy
# web app launcher. Rows are tab separated:
#   kind  id  name  size_kb  desktop_ids(comma)  exec  scope
# kind is pacman | aur | apt | dnf | rpm-ostree | snap | flatpak | webapp |
# tui | appimage | orphan; scope is
# the Flatpak installation (user, system, or a custom installation's name). An orphan is a Flatpak sandbox home whose app is no
# longer installed in any installation (flatsweep's test, minus its rmtree).

set -euo pipefail

# Field from the [Desktop Entry] group of one .desktop file.
mole_desktop_field() {
    local file="$1" key="$2"
    awk -v key="$key" '
        /^\[/ { in_entry = ($0 == "[Desktop Entry]"); next }
        in_entry && index($0, key "=") == 1 { print substr($0, length(key) + 2); exit }
    ' "$file" 2> /dev/null
}

# Words of an Exec= value, one per line, with the Desktop Entry quoting
# removed: double quotes group a word, and inside them a backslash escapes the
# next character. Nothing is glob-expanded or evaluated.
mole_desktop_exec_words() {
    local s="$1" word="" c i quoted=false have=false
    for ((i = 0; i < ${#s}; i++)); do
        c="${s:i:1}"
        if [[ "$quoted" == true ]]; then
            if [[ "$c" == $'\\' ]] && ((i + 1 < ${#s})); then
                i=$((i + 1))
                word+="${s:i:1}"
            elif [[ "$c" == '"' ]]; then
                quoted=false
            else
                word+="$c"
            fi
        elif [[ "$c" == '"' ]]; then
            quoted=true
            have=true
        elif [[ "$c" == ' ' || "$c" == $'\t' ]]; then
            [[ "$have" == true ]] && printf '%s\n' "$word"
            word=""
            have=false
        else
            word+="$c"
            have=true
        fi
    done
    # An unfinished quoted token cannot identify an executable.
    [[ "$quoted" == false && "$have" == true ]] && printf '%s\n' "$word"
    return 0
}

# Exec= program as written: the first word that is not an env assignment, not
# `env` itself and not one of env's options (-u NAME and -C DIR take a value).
mole_desktop_exec_path() {
    local -a words=()
    local w i=0 in_env=false options=true
    mapfile -t words < <(mole_desktop_exec_words "$(mole_desktop_field "$1" Exec)")
    while ((i < ${#words[@]})); do
        w="${words[i]}"
        if [[ "$w" == env && "$in_env" == false ]]; then
            in_env=true
        elif [[ "$in_env" == true && "$options" == true && "$w" == -* ]]; then
            # Only skip options whose arity is known. Split strings and
            # unknown options can turn an operand into a false app target.
            case "$w" in
                --) options=false ;;
                -u | --unset | -C | --chdir | -a | --argv0) i=$((i + 1)) ;;
                -i | --ignore-environment | -v | --debug | --unset=* | --chdir=* | --argv0=*) ;;
                *) return 0 ;;
            esac
        elif [[ "$w" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; then
            :
        else
            printf '%s' "$w"
            return 0
        fi
        i=$((i + 1))
    done
    return 0
}

# Program name of Exec=, for the running check.
mole_desktop_exec() {
    local prog
    prog=$(mole_desktop_exec_path "$1")
    [[ -n "$prog" ]] && printf '%s' "$(basename -- "$prog")"
    return 0
}

# StartupWMClass is the name the app itself declares for its windows, and for
# most Electron and GTK apps it is also its config folder (Code, obsidian).
# It counts as an exact ID only when one launcher on the system declares it and
# it is not a runtime's generic class.
declare -A _MOLE_WMCLASS_COUNT=()
_MOLE_WMCLASS_LOADED=false
_mole_load_wmclasses() {
    [[ "$_MOLE_WMCLASS_LOADED" == true ]] && return 0
    _MOLE_WMCLASS_LOADED=true
    local -a files=()
    local f cls lc
    for f in /usr/share/applications/*.desktop "$MOLE_DATA_HOME/applications"/*.desktop \
        /var/lib/flatpak/exports/share/applications/*.desktop "$MOLE_DATA_HOME/flatpak/exports/share/applications"/*.desktop; do
        [[ -f "$f" ]] && files+=("$f")
    done
    [[ ${#files[@]} -gt 0 ]] || return 0
    while IFS= read -r cls; do
        [[ -n "$cls" ]] || continue
        mole_ascii_lowercase lc "$cls"
        _MOLE_WMCLASS_COUNT[$lc]=$((${_MOLE_WMCLASS_COUNT[$lc]:-0} + 1))
    done < <(awk '
        FNR == 1 { in_entry = 0 }
        /^\[/ { in_entry = ($0 == "[Desktop Entry]"); next }
        in_entry && index($0, "StartupWMClass=") == 1 { print substr($0, 16) }
    ' "${files[@]}" 2> /dev/null)
}

mole_desktop_wmclass_id() {
    local cls lc
    cls=$(mole_desktop_field "$1" StartupWMClass)
    [[ "$cls" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]] || return 0
    mole_ascii_lowercase lc "$cls"
    case "$lc" in
        electron* | java* | sun-awt-* | wine* | python* | steam_app_* | chromium | chromium-browser | qemu*) return 0 ;;
    esac
    _mole_load_wmclasses
    [[ "${_MOLE_WMCLASS_COUNT[$lc]:-0}" -eq 1 ]] && printf '%s' "$cls"
    return 0
}

# Pacman package names as pacman accepts them; anything else never reaches argv.
mole_valid_package_name() {
    [[ "$1" =~ ^[A-Za-z0-9@_+][A-Za-z0-9@._+-]*$ ]]
}

mole_desktop_hidden() {
    local file="$1"
    [[ "$(mole_desktop_field "$file" NoDisplay)" == "true" || "$(mole_desktop_field "$file" Hidden)" == "true" ]]
}

# Packages the desktop session or the system itself runs on. They ship
# launchers (uwsm's uuctl, fcitx5's configuration tool) but removing them
# breaks login, input, sound or networking, so uninstall never lists them.
mole_package_protected() {
    [[ -n "${_MOLE_LOGIN_SHELL_PKG:-}" && "$1" == "$_MOLE_LOGIN_SHELL_PKG" ]] && return 0
    case "$1" in
        base | base-devel | linux | linux-* | systemd | systemd-* | pacman | pacman-* | sudo | bash | zsh | \
            fish | nushell | dash | tcsh | ksh | mksh | xonsh | elvish | \
            omarchy | omarchy-* | uwsm | hyprland | hyprland-* | hypr* | xdg-desktop-portal* | waybar | walker | \
            walker-* | elephant | elephant-* | mako | swayosd | swaybg | swaync | fcitx5 | fcitx5-* | \
            pipewire | pipewire-* | wireplumber | networkmanager | network-manager-* | iwd | impala | \
            bluez | bluez-* | blueberry | bluetui | polkit | polkit-* | gnome-keyring | sddm | gdm | plymouth | \
            mesa | mesa-* | vulkan-* | nvidia | nvidia-* | yay | yay-* | paru | paru-* | flatpak | \
            gnome-shell | gnome-session | plasma-* | kwin | kde-cli-tools | xorg-* | wayland) return 0 ;;
        # Debian and Ubuntu: the package tools, the session and the updaters.
        apt | apt-* | dpkg | dpkg-* | snapd | snapd-* | gdm3 | ubuntu-* | gnome-shell-* | gnome-session-* | \
            gnome-control-center | policykit-1 | xwayland | software-properties-* | update-manager* | \
            update-notifier* | unattended-upgrades | packagekit | packagekit-* | firmware-updater) return 0 ;;
    esac
    return 1
}

# The same for Fedora, asked only for rpm packages: its own spellings, the
# package and image tools, SELinux, the firewall, drivers and kernel modules.
# GNOME Shell extensions are the user's own choice there.
_mole_rpm_package_protected() {
    case "$1" in
        gnome-shell-extension-*) return 1 ;;
        dnf | dnf5* | dnf-* | rpm | rpm-libs | rpm-ostree* | rpm-plugin-* | ostree | ostree-* | bootc* | \
            fedora-release* | fedora-repos* | fedora-logos* | kernel | kernel-core | kernel-modules* | \
            akmod-* | kmod-* | NetworkManager | NetworkManager-* | PackageKit | PackageKit-* | ModemManager* | \
            selinux-policy* | setroubleshoot* | firewalld* | firewall-config | anaconda* | initial-setup* | \
            glibc | glibc-* | grub2-* | shim-* | dracut* | gnome-software* | gnome-initial-setup | systemsettings | \
            sddm-*) return 0 ;;
    esac
    mole_package_protected "$1"
}

_inventory_pacman() {
    command -v pacman > /dev/null 2>&1 || return 0
    # The package that provides the user's login shell, whatever it is.
    local login_shell
    login_shell=$(getent passwd "$(id -un)" 2> /dev/null | cut -d: -f7) || login_shell=""
    [[ "$login_shell" == /* ]] && _MOLE_LOGIN_SHELL_PKG=$(mole_c pacman -Qoq -- "$login_shell" 2> /dev/null | head -1)
    local -a desktops=()
    local f
    for f in "$MOLE_SYS_APPS_DIR"/*.desktop; do
        [[ -f "$f" ]] || continue
        mole_desktop_hidden "$f" && continue
        desktops+=("$f")
    done
    [[ ${#desktops[@]} -gt 0 ]] || return 0

    local explicit foreign
    explicit=$(mole_c pacman -Qqe 2> /dev/null) || explicit=""
    foreign=$(mole_c pacman -Qqm 2> /dev/null) || foreign=""

    # "<path> is owned by <pkg> <version>"
    declare -A pkg_desktops=() pkg_name=() pkg_exec=()
    local line path pkg id cls owned_re='^(/.+) is owned by ([^ ]+) [^ ]+$'
    while IFS= read -r line; do
        [[ "$line" =~ $owned_re ]] || continue
        path="${BASH_REMATCH[1]}"
        pkg="${BASH_REMATCH[2]}"
        mole_valid_package_name "$pkg" || continue
        grep -qxF -- "$pkg" <<< "$explicit" || continue
        mole_package_protected "$pkg" && continue
        id="$(basename -- "$path" .desktop)"
        pkg_desktops[$pkg]="${pkg_desktops[$pkg]:+${pkg_desktops[$pkg]},}$id"
        cls=$(mole_desktop_wmclass_id "$path")
        [[ -n "$cls" ]] && pkg_desktops[$pkg]+=",$cls"
        if [[ -z "${pkg_name[$pkg]:-}" || "$id" == "$pkg" ]]; then
            pkg_name[$pkg]="$(mole_desktop_field "$path" Name)"
            pkg_exec[$pkg]="$(mole_desktop_exec "$path")"
        fi
    done < <(mole_c pacman -Qo "${desktops[@]}" 2> /dev/null)
    [[ ${#pkg_desktops[@]} -gt 0 ]] || return 0

    # Installed Size, in pacman's own units.
    declare -A pkg_kb=()
    local name="" key value
    while IFS= read -r line; do
        key="${line%%:*}"
        key="${key%"${key##*[! ]}"}"
        value="${line#*: }"
        case "$key" in
            Name) name="$value" ;;
            "Installed Size") pkg_kb[$name]=$(awk -v v="$value" 'BEGIN {
                n = v + 0; u = v; sub(/^[0-9.]+ */, "", u); u = substr(u, 1, 1)
                m = 1 / 1024; if (u == "K") m = 1; else if (u == "M") m = 1024; else if (u == "G") m = 1048576
                printf "%d", n * m }') ;;
        esac
    done < <(mole_c pacman -Qi "${!pkg_desktops[@]}" 2> /dev/null)

    local kind
    for pkg in "${!pkg_desktops[@]}"; do
        kind=pacman
        grep -qxF -- "$pkg" <<< "$foreign" && kind=aur
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$kind" "$pkg" "${pkg_name[$pkg]:-$pkg}" "${pkg_kb[$pkg]:-0}" \
            "${pkg_desktops[$pkg]}" "${pkg_exec[$pkg]:-}" system
    done
}

# System locations the inventory reads are set here, never from the
# environment: they decide what uninstall offers and removes. Tests that source
# this file reassign them.
MOLE_SYS_APPS_DIR=/usr/share/applications
MOLE_PACMAN_DBPATH=/var/lib/pacman
# Debian and Ubuntu: packages that ship a launcher in /usr/share/applications
# and that the user (or the installer) asked for, by apt-mark showmanual;
# dpkg-query -S names the owner. A launcher two packages claim, or a
# diversion line, is skipped.
_inventory_apt() {
    command -v dpkg-query > /dev/null 2>&1 && command -v apt-get > /dev/null 2>&1 || return 0
    local login_shell owner
    login_shell=$(getent passwd "$(id -un)" 2> /dev/null | cut -d: -f7) || login_shell=""
    if [[ "$login_shell" == /* ]]; then
        # dpkg records /bin/bash on releases before the /usr merge reached its
        # database, /usr/bin/bash after; ask for the path as written first.
        owner=$(mole_c dpkg-query -S -- "$login_shell" 2> /dev/null | head -1) ||
            owner=$(mole_c dpkg-query -S -- "$(readlink -f -- "$login_shell")" 2> /dev/null | head -1) || owner=""
        owner="${owner%%:*}"
        [[ -n "$owner" ]] && _MOLE_LOGIN_SHELL_PKG="$owner"
    fi
    local -a desktops=()
    local f
    for f in "$MOLE_SYS_APPS_DIR"/*.desktop; do
        [[ -f "$f" ]] || continue
        mole_desktop_hidden "$f" && continue
        desktops+=("$f")
    done
    [[ ${#desktops[@]} -gt 0 ]] || return 0
    local manual
    manual=$(mole_c apt-mark showmanual 2> /dev/null) || return 0
    [[ -n "$manual" ]] || return 0

    # "<pkg>[:<arch>]: <path>"
    declare -A pkg_desktops=() pkg_name=() pkg_exec=() pkg_best=()
    local line path pkg id cls owned_re='^([a-z0-9][a-z0-9.+-]*)(:[a-z0-9_-]+)?: (/.+)$'
    while IFS= read -r line; do
        [[ "$line" =~ $owned_re ]] || continue
        pkg="${BASH_REMATCH[1]}"
        path="${BASH_REMATCH[3]}"
        grep -qxF -- "$pkg" <<< "$manual" || continue
        mole_package_protected "$pkg" && continue
        id="$(basename -- "$path" .desktop)"
        pkg_desktops[$pkg]="${pkg_desktops[$pkg]:+${pkg_desktops[$pkg]},}$id"
        cls=$(mole_desktop_wmclass_id "$path")
        [[ -n "$cls" ]] && pkg_desktops[$pkg]+=",$cls"
        # The launcher named like the package gives the name, then Debian's
        # debian-<pkg> (debian-xterm over debian-uxterm), then the first one.
        if [[ -z "${pkg_name[$pkg]:-}" || "$id" == "$pkg" || ("$id" == "debian-$pkg" && "${pkg_best[$pkg]:-}" != "$pkg") ]]; then
            pkg_name[$pkg]="$(mole_desktop_field "$path" Name)"
            pkg_exec[$pkg]="$(mole_desktop_exec "$path")"
            pkg_best[$pkg]="$id"
        fi
    done < <(mole_c dpkg-query -S -- "${desktops[@]}" 2> /dev/null)
    [[ ${#pkg_desktops[@]} -gt 0 ]] || return 0

    # Installed-Size is in KiB.
    declare -A pkg_kb=()
    local name value
    # shellcheck disable=SC2016 # dpkg-query's own format fields
    while IFS=$'\t' read -r name value; do
        [[ "$value" =~ ^[0-9]+$ ]] && pkg_kb[${name%%:*}]="$value"
    done < <(mole_c dpkg-query -W -f='${Package}\t${Installed-Size}\n' -- "${!pkg_desktops[@]}" 2> /dev/null)

    for pkg in "${!pkg_desktops[@]}"; do
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' apt "$pkg" "${pkg_name[$pkg]:-$pkg}" "${pkg_kb[$pkg]:-0}" \
            "${pkg_desktops[$pkg]}" "${pkg_exec[$pkg]:-}" system
    done
}

# The rpm package that provides the user's login shell.
_mole_rpm_login_shell() {
    local login_shell owner
    login_shell=$(getent passwd "$(id -un)" 2> /dev/null | cut -d: -f7) || login_shell=""
    [[ "$login_shell" == /* ]] || return 0
    owner=$(mole_c rpm -qf --qf '%{NAME}\n' -- "$login_shell" 2> /dev/null | head -1) || owner=""
    mole_valid_package_name "$owner" && _MOLE_LOGIN_SHELL_PKG="$owner"
    return 0
}

# Rows for installed rpm packages, from rpm's own database: the launchers each
# package installed and its size. A launcher two packages claim is skipped.
# $1 kind; $2 "launcher" lists only packages with a visible launcher, "any"
# lists every name given; the rest are package names.
_inventory_rpm_rows() {
    local kind="$1" need="$2" pkg f id cls bytes
    shift 2
    local -a names=()
    for pkg in "$@"; do
        mole_valid_package_name "$pkg" || continue
        _mole_rpm_package_protected "$pkg" && continue
        names+=("$pkg")
    done
    [[ ${#names[@]} -gt 0 ]] || return 0
    declare -A pkg_kb=() pkg_desktops=() pkg_name=() pkg_exec=() owner=()
    while IFS=$'\t' read -r pkg bytes; do
        # One row per installed architecture (x86_64 and i686), all removed.
        [[ "$bytes" =~ ^[0-9]+$ ]] && pkg_kb[$pkg]=$((${pkg_kb[$pkg]:-0} + bytes / 1024))
    done < <(mole_c rpm -q --qf '%{NAME}\t%{LONGSIZE}\n' -- "${names[@]}" 2> /dev/null)
    local -a files=()
    while IFS=$'\t' read -r pkg f; do
        if [[ -n "${owner[$f]:-}" ]]; then
            [[ "${owner[$f]}" == "$pkg" ]] || owner[$f]=/
        else
            owner[$f]="$pkg"
            files+=("$f")
        fi
    done < <(mole_c rpm -q --qf '[%{=NAME}\t%{FILENAMES}\n]' -- "${names[@]}" 2> /dev/null |
        awk -F'\t' -v d="$MOLE_SYS_APPS_DIR/" 'index($2, d) == 1 && $2 ~ /\.desktop$/ && index(substr($2, length(d) + 1), "/") == 0')
    for f in "${files[@]}"; do
        pkg="${owner[$f]}"
        [[ "$pkg" != / && -f "$f" ]] || continue
        mole_desktop_hidden "$f" && continue
        id="$(basename -- "$f" .desktop)"
        pkg_desktops[$pkg]="${pkg_desktops[$pkg]:+${pkg_desktops[$pkg]},}$id"
        cls=$(mole_desktop_wmclass_id "$f")
        [[ -n "$cls" ]] && pkg_desktops[$pkg]+=",$cls"
        if [[ -z "${pkg_name[$pkg]:-}" || "$id" == "$pkg" ]]; then
            pkg_name[$pkg]="$(mole_desktop_field "$f" Name)"
            pkg_exec[$pkg]="$(mole_desktop_exec "$f")"
        fi
    done
    for pkg in "${names[@]}"; do
        # Not in rpm's database: not on the running system.
        [[ -n "${pkg_kb[$pkg]:-}" ]] || continue
        [[ "$need" == any || -n "${pkg_desktops[$pkg]:-}" ]] || continue
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$kind" "$pkg" "${pkg_name[$pkg]:-$pkg}" "${pkg_kb[$pkg]}" \
            "${pkg_desktops[$pkg]:-}" "${pkg_exec[$pkg]:-}" system
    done
}

# Fedora Workstation: packages the user or the installer asked for, by dnf's
# own record, that ship a launcher. -C keeps dnf to what is on disk, so
# listing never downloads repository data.
_inventory_dnf() {
    mole_dnf_system || return 0
    local out
    out=$(mole_c timeout 60 dnf -q -C repoquery --userinstalled --qf '%{name}\n' 2> /dev/null) || return 0
    local -a names=()
    mapfile -t names < <(printf '%s\n' "$out" | LC_ALL=C sort -u)
    _mole_rpm_login_shell
    _inventory_rpm_rows dnf launcher "${names[@]}"
}

# Fedora Atomic: the packages the user layered on the image, launcher or not,
# since layering is itself the user's list. Only those layered in the booted
# system and still layered in the one the next boot starts, so a removal that
# waits for a restart is not offered again, nor a package the waiting image
# brings itself. Packages of the image, overrides
# and local rpm files (which rpm-ostree tracks by full version) are not listed.
_inventory_rpm_ostree() {
    mole_ostree_system || return 0
    local rows
    rows=$(mole_ostree_deployments) || return 0
    local -a names=()
    mapfile -t names < <(awk -F'\t' '
        $2 == "booted" && $3 == "true" { b = $1 }
        $2 == "packages" { layered[$1, $3] = 1; order[++n] = $3 }
        $2 == "requested-packages" { wanted[$1, $3] = 1 }
        END { for (i = 1; i <= n; i++) if (b != "" && !seen[order[i]]++ && layered[b, order[i]] && layered[0, order[i]] && wanted[0, order[i]]) print order[i] }
    ' <<< "$rows")
    [[ ${#names[@]} -gt 0 ]] || return 0
    _mole_rpm_login_shell
    _inventory_rpm_rows rpm-ostree any "${names[@]}"
}

# Snaps with a launcher: snapd writes them as
# /var/lib/snapd/desktop/applications/<snap>_<app>.desktop, so bases, the
# core snaps and themes, which have none, never show. Size is the current
# revision's .snap file.
MOLE_SNAP_DESKTOP_DIR=/var/lib/snapd/desktop/applications
MOLE_SNAP_SNAPS_DIR=/var/lib/snapd/snaps
_inventory_snap() {
    command -v snap > /dev/null 2>&1 || return 0
    [[ -d "$MOLE_SNAP_DESKTOP_DIR" ]] || return 0
    local out line name rev notes
    out=$(mole_c timeout 20 snap list 2> /dev/null) || return 0
    declare -A cur=()
    while IFS= read -r line; do
        read -r name _ rev _ _ notes <<< "$line"
        [[ "$name" =~ ^[a-z0-9][a-z0-9-]*$ && "$rev" =~ ^x?[0-9]+$ ]] || continue
        cur[$name]="$rev"
    done <<< "$out"
    declare -A snap_ids=() label=() exe=()
    local f base snap
    for f in "$MOLE_SNAP_DESKTOP_DIR"/*.desktop; do
        [[ -f "$f" ]] || continue
        mole_desktop_hidden "$f" && continue
        base="$(basename -- "$f" .desktop)"
        snap="${base%%_*}"
        [[ "$base" == *_* && -n "${cur[$snap]:-}" ]] || continue
        mole_package_protected "$snap" && continue
        snap_ids[$snap]="${snap_ids[$snap]:+${snap_ids[$snap]},}$base"
        [[ -n "${label[$snap]:-}" ]] || label[$snap]="$(mole_desktop_field "$f" Name)"
        [[ -n "${exe[$snap]:-}" ]] || exe[$snap]="$snap"
    done
    local kb bytes
    for snap in "${!snap_ids[@]}"; do
        bytes=$(stat -c %s -- "$MOLE_SNAP_SNAPS_DIR/${snap}_${cur[$snap]}.snap" 2> /dev/null) || bytes=0
        kb=$((bytes / 1024))
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' snap "$snap" "${label[$snap]:-$snap}" "$kb" "${snap_ids[$snap]}" "${exe[$snap]}" system
    done
}

# The files a native package installed, one path per line, folders ending in
# "/" as pacman prints them (dpkg prints them bare, so they are marked here),
# for mole_files_running and the unit lookups. Fails when the manager cannot
# list the package.
mole_pkg_files() {
    local kind="$1" pkg="$2" out p
    mole_valid_package_name "$pkg" || return 1
    case "$kind" in
        pacman | aur) mole_c pacman -Qlq -- "$pkg" 2> /dev/null ;;
        apt)
            out=$(mole_c dpkg-query -L -- "$pkg" 2> /dev/null) || return 1
            while IFS= read -r p; do
                [[ "$p" == /* && "$p" != "/." ]] || continue
                if [[ -d "$p" && ! -L "$p" ]]; then printf '%s/\n' "$p"; else printf '%s\n' "$p"; fi
            done <<< "$out"
            ;;
        dnf | rpm-ostree)
            out=$(mole_c rpm -q --qf '[%{FILEMODES:perms}\t%{FILENAMES}\n]' -- "$pkg" 2> /dev/null) || return 1
            # rpm-ostree unpacks /opt/<app> to /usr/lib/opt/<app>, where its
            # processes run, while rpm's database keeps the /opt path.
            awk -F'\t' -v kind="$kind" '$2 ~ /^\// {
                p = $2 (substr($1, 1, 1) == "d" ? "/" : "")
                print p
                if (kind == "rpm-ostree" && p ~ /^\/opt\/./) print "/usr/lib" p
            }' <<< "$out"
            ;;
        *) return 1 ;;
    esac
}

# 0 while the package is still installed, 1 once it is gone, 2 when the
# package manager cannot be asked (counted as still installed by callers, so
# nothing is logged as removed on a guess). dpkg's second status letter is
# the state: n (not installed) and c (configuration only, what remove leaves)
# are gone; a hold or a removal cut short (hi, rH) is still there.
mole_pkg_installed() {
    local kind="$1" pkg="$2" st rc=0 out
    case "$kind" in
        pacman | aur)
            mole_c pacman -Qq -- "$pkg" > /dev/null 2>&1 || rc=$?
            ((rc == 0)) && return 0
            mole_c pacman -Qq pacman > /dev/null 2>&1 && return 1
            return 2
            ;;
        apt)
            # shellcheck disable=SC2016 # dpkg-query's own format field
            st=$(mole_c dpkg-query -W -f='${db:Status-Abbrev}' -- "$pkg" 2> /dev/null) || rc=$?
            # dpkg-query exits 1 with nothing printed for a package it no
            # longer knows (purged); any other failure is "cannot tell".
            if ((rc != 0)); then
                [[ $rc -eq 1 && -z "$st" ]] && mole_c dpkg-query -W -- dpkg > /dev/null 2>&1 && return 1
                return 2
            fi
            [[ ${#st} -ge 2 ]] || return 2
            case "${st:1:1}" in
                n | c) return 1 ;;
                *) return 0 ;;
            esac
            ;;
        dnf)
            mole_c rpm -q --quiet -- "$pkg" > /dev/null 2>&1 && return 0
            mole_c rpm -q --quiet -- rpm > /dev/null 2>&1 && return 1
            return 2
            ;;
        rpm-ostree)
            # The running system keeps the package until the restart, so the
            # question is whether the system the next boot starts holds it; one
            # another layered package needs stays there after its own removal.
            local commit
            out=$(mole_ostree_deployments) || return 2
            commit=$(awk -F'\t' '$1 == 0 && $2 == "checksum" { print $3 }' <<< "$out")
            [[ "$commit" =~ ^[0-9a-f]{64}$ ]] || return 2
            out=$(mole_c timeout 60 rpm-ostree db list "$commit" "$pkg" 2> /dev/null) || return 2
            [[ "$out" == "ostree commit: $commit"* ]] || return 2
            grep -q '^ ' <<< "$out" && return 0
            return 1
            ;;
        snap)
            out=$(mole_c timeout 20 snap list 2> /dev/null) || return 2
            awk -v n="$pkg" '$1 == n { f = 1 } END { exit !f }' <<< "$out" && return 0
            return 1
            ;;
        *) return 2 ;;
    esac
}

mole_native_kind() {
    case "$1" in
        pacman | aur | apt | dnf | rpm-ostree) return 0 ;;
    esac
    return 1
}

# A Flatpak installation name as `flatpak list` prints it: user, system, or
# the name of a custom installation (/etc/flatpak/installations.d).
mole_valid_flatpak_installation() {
    [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]
}

# The flatpak option that addresses one installation. A custom installation is
# neither --user nor --system; picking either would act on the wrong one.
mole_flatpak_installation_flag() {
    case "$1" in
        user) printf '%s' --user ;;
        system) printf '%s' --system ;;
        *)
            mole_valid_flatpak_installation "$1" || return 1
            printf '%s' "--installation=$1"
            ;;
    esac
}

_inventory_flatpak() {
    command -v flatpak > /dev/null 2>&1 || return 0
    local id name scope dir kb flag
    while IFS=$'\t' read -r id name scope; do
        [[ -n "$id" ]] || continue
        mole_valid_flatpak_installation "$scope" || continue
        case "$scope" in
            user) dir="$MOLE_DATA_HOME/flatpak/app/$id" ;;
            system) dir="/var/lib/flatpak/app/$id" ;;
            *)
                flag=$(mole_flatpak_installation_flag "$scope") || continue
                dir=$(mole_c flatpak "$flag" info --show-location -- "$id" 2> /dev/null) || dir=""
                ;;
        esac
        kb=0
        [[ "$dir" == /* ]] && kb=$(mole_path_kb "$dir")
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' flatpak "$id" "${name:-$id}" "$kb" "$id" "$id" "$scope"
    done < <(mole_c flatpak list --app --columns=application,name,installation 2> /dev/null)
}

# Omarchy web apps: a launcher whose Exec runs omarchy-launch-webapp or a
# webapp handler. Removing one removes its launcher and icon, as Omarchy's
# own omarchy-webapp-remove does.
mole_desktop_is_webapp() {
    local exec
    exec=$(mole_desktop_field "$1" Exec)
    [[ "$exec" == *omarchy-launch-webapp* || "$exec" == *omarchy-webapp-handler* ]]
}

# Omarchy terminal app launchers (omarchy-tui-install): a terminal started
# with -e, the test omarchy-tui-remove itself uses.
mole_desktop_is_tui() {
    local exec
    exec=$(mole_desktop_field "$1" Exec)
    [[ "$exec" =~ (\$TERMINAL|xdg-terminal-exec).*\ -e\  ]]
}

_inventory_clean_field() {
    local s="$1"
    s="${s//$'\t'/ }"
    s="${s//$'\r'/}"
    s="${s//$'\n'/}"
    printf '%s' "$s"
}

_inventory_webapps() {
    local dir="$MOLE_DATA_HOME/applications" f id kind name
    [[ -d "$dir" ]] || return 0
    for f in "$dir"/*.desktop; do
        [[ -f "$f" && ! -L "$f" ]] || continue
        if mole_desktop_is_webapp "$f"; then
            kind=webapp
        elif mole_desktop_is_tui "$f"; then
            kind=tui
        else
            continue
        fi
        id="$(basename -- "$f" .desktop)"
        [[ "$id" == *$'\t'* || "$id" == *$'\n'* ]] && continue
        name=$(_inventory_clean_field "$(mole_desktop_field "$f" Name)")
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$kind" "$id" "${name:-$id}" 4 "$id" "" user
    done
}

# AppImages started from a launcher in ~/.local/share/applications (by hand or
# by AppImageLauncher / Gear Lever): the launcher's Exec names the file.
_inventory_appimages() {
    local dir="$MOLE_DATA_HOME/applications" f target id ids cls kb name
    [[ -d "$dir" ]] || return 0
    for f in "$dir"/*.desktop; do
        [[ -f "$f" && ! -L "$f" ]] || continue
        target=$(mole_desktop_exec_path "$f")
        [[ "$target" == "$HOME/"* ]] || continue
        [[ "$target" == *$'\t'* || "$target" == *$'\n'* ]] && continue
        mole_ascii_lowercase ids "$target"
        [[ "$ids" == *.appimage ]] || continue
        [[ -f "$target" && ! -L "$target" && -O "$target" ]] || continue
        id="$(basename -- "$f" .desktop)"
        [[ "$id" == *$'\t'* || "$id" == *$'\n'* ]] && continue
        ids="$id"
        cls=$(mole_desktop_wmclass_id "$f")
        [[ -n "$cls" ]] && ids+=",$cls"
        kb=$(($(mole_c stat -c %s -- "$target" 2> /dev/null || echo 0) / 1024))
        name=$(_inventory_clean_field "$(mole_desktop_field "$f" Name)")
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' appimage "$id" "${name:-$id}" "$kb" "$ids" "$target" user
    done
}

# Files an AppImage launcher owns: the launcher, the AppImage and its icon.
mole_appimage_files() {
    local id="$1" target="$2" desktop="$MOLE_DATA_HOME/applications/$1.desktop" icon f
    printf '%s\n' "$desktop" "$target"
    icon=$(mole_desktop_field "$desktop" Icon)
    # Only an icon file in the user's icon folders belongs to the app; a path
    # anywhere else may be a photo or another launcher's icon.
    if [[ "$icon" == "$MOLE_DATA_HOME/icons/"* && "$icon" != *"/../"* ]]; then
        [[ -f "$icon" && ! -L "$icon" ]] && printf '%s\n' "$icon"
    elif [[ "$icon" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]]; then
        for f in "$MOLE_DATA_HOME/icons/hicolor"/*/apps/"$icon".{png,svg,jpg,jpeg,webp,gif,ico,xpm}; do
            [[ -f "$f" ]] && printf '%s\n' "$f"
        done
    fi
    return 0
}

# ~/.var/app/<id> left behind by a Flatpak app that is no longer installed in
# any installation. Only when flatpak itself answered the inventory question.
_inventory_flatpak_orphans() {
    local base="$HOME/.var/app" installed dir id kb
    [[ -d "$base" && ! -L "$base" ]] || return 0
    command -v flatpak > /dev/null 2>&1 || return 0
    installed=$(mole_c flatpak list --app --columns=application 2> /dev/null) || return 0
    for dir in "$base"/*; do
        [[ -d "$dir" && ! -L "$dir" && -O "$dir" ]] || continue
        id="${dir##*/}"
        [[ "$id" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || continue
        grep -qxF -- "$id" <<< "$installed" && continue
        [[ -d "$dir/cache" || -d "$dir/config" || -d "$dir/data" ]] || continue
        # Offered only when the Trash move would take it, so a preview never
        # lists a folder the real run refuses (tw93/Mole#2657).
        mole_path_is_plain_home_item "$dir" || continue
        kb=$(mole_path_kb "$dir")
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' orphan "$id" "$id" "$kb" "" "" user
    done
}

mole_list_apps() {
    {
        _inventory_pacman
        _inventory_apt
        _inventory_dnf
        _inventory_rpm_ostree
        _inventory_snap
        _inventory_flatpak
        _inventory_webapps
        _inventory_appimages
        _inventory_flatpak_orphans
    } | LC_ALL=C sort -t $'\t' -f -k3,3
}

# How many launchers on the system name this Icon=, so an icon file is taken
# with a launcher only when no other launcher shows it.
declare -A _MOLE_ICON_COUNT=()
_MOLE_ICON_LOADED=false
_mole_load_icons() {
    [[ "$_MOLE_ICON_LOADED" == true ]] && return 0
    _MOLE_ICON_LOADED=true
    local -a files=()
    local f icon
    for f in /usr/share/applications/*.desktop "$MOLE_DATA_HOME/applications"/*.desktop \
        /var/lib/flatpak/exports/share/applications/*.desktop "$MOLE_DATA_HOME/flatpak/exports/share/applications"/*.desktop; do
        [[ -f "$f" ]] && files+=("$f")
    done
    [[ ${#files[@]} -gt 0 ]] || return 0
    while IFS= read -r icon; do
        [[ -n "$icon" ]] || continue
        _MOLE_ICON_COUNT[$icon]=$((${_MOLE_ICON_COUNT[$icon]:-0} + 1))
    done < <(awk '
        FNR == 1 { in_entry = 0 }
        /^\[/ { in_entry = ($0 == "[Desktop Entry]"); next }
        in_entry && index($0, "Icon=") == 1 { print substr($0, 6) }
    ' "${files[@]}" 2> /dev/null)
}

# Image extensions an icon copied by omarchy-webapp-install or
# omarchy-tui-install may keep: they copy a local file with its own extension.
readonly MOLE_ICON_EXTS="png svg jpg jpeg webp gif ico xpm"

# Files that belong to an Omarchy web app or terminal app launcher (always
# removed with it): the launcher and its icon under the names Omarchy writes
# (the lowercased name, the name itself, or what Icon= says when no other
# launcher uses that icon), in any image format, plus the old icon folder.
mole_webapp_files() {
    local id="$1" desktop="$MOLE_DATA_HOME/applications/$1.desktop"
    local icon_dir="$MOLE_DATA_HOME/icons/hicolor/256x256/apps" old_dir="$MOLE_DATA_HOME/applications/icons"
    local safe icon name ext f
    printf '%s\n' "$desktop"
    safe=$(printf '%s' "$id" | tr '[:upper:]' '[:lower:]' | sed 's/[^[:alnum:]]\{1,\}/-/g; s/^-//; s/-$//')
    local -a names=("$safe")
    [[ "$id" != "$safe" ]] && names+=("$id")
    icon=$(mole_desktop_field "$desktop" Icon)
    if [[ -n "$icon" && "$icon" != */* && "$icon" != "$safe" && "$icon" != "$id" ]]; then
        _mole_load_icons
        [[ "${_MOLE_ICON_COUNT[$icon]:-0}" -eq 1 ]] && names+=("$icon")
    fi
    local -A seen=()
    for name in "${names[@]}"; do
        for ext in $MOLE_ICON_EXTS; do
            for f in "$icon_dir/$name.$ext" "$old_dir/$name.$ext"; do
                [[ -f "$f" && ! -L "$f" && -z "${seen[$f]:-}" ]] || continue
                seen[$f]=1
                printf '%s\n' "$f"
            done
        done
    done
    return 0
}

# Folders in $HOME a known app keeps under a name that is not its ID. Only
# what the app itself documents: the Code - OSS build Arch ships as `code`
# keeps ~/.vscode-oss, Microsoft's build ~/.vscode, and a deb or rpm named
# `code` is Microsoft's. $1 package, $2 kind.
mole_app_alias_paths() {
    case "$2:$1" in
        apt:code | dnf:code | rpm-ostree:code)
            printf '%s\n' "$HOME/.vscode"
            return 0
            ;;
    esac
    case "$1" in
        code) printf '%s\n' "$HOME/.vscode-oss" "$MOLE_CONFIG_HOME/Code - OSS" ;;
        visual-studio-code-bin) printf '%s\n' "$HOME/.vscode" ;;
        visual-studio-code-insiders-bin | code-insiders) printf '%s\n' "$HOME/.vscode-insiders" ;;
        vscodium | vscodium-bin | codium) printf '%s\n' "$HOME/.vscode-oss" "$MOLE_CONFIG_HOME/VSCodium" ;;
        cursor-bin | cursor) printf '%s\n' "$HOME/.cursor" "$MOLE_CONFIG_HOME/Cursor" ;;
        # Every Firefox build, add-on and language pack claims ~/.mozilla, so
        # it is offered only once none of them stays.
        firefox | firefox-*) printf '%s\n' "$HOME/.mozilla" "$MOLE_CONFIG_HOME/mozilla" ;;
        # GNU IceCat and SeaMonkey keep their profiles inside ~/.mozilla too,
        # so each one claims it while installed.
        icecat | icecat-bin | seamonkey | seamonkey-bin) printf '%s\n' "$HOME/.mozilla" ;;
        thunderbird) printf '%s\n' "$HOME/.thunderbird" ;;
        zen-browser-bin | zen-browser) printf '%s\n' "$HOME/.zen" ;;
    esac
    local class path
    while IFS=$'\t' read -r class path; do
        [[ -n "$path" ]] && printf '%s\n' "$path"
    done < <(mole_app_xdg_ninja_paths "$1")
    return 0
}

# Home paths from xdg-ninja's catalog (MIT, see THIRD-PARTY-NOTICES.md),
# proposed by scripts/xdg-ninja-aliases.py and kept only after review: the
# package ships a launcher (only layered rpm-ostree packages are listed without
# one, and their data is never preselected), the path is that
# program's alone, and it is no credential store. One row per line:
# class<TAB>path, class as in mole_app_leftovers (cache: logs, pid and lock
# files the app rewrites; everything else data).
mole_app_xdg_ninja_paths() {
    local h="$HOME"
    case "$1" in
        # xdg-ninja, official repositories.
        alacritty) printf 'data\t%s\n' "$h/.alacritty.yml" ;;
        amule) printf 'data\t%s\n' "$h/.aMule" ;;
        antimicrox) printf 'data\t%s\n' "$h/.antimicro" ;;
        arandr) printf 'data\t%s\n' "$h/.screenlayout" ;;
        audacity) printf 'data\t%s\n' "$h/.audacity-data" ;;
        boinc) printf 'data\t%s\n' "$h/.BOINC" "$h/.BOINC Manager" ;;
        bpython) printf 'data\t%s\n' "$h/.pythonhist" ;;
        conky) printf 'data\t%s\n' "$h/.conkyrc" ;;
        dropbox) printf 'cache\t%s\n' "$h/.dropbox-dist" ;;
        emacs | emacs-wayland | emacs-nox | emacs-git) printf 'data\t%s\n' "$h/.emacs.d" ;;
        feh) printf 'data\t%s\n' "$h/.fehbg" ;;
        fontforge) printf 'data\t%s\n' "$h/.FontForge" "$h/.PfaEdit" ;;
        gvim | vim) printf 'data\t%s\n' "$h/.vimrc" ;;
        htop) printf 'data\t%s\n' "$h/.htoprc" ;;
        jgmenu) printf 'cache\t%s\n' "$h/.jgmenu-lockfile" ;;
        lmms) printf 'data\t%s\n' "$h/.lmmsrc.xml" ;;
        milkytracker) printf 'data\t%s\n' "$h/.milkytracker_config" ;;
        neovim) printf 'data\t%s\n' "$h/.nvim" "$h/.nviminfo" && printf 'cache\t%s\n' "$h/.nvimlog" ;;
        nvidia-settings) printf 'data\t%s\n' "$h/.nvidia-settings-rc" ;;
        octave) printf 'data\t%s\n' "$h/.octaverc" "$h/.octave_hist" "$h/.octave_packages" ;;
        r) printf 'data\t%s\n' "$h/.Rprofile" "$h/.Rhistory" ;;
        racket) printf 'data\t%s\n' "$h/.racketrc" ;;
        rofi) printf 'cache\t%s\n' "$h/.rofi.pid" ;;
        scite) printf 'data\t%s\n' "$h/.SciTE.session" "$h/.SciTEUser.properties" ;;
        scummvm) printf 'data\t%s\n' "$h/.scummvmrc" ;;
        virtualbox) printf 'data\t%s\n' "$h/.VirtualBox" ;;
        visidata) printf 'data\t%s\n' "$h/.visidatarc" ;;
        xpdf) printf 'data\t%s\n' "$h/.xpdfrc" ;;
        # xdg-ninja, AUR.
        asunder) printf 'cache\t%s\n' "$h/.asunder_album_artist" "$h/.asunder_album_genre" "$h/.asunder_album_title" ;;
        burpsuite) printf 'data\t%s\n' "$h/.BurpSuite" ;;
        bytecode-viewer) printf 'data\t%s\n' "$h/.Bytecode-Viewer" ;;
        citra) printf 'data\t%s\n' "$h/.citra-emu" ;;
        cryptomator) printf 'data\t%s\n' "$h/.Cryptomator" ;;
        dia-git) printf 'data\t%s\n' "$h/.dia" ;;
        emulationstation-de) printf 'data\t%s\n' "$h/.emulationstation" "$h/ES-DE" ;;
        gitkraken) printf 'data\t%s\n' "$h/.gk" ;;
        gliv) printf 'data\t%s\n' "$h/.glivrc" ;;
        google-earth-pro) printf 'data\t%s\n' "$h/.googleearth" ;;
        icaclient) printf 'data\t%s\n' "$h/.ICAClient" ;;
        itch-bin) printf 'data\t%s\n' "$h/.itch" ;;
        jameica) printf 'data\t%s\n' "$h/.jameica.properties" ;;
        logseq-desktop-bin) printf 'data\t%s\n' "$h/.logseq" ;;
        makemkv) printf 'data\t%s\n' "$h/.MakeMKV" && printf 'cache\t%s\n' "$h/MakeMKV_log.txt" ;;
        maptool) printf 'data\t%s\n' "$h/.maptool-rptools" ;;
        mathematica) printf 'data\t%s\n' "$h/.Mathematica" ;;
        minetest-git) printf 'data\t%s\n' "$h/.minetest" ;;
        neverball) printf 'data\t%s\n' "$h/.neverball-dev" ;;
        openshot) printf 'data\t%s\n' "$h/.openshot_qt" ;;
        osmos) printf 'data\t%s\n' "$h/.Osmos" ;;
        portfolio-performance) printf 'data\t%s\n' "$h/.PortfolioPerformance" ;;
        proxyman-bin) printf 'data\t%s\n' "$h/.proxyman" "$h/.proxyman-data" ;;
        scilab) printf 'data\t%s\n' "$h/.Scilab" ;;
        simplescreenrecorder) printf 'data\t%s\n' "$h/.ssr" ;;
        stremio) printf 'data\t%s\n' "$h/.stremio-server" ;;
        texmacs) printf 'data\t%s\n' "$h/.TeXmacs" ;;
        viber) printf 'data\t%s\n' "$h/.ViberPC" ;;
        visual-studio-code-insiders-bin) printf 'data\t%s\n' "$h/.vscode-insiders" ;;
        vmware-workstation) printf 'data\t%s\n' "$h/.vmware" ;;
        weasis-bin) printf 'data\t%s\n' "$h/.weasis" ;;
        x3270) printf 'data\t%s\n' "$h/.x3270pro" "$h/.x3270connect" ;;
    esac
    return 0
}

# Names shared by many apps or by the desktop itself: a folder with one of
# these names is never an app's leftover, whatever app it was found for
# (mole-linux's SHARED_NAMES, plus the dot folders every tool shares).
mole_shared_leftover_name() {
    local lc
    mole_ascii_lowercase lc "$1"
    case "$lc" in
        applications | autostart | dbus-1 | dconf | environment.d | flatpak | fontconfig | fonts | gtk-2.0 | gtk-3.0 | \
            gtk-4.0 | gvfs-metadata | icons | keyrings | libsecret | mime | pipewire | pulse | recently-used.xbel | \
            seahorse | ssh | gnupg | steam | systemd | themes | thumbnails | trash | wireplumber | local | config | \
            cache | var | pki | cargo | rustup | npm | java | m2 | gradle | docker | kube | aws | git | bin | \
            omarchy | hypr | xdg-desktop-portal | menus | desktop-directories | sounds) return 0 ;;
    esac
    return 1
}

# The pkgbase of an installed package from pacman's local database, which
# names the AUR helper's build folder (a split package shares its base).
mole_pkgbase() {
    local pkg="$1" ver dbpath desc base
    ver=$(mole_c pacman -Q -- "$pkg" 2> /dev/null | awk 'NR == 1 { print $2 }') || ver=""
    if [[ -n "$ver" ]]; then
        dbpath="$MOLE_PACMAN_DBPATH"
        desc="$dbpath/local/$pkg-$ver/desc"
        [[ -r "$desc" ]] && base=$(awk '/^%BASE%$/ { getline; print; exit }' "$desc" 2> /dev/null)
    fi
    base="${base:-$pkg}"
    mole_valid_package_name "$base" && printf '%s' "$base"
    return 0
}

# Leftovers by exact identifier, one per line: class<TAB>path
#   cache  rebuilt by the app, checked by default
#   data   settings and user data, unchecked by default
mole_app_leftovers() {
    local kind="$1" id="$2" desktop_ids="$3"
    local -a ids=("$id")
    local d
    IFS=',' read -ra extra <<< "$desktop_ids"
    for d in "${extra[@]}"; do
        [[ -n "$d" && "$d" != "$id" ]] && ids+=("$d")
    done

    local -A seen=()
    emit() {
        local class="$1" path="$2"
        [[ -n "${seen[$path]:-}" ]] && return 0
        [[ -e "$path" || -L "$path" ]] || return 0
        # Listed only when the Trash move would take it (tw93/Mole#2657).
        mole_path_is_plain_home_item "$path" || return 0
        seen[$path]=1
        printf '%s\t%s\n' "$class" "$path"
    }

    # A web app or terminal app launcher is only its launcher and icon
    # (mole_webapp_files): the program a TUI launcher starts is still
    # installed, so its config, dot folder, state and cache are not leftovers.
    # snap remove deletes the snap's data (~/snap/<name>) itself, after saving
    # a snapshot of it for 31 days (snap saved), so nothing is left to list.
    [[ "$kind" == orphan || "$kind" == webapp || "$kind" == tui || "$kind" == snap ]] && return 0
    if [[ "$kind" == flatpak ]]; then
        emit data "$HOME/.var/app/$id"
        # Permissions the user gave the app with flatpak override --user.
        emit data "$MOLE_DATA_HOME/flatpak/overrides/$id"
        return 0
    fi
    for d in "${ids[@]}"; do
        [[ "$d" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]] || continue
        mole_shared_leftover_name "$d" && continue
        emit cache "$MOLE_CACHE_HOME/$d"
        emit cache "$MOLE_CONFIG_HOME/autostart/$d.desktop"
        emit data "$MOLE_CONFIG_HOME/$d"
        emit data "$MOLE_DATA_HOME/$d"
        emit data "$MOLE_STATE_HOME/$d"
        emit data "$HOME/.$d"
        emit data "$MOLE_CONFIG_HOME/systemd/user/$d.service"
        emit data "$MOLE_CONFIG_HOME/systemd/user/$d.timer"
        emit data "$MOLE_CONFIG_HOME/systemd/user/$d.socket"
        [[ "$kind" == appimage ]] || emit cache "$MOLE_DATA_HOME/applications/$d.desktop"
    done
    # xdg-ninja rows first, so their class wins over the alias table's data.
    local class
    while IFS=$'\t' read -r class d; do
        [[ -n "$d" ]] && emit "$class" "$d"
    done < <(mole_app_xdg_ninja_paths "$id")
    while IFS= read -r d; do
        [[ -n "$d" ]] && emit data "$d"
    done < <(mole_app_alias_paths "$id" "$kind")
    if [[ "$kind" == aur ]]; then
        local base
        base=$(mole_pkgbase "$id")
        if [[ -n "$base" ]]; then
            # Build folders of the AUR helpers, only when they hold a
            # PKGBUILD: a folder of that name without one is not a build.
            [[ -f "$MOLE_CACHE_HOME/yay/$base/PKGBUILD" ]] && emit cache "$MOLE_CACHE_HOME/yay/$base"
            [[ -f "$MOLE_CACHE_HOME/paru/clone/$base/PKGBUILD" ]] && emit cache "$MOLE_CACHE_HOME/paru/clone/$base"
        fi
    fi
    return 0
}

# Data that --with-data still leaves unselected (they are listed, never
# preselected): browser and mail profiles hold passwords, history,
# extensions and mail; Spotify keeps its offline music under ~/.cache.
# Prints the reason when it holds a path back.
mole_leftover_holdback() {
    local c="$MOLE_CONFIG_HOME" v="$HOME/.var/app"
    case "$1" in
        "$c/chromium" | "$c/google-chrome" | "$c/google-chrome-"* | "$c/BraveSoftware" | "$c/vivaldi" | "$c/vivaldi-"* | \
            "$c/microsoft-edge" | "$c/microsoft-edge-"* | "$HOME/.mozilla" | "$c/mozilla" | "$HOME/.zen" | "$c/zen" | \
            "$c/opera" | "$c/opera-"* | "$c/yandex-browser" | "$c/yandex-browser-"* | "$c/cromite" | \
            "$c/helium" | "$c/net.imput.helium" | \
            "$HOME/.librewolf" | "$c/librewolf")
            echo "browser profile"
            return 0
            ;;
        "$HOME/.thunderbird" | "$c/thunderbird" | "$v/org.mozilla.Thunderbird")
            echo "mail profile"
            return 0
            ;;
        "$v/org.mozilla.firefox" | "$v/org.chromium.Chromium" | "$v/com.google.Chrome" | \
            "$v/com.brave.Browser" | "$v/com.vivaldi.Vivaldi" | "$v/com.microsoft.Edge" | "$v/app.zen_browser.zen" | \
            "$v/io.gitlab.librewolf-community")
            echo "browser profile"
            return 0
            ;;
        "$MOLE_CACHE_HOME/spotify" | "$v/com.spotify.Client")
            echo "offline music"
            return 0
            ;;
        # Model stores are never touched unless the user picks them in a
        # review list (AGENTS.md); an app id of the same name must not turn
        # one into a preselected cache row.
        "$HOME/.ollama" | "$MOLE_CACHE_HOME/huggingface" | "$MOLE_CACHE_HOME/lm-studio")
            echo "model store"
            return 0
            ;;
        # Flatpak Steam keeps its steamapps library and Bottles its Wine
        # bottles inside the sandbox home; Boxes keeps its disk images there.
        # Native Bottles and Boxes keep the same in ~/.local/share/<name>.
        "$v/com.valvesoftware.Steam" | "$v/com.usebottles.bottles" | "$MOLE_DATA_HOME/bottles")
            echo "game library"
            return 0
            ;;
        "$v/org.gnome.Boxes" | "$MOLE_DATA_HOME/gnome-boxes")
            echo "virtual machines"
            return 0
            ;;
        # Messages and keys that exist only on this computer: Viber's synced
        # history, Signal's and Session's local-only messages, Element's
        # end-to-end keys, Jami's account. Telegram, Discord and Slack keep
        # theirs on the server.
        "$HOME/.ViberPC" | "$v/com.viber.Viber" | "$c/Signal" | "$v/org.signal.Signal" | \
            "$c/Element" | "$v/im.riot.Riot" | "$c/Session" | "$v/network.loki.Session" | \
            "$MOLE_DATA_HOME/jami" | "$v/net.jami.Jami")
            echo "chat history"
            return 0
            ;;
        "$v/net.waterfox.waterfox" | "$v/one.ablaze.floorp" | "$v/net.mullvad.MullvadBrowser" | \
            "$v/org.torproject.torbrowser-launcher" | "$v/com.github.Eloston.UngoogledChromium" | \
            "$v/io.github.ungoogled_software.ungoogled_chromium" | "$v/com.opera.Opera" | "$v/ru.yandex.Browser" | \
            "$v/net.imput.helium")
            echo "browser profile"
            return 0
            ;;
    esac
    # Other Gecko and Chromium family browsers, in ~/.config, ~/.<name> and
    # ~/.local/share forms.
    local n
    for n in waterfox floorp librewolf mullvad-browser tor-browser torbrowser palemoon \
        "moonchild productions" seamonkey icecat thorium ungoogled-chromium; do
        case "$1" in
            "$c/$n" | "$HOME/.$n" | "$MOLE_DATA_HOME/$n")
                echo "browser profile"
                return 0
                ;;
        esac
    done
    return 1
}
