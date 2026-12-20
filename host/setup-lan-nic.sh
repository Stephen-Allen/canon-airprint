#!/bin/bash
# Configure the dedicated NIC for the print server on a Docker host that uses netplan with
# systemd-networkd: renamed by MAC, no DHCP, no IPv6/RA/link-local, so the host itself never has an
# address on it.
#
#   sudo host/setup-lan-nic.sh --mac 00:00:5e:00:53:01 [--name lan-print] [--down]
#
# Run this BEFORE the NIC is attached / the VM is started: some cloud images ship a catch-all
# systemd-networkd rule (e.g. /run/systemd/network/zzzz-dracut-default.network) that DHCPs any
# unconfigured NIC. If a DHCP reservation exists for the NIC's MAC, the host itself would take the
# print server's address.
# --down keeps the link down (activation-mode off) until you run the script again without it.
set -euo pipefail
mac="" name=lan-print down=0
while [ $# -gt 0 ]; do
    case "$1" in
        --mac) mac=$2; shift ;;
        --name) name=$2; shift ;;
        --down) down=1 ;;
        *) echo "usage: $0 --mac <mac> [--name lan-print] [--down]" >&2; exit 2 ;;
    esac; shift
done
[[ $mac =~ ^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$ ]] || { echo "--mac is required (aa:bb:cc:dd:ee:ff)" >&2; exit 2; }
[[ $name =~ ^[a-z][a-z0-9-]{0,14}$ ]] || { echo "--name must be a valid interface name" >&2; exit 2; }
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 2; }

f=/etc/netplan/60-$name.yaml
umask 077
{
    echo "# Dedicated NIC for the print server container (Docker ipvlan). The host takes no address on it."
    echo "network:"
    echo "  version: 2"
    echo "  ethernets:"
    echo "    $name:"
    echo "      match:"
    echo "        macaddress: \"${mac,,}\""
    echo "      set-name: $name"
    echo "      dhcp4: false"
    echo "      dhcp6: false"
    echo "      accept-ra: false"
    echo "      link-local: []"
    [ "$down" = 1 ] && echo "      activation-mode: \"off\""
} > "$f"
netplan generate
networkctl reload
# Rename now if the NIC is already present under its kernel name (netplan's .link applies at boot).
cur=$(ip -o link | awk -v m="${mac,,}" 'tolower($0) ~ m { sub(":", "", $2); print $2; exit }')
if [ -n "$cur" ] && [ "$cur" != "$name" ]; then
    ip link set "$cur" down; ip addr flush dev "$cur"; ip link set "$cur" name "$name"
fi
[ "$down" = 1 ] || networkctl up "$name" 2>/dev/null || true
echo "Wrote $f"; ip -br link show "$name" 2>/dev/null || echo "(interface $name not present yet)"
