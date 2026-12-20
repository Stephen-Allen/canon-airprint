#!/bin/bash
# Configure and build the print server. Network-specific settings are arguments: they are written to
# .env (not committed), which compose.yml passes into the container as environment variables.
#
#   ./build.sh --ip 192.168.1.35 --subnet 192.168.1.0/24 --gateway 192.168.1.1 --parent lan-print \
#              --printer-uri socket://192.168.1.34:9100 \
#              [--server-alias print.example.com] [--admin-allow 192.168.1.5] \
#              [--hostname printers] [--queue Canon_MF4370dn] [--info "Canon MF4370dn"] \
#              [--dns 192.168.1.1] [--no-airprint-file] [--up]
#
# Run without arguments to rebuild with the existing .env. --up also (re)starts the container.
# --server-alias and --admin-allow may be given more than once.
set -euo pipefail
cd "$(dirname "$0")"

usage() { sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
die() { echo "build.sh: $*" >&2; exit 2; }

declare -A v=()
aliases=() allow=() up=0 airprint=1 have_args=0
while [ $# -gt 0 ]; do
    case "$1" in
        --ip) v[PRINTER_IP]=$2; shift ;;
        --subnet) v[LAN_SUBNET]=$2; shift ;;
        --gateway) v[LAN_GATEWAY]=$2; shift ;;
        --parent) v[LAN_PARENT]=$2; shift ;;
        --dns) v[LAN_DNS]=$2; shift ;;
        --printer-uri) v[PRINTER_URI]=$2; shift ;;
        --hostname) v[PRINTER_HOSTNAME]=$2; shift ;;
        --queue) v[PRINTER_QUEUE]=$2; shift ;;
        --info) v[PRINTER_INFO]=$2; shift ;;
        --server-alias) aliases+=("$2"); shift ;;
        --admin-allow) allow+=("$2"); shift ;;
        --no-airprint-file) airprint=0 ;;
        --up) up=1; shift; continue ;;
        -h|--help) usage ;;
        *) die "unknown argument: $1 (see --help)" ;;
    esac
    have_args=1; shift
done

if [ "$have_args" = 1 ]; then
    declare -A flag=([PRINTER_IP]=--ip [LAN_SUBNET]=--subnet [LAN_GATEWAY]=--gateway [LAN_PARENT]=--parent [PRINTER_URI]=--printer-uri)
    for k in "${!flag[@]}"; do
        [ -n "${v[$k]:-}" ] || die "missing ${flag[$k]} (see --help)"
    done
    ipv4='^([0-9]{1,3}\.){3}[0-9]{1,3}$'
    [[ ${v[PRINTER_IP]} =~ $ipv4 ]] || die "--ip must be an IPv4 address"
    [[ ${v[LAN_GATEWAY]} =~ $ipv4 ]] || die "--gateway must be an IPv4 address"
    [[ ${v[LAN_SUBNET]} =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]] || die "--subnet must be a CIDR, e.g. 192.168.1.0/24"
    [[ ${v[PRINTER_URI]} =~ ^[a-z]+://[^[:space:]]+$ ]] || die "--printer-uri must look like socket://<printer-ip>:9100"
    ip link show "${v[LAN_PARENT]}" >/dev/null 2>&1 || echo "build.sh: warning: interface ${v[LAN_PARENT]} not found on this host" >&2
    {
        echo "# Written by build.sh on $(date -Is). Network-specific; do not commit."
        for k in PRINTER_IP LAN_SUBNET LAN_GATEWAY LAN_PARENT LAN_DNS PRINTER_URI PRINTER_HOSTNAME PRINTER_QUEUE PRINTER_INFO; do
            [ -n "${v[$k]:-}" ] && printf '%s="%s"\n' "$k" "${v[$k]}"
        done
        printf 'CUPS_SERVER_ALIAS="%s"\n' "${aliases[*]:-}"
        printf 'CUPS_ADMIN_ALLOW="%s"\n' "${allow[*]:-}"
        printf 'AIRPRINT_SERVICE="%s"\n' "$airprint"
    } > .env.new
    chmod 600 .env.new; mv .env.new .env
    echo "Wrote .env"
fi
[ -f .env ] || die "no .env yet: pass the network arguments (see --help)"

mkdir -p data/etc-cups data/admin; chmod 700 data/admin
docker compose build

# Validate the rendered cupsd.conf with these settings before touching a running container.
set -a; . ./.env; set +a
docker run --rm --network none -e CUPS_SERVER_ALIAS -e CUPS_ADMIN_ALLOW \
    -v "$PWD/data/etc-cups:/etc/cups:ro" --entrypoint /usr/local/bin/entrypoint.sh \
    local/canon-airprint:latest --check
echo "Config check passed."

if [ "$up" = 1 ]; then
    docker compose up -d
    docker compose ps
fi
