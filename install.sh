#!/usr/bin/env bash
# Automatic Artix Linux installer (OpenRC / runit / dinit / s6)
# UEFI, GPT, ext4 or btrfs, GRUB, kernel choice, swap file,
# GPU drivers, optional dual boot, selectable desktop(s) + login manager,
# reviewable package list.
# Ported from the Arch installer; works from any Artix live ISO.
set -Eeuo pipefail
 
# ───────────────────────── Colors & helpers ─────────────────────────
if [[ -t 1 ]]; then
    RED=$'\e[1;31m'; GREEN=$'\e[1;32m'; YELLOW=$'\e[1;33m'
    BLUE=$'\e[1;34m'; MAGENTA=$'\e[1;35m'; CYAN=$'\e[1;36m'
    BOLD=$'\e[1m'; DIM=$'\e[2m'; RESET=$'\e[0m'
else
    RED=""; GREEN=""; YELLOW=""; BLUE=""; MAGENTA=""; CYAN=""; BOLD=""; DIM=""; RESET=""
fi
 
STEP=0
TOTAL_STEPS=11
 
banner() {
    printf '%s' "$CYAN"
    cat <<'ART'
     _        _   _        ___           _        _ _
    / \   _ __| |_(_)_  __ |_ _|_ __  ___| |_ __ _| | | ___ _ __
   / _ \ | '__| __| \ \/ /  | || '_ \/ __| __/ _` | | |/ _ \ '__|
  / ___ \| |  | |_| |>  <   | || | | \__ \ || (_| | | |  __/ |
 /_/   \_\_|   \__|_/_/\_\ |___|_| |_|___/\__\__,_|_|_|\___|_|
ART
    printf '%s' "$RESET"
    printf '%*s%sBuilt by %sPerz%s\n\n' 40 "" "$DIM" "$BOLD$BLUE" "$RESET"
}
 
step()    { STEP=$((STEP + 1)); printf '\n%s[%d/%d]%s %s%s%s\n' "$MAGENTA" "$STEP" "$TOTAL_STEPS" "$RESET" "$BOLD" "$*" "$RESET"; }
info()    { printf '%s::%s %s\n' "$BLUE" "$RESET" "$*"; }
ok()      { printf '%s✔%s  %s\n' "$GREEN" "$RESET" "$*"; }
warn()    { printf '%s!%s  %s\n' "$YELLOW" "$RESET" "$*"; }
err()     { printf '%s✘%s  %s\n' "$RED" "$RESET" "$*" >&2; }
die()     { err "$*"; exit 1; }
ask()     { printf '%s?%s  %s' "$CYAN" "$RESET" "$1"; }
 
trap 'err "Failed at line $LINENO: $BASH_COMMAND"' ERR
trap 'unset USER_PASS USER_PASS_CONFIRM ROOT_PASS ROOT_PASS_CONFIRM 2>/dev/null || true' EXIT
 
# in_list NEEDLE ITEM...  → success if NEEDLE is one of the items
in_list() {
    local needle="$1" item
    shift
    for item in "$@"; do
        if [[ "$item" == "$needle" ]]; then return 0; fi
    done
    return 1
}
 
# choose "Title" DEFAULT_NUMBER OUTPUT_VAR "option 1" "option 2" ...
# Prints a numbered menu and stores the chosen number (1-based) in OUTPUT_VAR.
choose() {
    local title="$1" default="$2" out="$3"
    shift 3
    local opts=("$@") i mark pick
    echo ""
    printf '%s%s%s\n' "$BOLD" "$title" "$RESET"
    for i in "${!opts[@]}"; do
        mark=""
        if (( i + 1 == default )); then mark=" ${GREEN}(default)${RESET}"; fi
        printf '  %s%d)%s %s%s\n' "$YELLOW" "$((i + 1))" "$RESET" "${opts[$i]}" "$mark"
    done
    while true; do
        ask "Enter choice [1-${#opts[@]}] [${default}]: "
        read -r pick
        pick="${pick:-$default}"
        if [[ "$pick" =~ ^[0-9]+$ ]] && (( 10#$pick >= 1 && 10#$pick <= ${#opts[@]} )); then
            printf -v "$out" '%d' "$((10#$pick))"
            return
        fi
        err "Invalid choice."
    done
}
 
# Size of the largest unallocated block on a disk, in GiB
free_gib() {
    local ss first last
    ss=$(blockdev --getss "$1")
    first=$(sgdisk -F "$1" | tail -n1)
    last=$(sgdisk -E "$1" | tail -n1)
    echo $(( (last - first + 1) * ss / 1073741824 ))
}
 
# Artix has no systemd-detect-virt, so look at the firmware strings instead
detect_virt() {
    local v p
    v=$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null || true)
    p=$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)
    case "$v $p" in
        *QEMU*|*KVM*|*"Red Hat"*)       echo kvm ;;
        *VMware*)                       echo vmware ;;
        *innotek*|*VirtualBox*)         echo oracle ;;
    esac
}
 
# Package lists (global PACKAGES array)
PACKAGES=()
pkg_exists() { pacman -Si -- "$1" &>/dev/null || pacman -Sg -- "$1" &>/dev/null; }
 
# Adds packages that exist in the enabled repos; warns about (and skips) the rest
add_pkgs() {
    local p
    for p in "$@"; do
        if in_list "$p" "${PACKAGES[@]}"; then continue; fi
        if pkg_exists "$p"; then
            PACKAGES+=("$p")
        else
            warn "Skipping '$p' (not found in the Artix repositories)."
        fi
    done
}
 
# Adds the init-specific service package for something, e.g. networkmanager -> networkmanager-openrc
add_svc_pkg() {
    local p="$1-$INIT"
    if pkg_exists "$p"; then
        add_pkgs "$p"
    else
        warn "No $INIT service package ($p) found, so $1 may need to be enabled by hand."
    fi
}
 
show_packages() {
    local i n=${#PACKAGES[@]}
    printf '\n%sPackages to install (%d):%s\n' "$BOLD" "$n" "$RESET"
    for i in "${!PACKAGES[@]}"; do
        printf '  %s%3d)%s %-26s' "$YELLOW" "$((i + 1))" "$RESET" "${PACKAGES[$i]}"
        if (( (i + 1) % 3 == 0 )); then echo ""; fi
    done
    if (( n % 3 != 0 )); then echo ""; fi
}
 
review_packages() {
    local choice input tok p
    local -a drop new
    while true; do
        show_packages
        echo ""
        ask "[c] continue   [a] add packages   [r] remove packages   (Enter = continue): "
        read -r choice
        case "${choice,,}" in
            ""|c)
                break
                ;;
            a)
                ask "Packages to add (space-separated): "
                read -r input
                for tok in $input; do
                    if in_list "$tok" "${PACKAGES[@]}"; then
                        warn "$tok is already in the list."
                    elif pkg_exists "$tok"; then
                        PACKAGES+=("$tok")
                        ok "Added $tok"
                    else
                        warn "'$tok' not found in the enabled repositories (AUR packages can't be installed here)."
                    fi
                done
                ;;
            r)
                ask "Numbers or names to remove (space-separated): "
                read -r input
                drop=()
                for tok in $input; do
                    if [[ "$tok" =~ ^[0-9]+$ ]] && (( 10#$tok >= 1 && 10#$tok <= ${#PACKAGES[@]} )); then
                        drop+=("${PACKAGES[$((10#$tok - 1))]}")
                    else
                        if ! in_list "$tok" "${PACKAGES[@]}"; then warn "'$tok' isn't in the list."; fi
                        drop+=("$tok")
                    fi
                done
                new=()
                for p in "${PACKAGES[@]}"; do
                    if in_list "$p" "${drop[@]}"; then
                        if in_list "$p" "${PROTECTED[@]}"; then
                            warn "Keeping $p (required for a bootable system)."
                            new+=("$p")
                        else
                            info "Removed $p"
                        fi
                    else
                        new+=("$p")
                    fi
                done
                PACKAGES=("${new[@]}")
                ;;
            *)
                err "Please enter c, a or r."
                ;;
        esac
    done
}
 
# ───────────────────────── Pre-flight checks ─────────────────────────
banner
 
[[ $EUID -eq 0 ]]                  || die "Run this script as root."
[[ -d /sys/firmware/efi/efivars ]] || die "Not booted in UEFI mode. This script only supports UEFI."
 
for tool in basestrap fstabgen artix-chroot sgdisk partprobe lsblk blockdev mkfs.fat mkfs.ext4; do
    command -v "$tool" &>/dev/null || die "Missing tool: $tool (run this from an Artix live ISO)."
done
 
info "Checking internet connection..."
ping -c 1 -W 3 artixlinux.org &>/dev/null || die "No internet connection. Connect first (nmcli / connmanctl) and try again."
ok "Online"
 
# ───────────────────────── Drive selection ─────────────────────────
step "Select target drive & install mode"
 
mapfile -t DISKS < <(lsblk -dpnro NAME,TYPE | awk '$2=="disk"{print $1}')
[[ ${#DISKS[@]} -gt 0 ]] || die "No disks found."
 
echo ""
for i in "${!DISKS[@]}"; do
    d="${DISKS[$i]}"
    size=$(lsblk -dnro SIZE "$d")
    model=$(lsblk -dno MODEL "$d" | sed 's/[[:space:]]*$//')
    printf '  %s%d)%s %s%-16s%s %s%-8s%s %s\n' \
        "$YELLOW" "$((i + 1))" "$RESET" "$BOLD" "$d" "$RESET" "$GREEN" "$size" "$RESET" "${model:-unknown}"
done
echo ""
 
while true; do
    ask "Enter choice [1-${#DISKS[@]}]: "
    read -r CHOICE
    if [[ "$CHOICE" =~ ^[0-9]+$ ]] && (( CHOICE >= 1 && CHOICE <= ${#DISKS[@]} )); then
        DISK="${DISKS[$((CHOICE - 1))]}"
        break
    fi
    err "Invalid choice."
done
ok "Selected ${BOLD}$DISK${RESET}"
 
choose "Installation mode" 1 MODE_CHOICE \
    "Erase entire disk ${DIM}(wipes everything on it)${RESET}" \
    "Dual boot ${DIM}(keep existing partitions, install into free space)${RESET}"
 
DUAL_BOOT=0
if (( MODE_CHOICE == 2 )); then DUAL_BOOT=1; fi
 
if (( DUAL_BOOT )); then
    [[ "$(lsblk -dnro PTTYPE "$DISK")" == "gpt" ]] \
        || die "Dual boot needs a GPT-partitioned disk, and $DISK isn't one."
 
    echo ""
    lsblk -o NAME,SIZE,FSTYPE,LABEL,PARTTYPENAME "$DISK"
    echo ""
 
    # Reuse the existing EFI System Partition (never format it, that would break the other OS)
    mapfile -t ESPS < <(lsblk -nrpo NAME,PARTTYPE "$DISK" | awk 'tolower($2)=="c12a7328-f81f-11d2-ba4b-00a0c93ec93b"{print $1}')
    (( ${#ESPS[@]} > 0 )) || die "No EFI System Partition found on $DISK. Pick the disk your other OS boots from, or use 'Erase entire disk'."
    if (( ${#ESPS[@]} == 1 )); then
        EFI_PART="${ESPS[0]}"
    else
        choose "Which EFI System Partition should GRUB use?" 1 ESP_CHOICE "${ESPS[@]}"
        EFI_PART="${ESPS[$((ESP_CHOICE - 1))]}"
    fi
    ok "Will reuse ${BOLD}$EFI_PART${RESET} as the EFI partition"
 
    FREE_GIB=$(free_gib "$DISK")
    (( FREE_GIB >= 20 )) || die "Only ${FREE_GIB} GiB of unallocated space on $DISK (need at least 20). Shrink a partition first (Windows: Disk Management → Shrink Volume), then run this again."
    info "Largest unallocated block: ${BOLD}${FREE_GIB} GiB${RESET}"
 
    while true; do
        ask "Size for Artix in GiB [20-${FREE_GIB}, Enter = all free space]: "
        read -r ROOT_GIB
        if [[ -z "$ROOT_GIB" ]]; then
            ROOT_GIB="$FREE_GIB"; ROOT_END="0"; break
        fi
        if [[ "$ROOT_GIB" =~ ^[0-9]+$ ]] && (( 10#$ROOT_GIB >= 20 && 10#$ROOT_GIB <= FREE_GIB )); then
            ROOT_GIB=$((10#$ROOT_GIB)); ROOT_END="+${ROOT_GIB}G"; break
        fi
        err "Enter a whole number between 20 and ${FREE_GIB}."
    done
    warn "Turn off Windows Fast Startup (and suspend BitLocker) first, or Windows may not be detected."
else
    # nvme0n1 / mmcblk0 need a "p" before the partition number
    if [[ "$DISK" =~ [0-9]$ ]]; then PART_PREFIX="${DISK}p"; else PART_PREFIX="$DISK"; fi
    EFI_PART="${PART_PREFIX}1"
    ROOT_PART="${PART_PREFIX}2"
fi
 
# ───────────────────────── Init system ─────────────────────────
step "Select init system"
 
# Artix lets you pick the init; the packages and how services get enabled depend on it.
# You can install any of these from any Artix live ISO.
INITS=(openrc runit dinit s6)
choose "Init system" 3 INIT_CHOICE \
    "OpenRC  ${DIM}(classic and best documented, easiest if you're new)${RESET}" \
    "runit   ${DIM}(tiny and fast, services are simple scripts)${RESET}" \
    "dinit   ${DIM}(supervision + dependencies, one tool: dinitctl)${RESET}" \
    "s6      ${DIM}(most powerful, most complex)${RESET}"
INIT="${INITS[$((INIT_CHOICE - 1))]}"
case "$INIT" in
    openrc) INIT_BASE=(openrc) ;;
    runit)  INIT_BASE=(runit) ;;
    dinit)  INIT_BASE=(dinit) ;;
    s6)     INIT_BASE=(s6-base) ;;
esac
if [[ "$INIT" == "s6" ]]; then
    warn "s6 is the least beginner-friendly init. If a service doesn't start, check the Artix wiki."
fi
ok "Init system: ${BOLD}${INIT}${RESET}"
 
# ───────────────────────── System configuration ─────────────────────────
step "System configuration"
 
ask "Hostname [Artix]: "; read -r HOSTNAME; HOSTNAME="${HOSTNAME:-Artix}"
 
while true; do
    ask "Timezone [America/Toronto] (type 'list' to browse): "
    read -r TIMEZONE
    TIMEZONE="${TIMEZONE:-America/Toronto}"
    if [[ "$TIMEZONE" == "list" ]]; then
        (cd /usr/share/zoneinfo && find . -type f ! -path './posix/*' ! -path './right/*' \
            | sed 's|^\./||' | grep -E '^[A-Z]' | sort) | less || true
        continue
    fi
    if [[ -f "/usr/share/zoneinfo/$TIMEZONE" ]]; then break; fi
    err "Invalid timezone: $TIMEZONE"
done
 
while true; do
    ask "Locale [en_CA.UTF-8]: "
    read -r LOCALE
    LOCALE="${LOCALE:-en_CA.UTF-8}"
    if grep -q "^#\?$LOCALE " /etc/locale.gen; then break; fi
    err "Invalid locale: $LOCALE"
done
 
# No localectl on Artix, so list the keymaps straight from kbd's data files
KEYMAPS_ALL=$(find /usr/share/kbd/keymaps -type f -name '*.map.gz' -printf '%f\n' 2>/dev/null \
    | sed 's/\.map\.gz$//' | sort -u || true)
while true; do
    ask "Keyboard layout [us] (type 'list' to browse): "
    read -r KEYMAP
    KEYMAP="${KEYMAP:-us}"
    if [[ "$KEYMAP" == "list" ]]; then
        printf '%s\n' "$KEYMAPS_ALL" | less || true
        continue
    fi
    if [[ -z "$KEYMAPS_ALL" ]] || grep -qxF -- "$KEYMAP" <<<"$KEYMAPS_ALL"; then break; fi
    err "Unknown keyboard layout: $KEYMAP"
done
# Apply it now so the passwords below are typed with the layout you picked
if loadkeys "$KEYMAP" 2>/dev/null; then
    ok "Keyboard layout ${BOLD}$KEYMAP${RESET} applied to this session"
else
    warn "Couldn't apply $KEYMAP to this session (it will still be set on the installed system)."
fi
 
ask "Username: "; read -r USERNAME
while [[ ! "$USERNAME" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; do
    err "Invalid username (lowercase letters, digits, - and _ only)."
    ask "Username: "; read -r USERNAME
done
 
read_password() {  # $1 = label, $2 = output variable name
    local pass confirm
    while true; do
        printf '%s?%s  Enter password for %s: ' "$CYAN" "$RESET" "$1"; read -rs pass; echo ""
        printf '%s?%s  Confirm password for %s: ' "$CYAN" "$RESET" "$1"; read -rs confirm; echo ""
        if [[ -n "$pass" && "$pass" == "$confirm" ]]; then
            printf -v "$2" '%s' "$pass"
            return
        fi
        err "Passwords do not match or are empty. Try again."
    done
}
 
read_password "$USERNAME" USER_PASS
read_password "root" ROOT_PASS
 
# ───────────────────────── Desktop & login manager ─────────────────────────
step "Select desktop environment(s) and login manager"
 
# Add or remove desktops here: key, label, and the packages each one needs.
DE_KEYS=(plasma gnome xfce cinnamon mate lxqt budgie i3 sway hyprland niri)
 
# Window managers that only run on Wayland (LightDM and LXDM can't start these)
WAYLAND_ONLY=(sway hyprland niri)
 
declare -A DE_LABEL=(
    [plasma]="KDE Plasma"
    [gnome]="GNOME"
    [xfce]="XFCE"
    [cinnamon]="Cinnamon"
    [mate]="MATE"
    [lxqt]="LXQt"
    [budgie]="Budgie"
    [i3]="i3 (tiling window manager, X11)"
    [sway]="Sway (tiling window manager, Wayland)"
    [hyprland]="Hyprland (tiling window manager, Wayland)"
    [niri]="niri (scrollable-tiling window manager, Wayland)"
)
 
declare -A DE_PKGS=(
    [plasma]="plasma konsole kate dolphin"
    [gnome]="gnome gnome-tweaks"
    [xfce]="xorg-server xfce4 xfce4-goodies"
    [cinnamon]="xorg-server cinnamon nemo-fileroller gnome-terminal"
    [mate]="xorg-server mate mate-extra"
    [lxqt]="xorg-server lxqt"
    [budgie]="xorg-server budgie gnome-terminal nautilus"
    [i3]="xorg-server xorg-xinit i3-wm i3status i3lock dmenu xterm"
    [sway]="sway swaybg swaylock swayidle foot wmenu waybar xdg-desktop-portal-wlr"
    [hyprland]="hyprland kitty wofi waybar xdg-desktop-portal-hyprland polkit-kde-agent qt5-wayland qt6-wayland"
    [niri]="niri alacritty fuzzel waybar xdg-desktop-portal-gnome xdg-desktop-portal-gtk polkit-gnome"
)
 
# Login managers: key order matches the menu numbers below.
DM_KEYS=(gdm sddm lightdm lxdm)
 
declare -A DM_LABEL=(
    [gdm]="GDM      (GNOME's login manager)"
    [sddm]="SDDM     (KDE's login manager)"
    [lightdm]="LightDM  (lightweight, works with any desktop)"
    [lxdm]="LXDM     (minimal, X11 only)"
)
 
declare -A DM_PKGS=(
    [gdm]="gdm"
    [sddm]="sddm"
    [lightdm]="lightdm lightdm-gtk-greeter"
    [lxdm]="lxdm"
)
 
echo ""
printf '%sDesktop environments & window managers%s\n' "$BOLD" "$RESET"
for i in "${!DE_KEYS[@]}"; do
    printf '  %s%d)%s %s\n' "$YELLOW" "$((i + 1))" "$RESET" "${DE_LABEL[${DE_KEYS[$i]}]}"
done
printf '  %s0)%s %s\n' "$YELLOW" "$RESET" "None (command-line only)"
echo ""
 
SELECTED_DES=()
while true; do
    ask "Choose one or more, e.g. 1 3 (or 0 for none) [1]: "
    read -r DE_INPUT
    DE_INPUT="${DE_INPUT:-1}"
    DE_INPUT="${DE_INPUT//,/ }"
 
    SELECTED_DES=()
    declare -A SEEN=()
    valid=true
    [[ -n "${DE_INPUT//[[:space:]]/}" ]] || valid=false
 
    for n in $DE_INPUT; do
        if [[ "$n" == "0" ]]; then
            # "0" is only valid on its own
            [[ "$DE_INPUT" =~ ^[[:space:]]*0[[:space:]]*$ ]] || valid=false
        elif [[ "$n" =~ ^[0-9]+$ ]] && (( 10#$n >= 1 && 10#$n <= ${#DE_KEYS[@]} )); then
            key="${DE_KEYS[$((10#$n - 1))]}"
            if [[ -z "${SEEN[$key]:-}" ]]; then
                SEEN[$key]=1
                SELECTED_DES+=("$key")
            fi
        else
            valid=false
        fi
    done
    unset SEEN
 
    if $valid; then break; fi
    err "Invalid selection."
done
 
DM="none"
DM_SERVICE=""
DE_SUMMARY="None (command-line only)"
 
if (( ${#SELECTED_DES[@]} > 0 )); then
    names=()
    for key in "${SELECTED_DES[@]}"; do names+=("${DE_LABEL[$key]}"); done
    DE_SUMMARY="${names[0]}"
    for name in "${names[@]:1}"; do DE_SUMMARY+=", $name"; done
 
    DM_DEFAULT=1   # GDM is the default login manager
    NONE_NUM=$(( ${#DM_KEYS[@]} + 1 ))
 
    echo ""
    printf '%sLogin manager%s\n' "$BOLD" "$RESET"
    for i in "${!DM_KEYS[@]}"; do
        mark=""
        if (( i + 1 == DM_DEFAULT )); then mark=" ${GREEN}(default)${RESET}"; fi
        printf '  %s%d)%s %s%s\n' "$YELLOW" "$((i + 1))" "$RESET" "${DM_LABEL[${DM_KEYS[$i]}]}" "$mark"
    done
    printf '  %s%d)%s %s\n' "$YELLOW" "$NONE_NUM" "$RESET" "None (log in on the console and start the desktop manually)"
    echo ""
 
    while true; do
        ask "Enter choice [1-${NONE_NUM}] [${DM_DEFAULT}]: "
        read -r DM_CHOICE
        DM_CHOICE="${DM_CHOICE:-$DM_DEFAULT}"
        if [[ "$DM_CHOICE" =~ ^[0-9]+$ ]] && (( 10#$DM_CHOICE >= 1 && 10#$DM_CHOICE <= NONE_NUM )); then
            if (( 10#$DM_CHOICE == NONE_NUM )); then
                DM="none"
            else
                DM="${DM_KEYS[$((10#$DM_CHOICE - 1))]}"
                DM_SERVICE="$DM"
            fi
            break
        fi
        err "Invalid choice."
    done
 
    # Wayland-only sessions won't show up in LightDM / LXDM
    if [[ "$DM" == "lightdm" || "$DM" == "lxdm" ]]; then
        for key in "${SELECTED_DES[@]}"; do
            for wl in "${WAYLAND_ONLY[@]}"; do
                if [[ "$key" == "$wl" ]]; then
                    warn "${DE_LABEL[$key]} is Wayland-only and may not start from ${DM}. SDDM or GDM is safer."
                fi
            done
        done
    fi
fi
 
if [[ "$DM" == "none" ]]; then DM_SUMMARY="None"; else DM_SUMMARY="${DM_LABEL[$DM]%% *}"; fi
ok "Desktop(s): ${BOLD}${DE_SUMMARY}${RESET}  |  Login manager: ${BOLD}${DM_SUMMARY}${RESET}"
 
# ───────────────────────── Kernel, filesystem, swap & graphics ─────────────────────────
step "Kernel, filesystem, swap & graphics"
 
# Default is option 1 = the regular "linux" kernel. All four are in the Artix repos.
KERNELS=(linux linux-lts linux-zen linux-hardened)
choose "Kernel" 1 KERNEL_CHOICE \
    "linux           ${DIM}(stable)${RESET}" \
    "linux-lts       ${DIM}(long-term support, most conservative)${RESET}" \
    "linux-zen       ${DIM}(tuned for desktop responsiveness)${RESET}" \
    "linux-hardened  ${DIM}(security-focused)${RESET}"
KERNEL="${KERNELS[$((KERNEL_CHOICE - 1))]}"
 
choose "Filesystem" 1 FS_CHOICE \
    "ext4   ${DIM}(simple and rock solid)${RESET}" \
    "btrfs  ${DIM}(subvolumes + zstd compression, snapshot-ready)${RESET}"
FS="ext4"
if (( FS_CHOICE == 2 )); then FS="btrfs"; fi
 
# --- Swap (a swap file inside the root filesystem) ---
if (( DUAL_BOOT )); then
    SWAP_MAX=$(( ROOT_GIB - 15 ))
else
    SWAP_MAX=$(( $(blockdev --getsize64 "$DISK") / 1073741824 - 15 ))
fi
if (( SWAP_MAX > 128 )); then SWAP_MAX=128; fi
if (( SWAP_MAX < 0 ));   then SWAP_MAX=0;   fi
SWAP_DEF=$(( SWAP_MAX < 4 ? SWAP_MAX : 4 ))
 
echo ""
while true; do
    ask "Swap file size in GB [${SWAP_DEF}] (0 = no swap, max ${SWAP_MAX}): "
    read -r SWAP_GB
    SWAP_GB="${SWAP_GB:-$SWAP_DEF}"
    if [[ "$SWAP_GB" =~ ^[0-9]+$ ]] && (( 10#$SWAP_GB <= SWAP_MAX )); then
        SWAP_GB=$((10#$SWAP_GB))
        break
    fi
    err "Enter a whole number between 0 and ${SWAP_MAX}."
done
SWAP_FSTAB=""
if (( SWAP_GB > 0 )); then SWAP_SUMMARY="${SWAP_GB} GB swap file"; else SWAP_SUMMARY="None"; fi
 
# --- Graphics drivers ---
GPU_PKGS=()
GPU_SUMMARY="Generic (Mesa)"
GPU_INFO=""
if command -v lspci &>/dev/null; then
    GPU_INFO=$(lspci -nn | grep -Ei 'vga|3d controller|display controller' || true)
fi
 
GPU_VENDORS=()
if grep -qi 'nvidia' <<<"$GPU_INFO"; then GPU_VENDORS+=(nvidia); fi
if grep -Eqi 'Advanced Micro Devices|\bAMD\b|\bATI\b|Radeon' <<<"$GPU_INFO"; then GPU_VENDORS+=(amd); fi
if grep -qi 'intel' <<<"$GPU_INFO"; then GPU_VENDORS+=(intel); fi
 
echo ""
printf '%sGraphics%s\n' "$BOLD" "$RESET"
if (( ${#GPU_VENDORS[@]} == 0 )); then
    info "No known GPU detected (virtual machine?). Using generic Mesa drivers."
else
    while IFS= read -r line; do
        [[ -n "$line" ]] && info "Detected: ${line#*: }"
    done <<<"$GPU_INFO"
 
    ask "Install drivers for the detected GPU(s)? [Y/n]: "
    read -r GPU_YN
    if [[ ! "$GPU_YN" =~ ^[Nn]$ ]]; then
        gpu_names=()
        for v in "${GPU_VENDORS[@]}"; do
            case "$v" in
                intel)
                    GPU_PKGS+=(mesa vulkan-intel intel-media-driver)
                    gpu_names+=("Intel")
                    ;;
                amd)
                    GPU_PKGS+=(mesa vulkan-radeon)
                    gpu_names+=("AMD")
                    ;;
                nvidia)
                    choose "NVIDIA driver" 1 NV_CHOICE \
                        "nvidia-open  ${DIM}(NVIDIA open kernel modules, GTX 16xx / RTX 20xx and newer)${RESET}" \
                        "nouveau      ${DIM}(open-source Mesa driver, for older cards, slower)${RESET}"
                    if (( NV_CHOICE == 1 )); then
                        case "$KERNEL" in
                            linux)     GPU_PKGS+=(nvidia-open nvidia-utils nvidia-settings) ;;
                            linux-lts) GPU_PKGS+=(nvidia-open-lts nvidia-utils nvidia-settings) ;;
                            *)         GPU_PKGS+=(nvidia-open-dkms "${KERNEL}-headers" nvidia-utils nvidia-settings) ;;
                        esac
                        gpu_names+=("NVIDIA (open)")
                    else
                        GPU_PKGS+=(mesa)
                        gpu_names+=("NVIDIA (nouveau)")
                    fi
                    ;;
            esac
        done
        GPU_SUMMARY="${gpu_names[0]}"
        for name in "${gpu_names[@]:1}"; do GPU_SUMMARY+=" + $name"; done
        if (( ${#GPU_VENDORS[@]} > 1 )); then
            info "Hybrid graphics detected. For GPU switching, add ${BOLD}nvidia-prime${RESET} in the package review."
        fi
    else
        GPU_SUMMARY="None (skipped)"
    fi
fi
 
# --- Virtual machine guest tools ---
VIRT_PKGS=()
EXTRA_SERVICES=()
case "$(detect_virt)" in
    kvm)    VIRT_PKGS=(qemu-guest-agent spice-vdagent);  EXTRA_SERVICES=(qemu-guest-agent spice-vdagentd) ;;
    vmware) VIRT_PKGS=(open-vm-tools);                   EXTRA_SERVICES=(vmtoolsd vmware-vmblock-fuse) ;;
    oracle) VIRT_PKGS=(virtualbox-guest-utils);          EXTRA_SERVICES=(vboxservice) ;;
esac
if (( ${#VIRT_PKGS[@]} > 0 )); then info "Virtual machine detected, adding guest tools: ${VIRT_PKGS[*]}"; fi
 
ok "Kernel: ${BOLD}${KERNEL}${RESET}  |  Filesystem: ${BOLD}${FS}${RESET}  |  Swap: ${BOLD}${SWAP_SUMMARY}${RESET}  |  Graphics: ${BOLD}${GPU_SUMMARY}${RESET}"
 
# ───────────────────────── Package review ─────────────────────────
step "Review packages"
 
info "Refreshing package databases..."
pacman -Sy --noconfirm >/dev/null
 
add_pkgs base "${INIT_BASE[@]}" "$KERNEL" mkinitcpio linux-firmware sof-firmware base-devel grub efibootmgr nano networkmanager
# Init-specific pieces: login/seat management, the message bus and NetworkManager's service files
add_pkgs elogind
add_svc_pkg elogind
add_svc_pkg dbus
add_svc_pkg networkmanager
if [[ "$FS" == "btrfs" ]]; then add_pkgs btrfs-progs; fi
if (( DUAL_BOOT )); then add_pkgs os-prober ntfs-3g; fi
 
# Install the right CPU microcode automatically
case "$(grep -m1 vendor_id /proc/cpuinfo | awk '{print $3}')" in
    GenuineIntel) add_pkgs intel-ucode; info "Intel CPU detected, adding intel-ucode" ;;
    AuthenticAMD) add_pkgs amd-ucode;   info "AMD CPU detected, adding amd-ucode" ;;
esac
 
add_pkgs "${GPU_PKGS[@]}" "${VIRT_PKGS[@]}"
# Service files for the VM guest tools (skipped quietly when the init has none)
for p in "${VIRT_PKGS[@]}"; do
    if pkg_exists "$p-$INIT"; then add_pkgs "$p-$INIT"; fi
done
 
if (( ${#SELECTED_DES[@]} > 0 )); then
    add_pkgs mesa firefox
    for key in "${SELECTED_DES[@]}"; do
        # shellcheck disable=SC2086
        add_pkgs ${DE_PKGS[$key]}
    done
fi
 
if [[ "$DM" != "none" ]]; then
    # shellcheck disable=SC2086
    add_pkgs ${DM_PKGS[$DM]}
    add_svc_pkg "$DM"
fi
 
# Can't be removed in the review (the system wouldn't boot or get online)
PROTECTED=(base "${INIT_BASE[@]}" "$KERNEL" linux-firmware grub efibootmgr networkmanager elogind)
for p in elogind dbus networkmanager; do
    if in_list "$p-$INIT" "${PACKAGES[@]}"; then PROTECTED+=("$p-$INIT"); fi
done
 
# Anything essential that got skipped as "not found" would make the install fail, so stop early
for p in base "${INIT_BASE[@]}" "$KERNEL" linux-firmware grub efibootmgr networkmanager; do
    in_list "$p" "${PACKAGES[@]}" || die "Essential package '$p' isn't available in the enabled repositories."
done
 
review_packages
 
# If the login manager package was removed, don't try to enable its service
if [[ -n "$DM_SERVICE" ]] && ! in_list "$DM_SERVICE" "${PACKAGES[@]}"; then
    warn "$DM_SERVICE was removed from the list, so no login manager will be enabled."
    DM="none"; DM_SERVICE=""; DM_SUMMARY="None"
fi
 
# ───────────────────────── Confirmation ─────────────────────────
if (( DUAL_BOOT )); then
    MODE_SUMMARY="Dual boot (new ${ROOT_GIB} GiB partition, reusing ${EFI_PART})"
else
    MODE_SUMMARY="Erase entire disk"
fi
 
echo ""
printf '%s┌──────────────── Summary ────────────────┐%s\n' "$YELLOW" "$RESET"
printf '  Disk:      %s%s%s\n' "$BOLD" "$DISK" "$RESET"
printf '  Mode:      %s\n' "$MODE_SUMMARY"
printf '  Init:      %s\n' "$INIT"
printf '  Hostname:  %s\n' "$HOSTNAME"
printf '  Timezone:  %s\n' "$TIMEZONE"
printf '  Locale:    %s\n' "$LOCALE"
printf '  Keyboard:  %s\n' "$KEYMAP"
printf '  User:      %s\n' "$USERNAME"
printf '  Kernel:    %s\n' "$KERNEL"
printf '  Filesystem:%s %s\n' "" "$FS"
printf '  Swap:      %s\n' "$SWAP_SUMMARY"
printf '  Graphics:  %s\n' "$GPU_SUMMARY"
printf '  Desktop:   %s\n' "$DE_SUMMARY"
printf '  Login mgr: %s\n' "$DM_SUMMARY"
printf '  Packages:  %d\n' "${#PACKAGES[@]}"
printf '%s└─────────────────────────────────────────┘%s\n' "$YELLOW" "$RESET"
echo ""
 
if (( DUAL_BOOT )); then
    printf '%sNOTE:%s A new partition will be created in free space on %s%s%s. Existing partitions are kept, but back up anything important first.\n' \
        "$YELLOW" "$RESET" "$BOLD" "$DISK" "$RESET"
    ask "Type 'yes' to continue: "
    read -r CONFIRM
    [[ "$CONFIRM" == "yes" ]] || die "Aborting."
else
    printf '%sWARNING:%s ALL DATA on %s%s%s will be %sERASED%s.\n' "$RED" "$RESET" "$BOLD" "$DISK" "$RESET" "$RED" "$RESET"
    ask "Type the disk name (${DISK}) to confirm: "
    read -r CONFIRM
    [[ "$CONFIRM" == "$DISK" ]] || die "Confirmation did not match. Aborting."
fi
 
# ───────────────────────── Partitioning ─────────────────────────
step "Partitioning $DISK"
 
# No timedatectl on Artix; sync the clock with ntpd if the live ISO has it (not required)
if command -v ntpd &>/dev/null; then timeout 20 ntpd -qg &>/dev/null || true; fi
swapoff -a || true
umount -R /mnt 2>/dev/null || true
 
if (( DUAL_BOOT )); then
    before=$(lsblk -nrpo NAME "$DISK" | sort)
    sgdisk -n "0:0:${ROOT_END}" -t 0:8300 -c 0:"ARTIX" "$DISK" >/dev/null
    partprobe "$DISK"
    udevadm settle
    ROOT_PART=$(comm -13 <(printf '%s\n' "$before") <(lsblk -nrpo NAME "$DISK" | sort))
    [[ -b "$ROOT_PART" ]] || die "Couldn't find the newly created root partition."
    ok "Created ${ROOT_GIB} GiB root partition ($ROOT_PART), reusing $EFI_PART for GRUB"
else
    sgdisk --zap-all "$DISK" >/dev/null
    sgdisk -n 1:0:+512M -t 1:ef00 -c 1:"EFI"  "$DISK" >/dev/null
    sgdisk -n 2:0:0     -t 2:8300 -c 2:"ROOT" "$DISK" >/dev/null
    partprobe "$DISK"
    udevadm settle
    ok "Created EFI (512M) and ROOT partitions"
fi
 
step "Formatting & mounting"
 
if (( ! DUAL_BOOT )); then
    mkfs.fat -F32 "$EFI_PART" >/dev/null
fi
 
if [[ "$FS" == "btrfs" ]]; then
    mkfs.btrfs -f -q -L ARTIX "$ROOT_PART"
    mount "$ROOT_PART" /mnt
    SUBVOLS=(@ @home @log @pkg @snapshots)
    if (( SWAP_GB > 0 )); then SUBVOLS+=(@swap); fi
    for sv in "${SUBVOLS[@]}"; do
        btrfs subvolume create "/mnt/$sv" >/dev/null
    done
    umount /mnt
 
    BTRFS_OPTS="noatime,compress=zstd"
    mount -o "${BTRFS_OPTS},subvol=@" "$ROOT_PART" /mnt
    mkdir -p /mnt/home /mnt/var/log /mnt/var/cache/pacman/pkg /mnt/.snapshots
    mount -o "${BTRFS_OPTS},subvol=@home"      "$ROOT_PART" /mnt/home
    mount -o "${BTRFS_OPTS},subvol=@log"       "$ROOT_PART" /mnt/var/log
    mount -o "${BTRFS_OPTS},subvol=@pkg"       "$ROOT_PART" /mnt/var/cache/pacman/pkg
    mount -o "${BTRFS_OPTS},subvol=@snapshots" "$ROOT_PART" /mnt/.snapshots
    if (( SWAP_GB > 0 )); then
        # Swap files on btrfs must not be compressed or copy-on-write, so they get their own subvolume
        mkdir -p /mnt/swap
        mount -o "noatime,subvol=@swap" "$ROOT_PART" /mnt/swap
    fi
else
    mkfs.ext4 -F -q "$ROOT_PART"
    mount "$ROOT_PART" /mnt
fi
 
mkdir -p /mnt/boot/efi
mount "$EFI_PART" /mnt/boot/efi
ok "Mounted $ROOT_PART ($FS) on /mnt and $EFI_PART on /mnt/boot/efi"
 
if (( SWAP_GB > 0 )); then
    info "Creating ${SWAP_GB} GB swap file..."
    if [[ "$FS" == "btrfs" ]]; then
        btrfs filesystem mkswapfile --size "${SWAP_GB}g" /mnt/swap/swapfile >/dev/null
        SWAP_FSTAB='/swap/swapfile none swap defaults 0 0'
    else
        fallocate -l "${SWAP_GB}G" /mnt/swapfile
        chmod 600 /mnt/swapfile
        mkswap /mnt/swapfile >/dev/null
        SWAP_FSTAB='/swapfile none swap defaults 0 0'
    fi
    ok "Swap file ready (${SWAP_GB} GB)"
fi
 
# ───────────────────────── Install packages ─────────────────────────
step "Installing base system (this takes a while)"
 
# Faster downloads
sed -i 's/^#\?ParallelDownloads.*/ParallelDownloads = 10/' /etc/pacman.conf
 
basestrap /mnt "${PACKAGES[@]}"
fstabgen -U /mnt >> /mnt/etc/fstab
if [[ "$FS" == "btrfs" ]]; then
    # Mount by subvolume name only, so snapshots/rollbacks don't break fstab
    sed -i 's/subvolid=[0-9]*,//' /mnt/etc/fstab
fi
if [[ -n "$SWAP_FSTAB" ]]; then echo "$SWAP_FSTAB" >> /mnt/etc/fstab; fi
ok "Base system installed"
 
# ───────────────────────── Configure system ─────────────────────────
step "Configuring system"
 
# Console keyboard layout, plus the same layout for X11/Wayland desktops when one exists
echo "KEYMAP=$KEYMAP" > /mnt/etc/vconsole.conf
 
case "$KEYMAP" in
    uk)       XKB_LAYOUT="gb"; XKB_VARIANT="" ;;
    cf)       XKB_LAYOUT="ca"; XKB_VARIANT="fr" ;;
    dvorak)   XKB_LAYOUT="us"; XKB_VARIANT="dvorak" ;;
    colemak)  XKB_LAYOUT="us"; XKB_VARIANT="colemak" ;;
    *)        XKB_LAYOUT="${KEYMAP%%[-_.]*}"; XKB_VARIANT="" ;;
esac
if [[ -f "/mnt/usr/share/X11/xkb/symbols/$XKB_LAYOUT" ]]; then
    mkdir -p /mnt/etc/X11/xorg.conf.d
    {
        echo 'Section "InputClass"'
        echo '    Identifier "system-keyboard"'
        echo '    MatchIsKeyboard "on"'
        echo "    Option \"XkbLayout\" \"$XKB_LAYOUT\""
        if [[ -n "$XKB_VARIANT" ]]; then echo "    Option \"XkbVariant\" \"$XKB_VARIANT\""; fi
        echo 'EndSection'
    } > /mnt/etc/X11/xorg.conf.d/00-keyboard.conf
fi
 
# Config script is quoted so nothing (especially passwords) gets expanded into it
cat > /mnt/root/chroot-setup.sh <<'CHROOT'
#!/usr/bin/env bash
set -euo pipefail
 
ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
hwclock --systohc
 
sed -i -E "s/^#\s*($LOCALE)\b/\1/" /etc/locale.gen
locale-gen
echo "LANG=$LOCALE" > /etc/locale.conf
 
echo "$HOSTNAME" > /etc/hostname
 
# OpenRC reads its own copies of the hostname and keymap
if [[ "$INIT" == "openrc" ]]; then
    echo "hostname=\"$HOSTNAME\"" > /etc/conf.d/hostname
    if [[ -f /etc/conf.d/keymaps ]]; then
        sed -i "s/^keymap=.*/keymap=\"$KEYMAP\"/" /etc/conf.d/keymaps
    fi
fi
 
useradd -m -G wheel -s /bin/bash "$USERNAME"
echo "%wheel ALL=(ALL:ALL) ALL" > /etc/sudoers.d/wheel
chmod 440 /etc/sudoers.d/wheel
 
# Enable a service for the chosen init. Returns 1 if the service doesn't exist.
enable_svc() {
    local svc="$1"
    case "$INIT" in
        openrc)
            [[ -e "/etc/init.d/$svc" ]] || return 1
            rc-update add "$svc" default >/dev/null
            ;;
        runit)
            [[ -d "/etc/runit/sv/$svc" ]] || return 1
            mkdir -p /etc/runit/runsvdir/default
            ln -sf "/etc/runit/sv/$svc" "/etc/runit/runsvdir/default/$svc"
            ;;
        dinit)
            [[ -e "/etc/dinit.d/$svc" ]] || return 1
            mkdir -p /etc/dinit.d/boot.d
            ln -sf "../$svc" "/etc/dinit.d/boot.d/$svc"
            ;;
        s6)
            [[ -d "/etc/s6/sv/$svc" ]] || return 1
            s6-rc-bundle-update -c /etc/s6/rc/compiled add default "$svc" >/dev/null
            ;;
    esac
}
 
# dbus first, then elogind (needs it), then networking
for svc in dbus elogind NetworkManager; do
    enable_svc "$svc" || echo "Warning: couldn't enable $svc for $INIT (enable it by hand after booting)"
done
if [[ -n "${DM_SERVICE:-}" ]]; then
    enable_svc "$DM_SERVICE" || echo "Warning: couldn't enable $DM_SERVICE for $INIT (enable it by hand after booting)"
fi
for svc in ${EXTRA_SERVICES:-}; do
    enable_svc "$svc" || echo "Warning: couldn't enable $svc"
done
CHROOT
 
artix-chroot /mnt env INIT="$INIT" KEYMAP="$KEYMAP" TIMEZONE="$TIMEZONE" LOCALE="$LOCALE" HOSTNAME="$HOSTNAME" USERNAME="$USERNAME" \
    DM_SERVICE="$DM_SERVICE" EXTRA_SERVICES="${EXTRA_SERVICES[*]:-}" bash /root/chroot-setup.sh
rm -f /mnt/root/chroot-setup.sh
 
# Passwords go in over stdin, never on a command line or in a file
printf 'root:%s\n%s:%s\n' "$ROOT_PASS" "$USERNAME" "$USER_PASS" | artix-chroot /mnt chpasswd
ok "Locale, timezone, keyboard, user and services configured"
 
step "Installing bootloader"
 
if (( DUAL_BOOT )); then
    # No --removable here: that would overwrite the fallback boot file the other OS may rely on
    artix-chroot /mnt grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=GRUB
 
    if [[ -x /mnt/usr/bin/os-prober ]]; then
        if grep -q '^#\?GRUB_DISABLE_OS_PROBER' /mnt/etc/default/grub; then
            sed -i 's/^#\?GRUB_DISABLE_OS_PROBER=.*/GRUB_DISABLE_OS_PROBER=false/' /mnt/etc/default/grub
        else
            echo 'GRUB_DISABLE_OS_PROBER=false' >> /mnt/etc/default/grub
        fi
    else
        warn "os-prober isn't installed, so other operating systems won't be added to the GRUB menu."
    fi
else
    artix-chroot /mnt grub-install --target=x86_64-efi --efi-directory=/boot/efi \
        --bootloader-id=GRUB --removable
fi
 
artix-chroot /mnt grub-mkconfig -o /boot/grub/grub.cfg
 
if (( DUAL_BOOT )) && ! grep -qi 'windows' /mnt/boot/grub/grub.cfg; then
    warn "No Windows entry was detected. After booting into Artix, run: sudo grub-mkconfig -o /boot/grub/grub.cfg"
fi
ok "GRUB installed"
 
# ───────────────────────── Done ─────────────────────────
unset USER_PASS USER_PASS_CONFIRM ROOT_PASS ROOT_PASS_CONFIRM
 
echo ""
printf '%s╔════════════════════════════════════╗%s\n' "$GREEN" "$RESET"
printf '%s║   Installation complete!  🎉       ║%s\n' "$GREEN" "$RESET"
printf '%s╚════════════════════════════════════╝%s\n' "$GREEN" "$RESET"
echo ""
 
ask "Unmount /mnt and reboot now? [y/N]: "
read -r REBOOT_NOW
if [[ "$REBOOT_NOW" =~ ^[Yy]$ ]]; then
    info "Unmounting and rebooting..."
    umount -R /mnt
    reboot
else
    info "Not rebooting. Run ${BOLD}umount -R /mnt && reboot${RESET} when ready."
fi
