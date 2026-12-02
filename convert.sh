#!/bin/bash
# -------------------------------------------------------------------------
# convert.sh — interactive (whiptail) frontend for the VM/machine → LXC
# converter. All conversion logic lives in lib/vm2lxc-lib.sh and is shared
# with the non-interactive ./bashconvert.
# -------------------------------------------------------------------------
set -o pipefail

SCRIPT_DIR=$(dirname "$(readlink -f "$0")")
# shellcheck source=lib/vm2lxc-lib.sh
. "$SCRIPT_DIR/lib/vm2lxc-lib.sh"

checkList()
{
    if [ "$(id -u)" != 0 ]; then
        echo -e "\e[96mNot running as root. Re-launching with sudo...\e[39m"
        exec sudo -E bash "$0" "$@"
    fi
    if ! command -v whiptail &> /dev/null; then
        echo "whiptail is required (apt-get install whiptail)." >&2
        exit 1
    fi
    if ! command -v pct &> /dev/null; then
        whiptail --title "Error" --msgbox \
            "The 'pct' command could not be found.\nThis script must be run on the Proxmox host machine." 10 60
        exit 1
    fi
    if ! command -v ip &> /dev/null; then
        whiptail --title "Error" --msgbox "The 'ip' command could not be found. Please install iproute2." 10 60
        exit 1
    fi
}

welcome()
{
    whiptail --title "GNU/Linux Machine to Proxmox LXC Container Converter" --msgbox \
"Converts a running Linux machine or Proxmox VM into an LXC container by
pulling its filesystem over SSH and importing it with 'pct create'.

 - the source is never modified (unless you ask to shut it down)
 - the source MAC is kept, so DHCP keeps handing out the same IP
 - every copied file is checked in the new container; on any
   problem the new container is removed again

For non-interactive use: ./bashconvert -h" 18 74
}

cancelled() { whiptail --title "Cancelled" --msgbox "Operation cancelled. Exiting." 8 40; exit 1; }

# Generic text input with optional default
createMenu()
{
    local input
    input=$(whiptail --title "$1" --inputbox "$2" 10 64 "${3:-}" 3>&1 1>&2 2>&3) || cancelled
    echo "$input"
}

selectBridge()
{
    local bridges=() options=() choice b
    while IFS= read -r b; do bridges+=("$b"); done \
        < <(ip link show type bridge | awk -F': ' '/^[0-9]+:/{print $2}' | grep '^vmbr')
    if [ ${#bridges[@]} -eq 0 ]; then
        whiptail --title "Error" --msgbox "No Proxmox bridge interfaces (vmbr*) found." 8 50
        exit 1
    fi
    for b in "${bridges[@]}"; do options+=("$b" ""); done
    choice=$(whiptail --title "Bridge Selection" --menu "Select a Proxmox bridge interface:" \
        15 60 6 "${options[@]}" 3>&1 1>&2 2>&3) || cancelled
    echo "$choice"
}

selectIPConfig()
{
    local choice
    choice=$(whiptail --title "IP Configuration" --menu "Select network configuration:" 12 64 2 \
        "1" "DHCP (keeps the old lease when the MAC is kept)" \
        "2" "Static IP" 3>&1 1>&2 2>&3) || cancelled
    case "$choice" in
        1) ip="dhcp" ;;
        2)
            ip=$(createMenu      "Container IP"  "Container IP address (e.g. 192.168.1.100):" "$target")
            cidr=$(createMenu    "Subnet Prefix" "Subnet prefix length:" "24")
            gateway=$(createMenu "Gateway"       "Gateway IP address:" "192.168.1.1")
            ;;
    esac
}

selectOstype()
{
    local choice
    choice=$(whiptail --title "OS Type" --menu "Select the OS type of the source machine:" 18 60 8 \
        "unmanaged" "Unknown / custom (safe default)" \
        "debian"    "Debian" \
        "ubuntu"    "Ubuntu" \
        "centos"    "CentOS / RHEL / Rocky / Alma" \
        "fedora"    "Fedora" \
        "opensuse"  "openSUSE" \
        "archlinux" "Arch Linux" \
        "alpine"    "Alpine Linux" 3>&1 1>&2 2>&3) || choice="unmanaged"
    echo "$choice"
}

userInput()
{
    id=$(createMenu     "Container ID"   "New Proxmox container ID (e.g. 200):" "200")
    name=$(createMenu   "Hostname"       "Hostname for the LXC container:")
    target=$(createMenu "Source Machine" "Source machine SSH address (e.g. 192.168.1.50):")
    port=$(createMenu   "SSH Port"       "SSH port on the source machine:" "22")
    source_vmid=$(createMenu "Source VM ID" \
        "If the source is a VM on THIS Proxmox node, enter its VM ID\n(used for the no-lxc tag, MAC and onboot). Leave empty otherwise:" "")
    ssh_password=$(whiptail --title "SSH Password" --passwordbox \
        "Root SSH password for $target.\nLeave EMPTY to use this host's SSH key (recommended):" 11 64 3>&1 1>&2 2>&3) || cancelled

    bridge=$(selectBridge)
    selectIPConfig
    if whiptail --title "MAC Address" --yesno \
        "Keep the source machine's MAC address?\n(recommended: DHCP reservations and leases keep working)" 10 64; then
        hwaddr="auto"
    else
        hwaddr="random"
    fi
    ostype=$(selectOstype)

    rootsize=$(createMenu   "RootFS Size"  "Root filesystem size in GB:" "8")
    memory=$(createMenu     "Memory"       "Memory allocation in MB:" "512")
    cores=$(createMenu      "CPU Cores"    "Number of CPU cores:" "1")
    storage=$(createMenu    "Storage Pool" "Proxmox storage pool (e.g. local-lvm):" "local-lvm")
    nameserver=$(createMenu "Nameserver"   "DNS nameserver for container:" "1.1.1.1")
    password=$(whiptail --title "Container Root Password" --passwordbox \
        "New root password for the container (min. 5 chars).\nLeave EMPTY to keep the source's accounts (key-only login):" \
        11 64 3>&1 1>&2 2>&3) || cancelled

    if whiptail --title "Container Privilege" --yesno "Create as an UNPRIVILEGED container? (recommended)" 10 60; then
        unprivileged=1
    else
        unprivileged=0
    fi
    if whiptail --title "Source Machine" --defaultno --yesno \
        "Shut the source down automatically after a successful copy and check,\nthen start the container?\n\nIf you say No, the container is only started when the source is\nalready off (same MAC/IP would clash)." 13 74; then
        stop_source=1
    fi
}

main()
{
    checkList "$@"
    vm2lxc_defaults
    welcome
    userInput

    local errors
    if ! errors=$(vm2lxc_validate); then
        whiptail --title "Error" --msgbox "Please fix:\n\n$errors" 18 76
        exit 1
    fi

    clear
    vm2lxc_run
    local rc=$?
    case "$rc" in
        0) whiptail --title "Done" --msgbox \
               "Container $id ($name) created and verified.\n\nSee the terminal output for whether it was started.\nConnect: pct enter $id" 12 66 ;;
        4) whiptail --title "Rolled back" --msgbox \
               "The copied files did not match the source, so container $id was removed again.\nThe source machine was not changed. See the terminal output for the missing paths." 12 70 ;;
        *) whiptail --title "Error" --msgbox \
               "Conversion failed (code $rc). Nothing was changed on the source.\nSee the terminal output for details." 11 70 ;;
    esac
    exit "$rc"
}

main "$@"
