#!/bin/bash
# Configure, build and deploy the print server. Network-specific settings are arguments: they are
# written to .env (not committed), which compose.yml passes into the container as environment variables.
#
#   ./build.sh --ip 192.168.1.35 --subnet 192.168.1.0/24 --gateway 192.168.1.1 --parent lan-print \
#              --printer-uri socket://192.168.1.34:9100 \
#              [--server-alias print.example.com] [--admin-allow 192.168.1.5] \
#              [--hostname printers] [--queue Canon_MF4370dn] [--info "Canon MF4370dn"] \
#              [--dns 192.168.1.1] [--no-airprint-file] [--up]
#
#   ./build.sh [--update] [--up]    rebuild with the existing .env (--update: newest base image + packages)
#   ./build.sh --rollback           switch back to the build before the current one
#
# Every build is tagged local/canon-airprint:<UTC yyyymmdd-hhmmss>; "current" is the deployed one.
# A build identical to "current" (same packages and files) is discarded. --up waits for an empty
# print queue, swaps the container and rolls back automatically if it doesn't become healthy.
# Options: --keep N (dated builds to keep, default 3), --queue-wait SECONDS (default 900),
# --health-timeout SECONDS (default 180). --server-alias and --admin-allow may be repeated.
set -euo pipefail
cd "$(dirname "$0")"

REPO=local/canon-airprint
CONTAINER=printers

usage() { sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
die() { echo "build.sh: $*" >&2; exit 2; }
log() { echo "build.sh: $*"; }

declare -A v=()
aliases=() allow=() up=0 update=0 rollback=0 airprint=1 have_args=0
keep=3 queue_wait=900 health_timeout=180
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
        --update) update=1; shift; continue ;;
        --rollback) rollback=1; shift; continue ;;
        --keep) keep=$2; shift 2; continue ;;
        --queue-wait) queue_wait=$2; shift 2; continue ;;
        --health-timeout) health_timeout=$2; shift 2; continue ;;
        -h|--help) usage ;;
        *) die "unknown argument: $1 (see --help)" ;;
    esac
    have_args=1; shift
done
for n in "$keep" "$queue_wait" "$health_timeout"; do [[ $n =~ ^[0-9]+$ ]] || die "numeric option expected, got '$n'"; done
[ "$keep" -ge 2 ] || die "--keep must be at least 2 (current + one to roll back to)"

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
    log "wrote .env"
fi
[ -f .env ] || die "no .env yet: pass the network arguments (see --help)"
set -a; . ./.env; set +a
mkdir -p data/etc-cups data/admin; chmod 700 data/admin

# --- image tags and deploy history --------------------------------------------------------------
# data/deploy-history lists the dated tags that were deployed successfully, oldest first. Rollback and
# pruning use it, so a build that failed its health check (or was never deployed) is never "previous".
HIST=data/deploy-history
image_id() { docker image inspect -f '{{.Id}}' "$1" 2>/dev/null || true; }
dated_tags() { docker images "$REPO" --format '{{.Tag}}' | grep -E '^[0-9]{8}-[0-9]{6}$' | sort || true; }
record_deploy() { [ "$(tail -n 1 "$HIST" 2>/dev/null)" = "$1" ] || echo "$1" >> "$HIST"; }
previous_tag() {  # most recently deployed build that still exists and isn't what runs now
    local cur_id t
    cur_id=$(image_id "$REPO:current")
    [ -f "$HIST" ] || return 0
    while read -r t; do
        [ -n "$t" ] && [ -n "$(image_id "$REPO:$t")" ] && [ "$(image_id "$REPO:$t")" != "$cur_id" ] && { echo "$t"; return; }
    done < <(tac "$HIST")
}
fingerprint() {  # image settings + package versions + our own files: identical = nothing new to deploy
    {
        docker image inspect -f '{{json .Config}}' "$1"
        docker run --rm --network none --entrypoint sh "$1" -c \
            'dpkg-query -W -f "\${Package} \${Version}\n"; sha256sum /usr/local/bin/entrypoint.sh /usr/local/bin/set-admin-password /usr/local/bin/healthcheck /usr/local/share/printers/*'
    } | sha256sum | cut -d' ' -f1
}
adopt_running() {  # first run or an older setup: give the running image "current" + a dated tag + history
    local id t
    id=$(image_id "$REPO:current")
    if [ -z "$id" ]; then
        id=$(docker inspect -f '{{.Image}}' "$CONTAINER" 2>/dev/null || true)
        [ -n "$id" ] || return 0
        docker tag "$id" "$REPO:current"
    fi
    t=$(tail -n 1 "$HIST" 2>/dev/null || true)
    if [ -z "$t" ] || [ "$(image_id "$REPO:$t")" != "$id" ]; then
        t=$(date -u -d "$(docker image inspect -f '{{.Created}}' "$id")" +%Y%m%d-%H%M%S)
        docker tag "$id" "$REPO:$t"
        record_deploy "$t"
        log "recorded the running build as $t"
    fi
}
check_config() {
    docker run --rm --network none -e CUPS_SERVER_ALIAS -e CUPS_ADMIN_ALLOW \
        -v "$PWD/data/etc-cups:/etc/cups:ro" --entrypoint /usr/local/bin/entrypoint.sh "$1" --check
}

# --- deploy with an empty-queue wait and a health gate ------------------------------------------
wait_for_empty_queue() {
    docker ps -q --filter "name=^${CONTAINER}\$" | grep -q . || return 0
    local waited=0
    while [ -n "$(docker exec "$CONTAINER" lpstat -o 2>/dev/null)" ]; do
        [ "$waited" -ge "$queue_wait" ] && return 1
        [ "$waited" = 0 ] && log "print jobs queued; waiting up to ${queue_wait}s for the queue to empty"
        sleep 10; waited=$((waited + 10))
    done
}
wait_for_healthy() {
    local waited=0 status
    while [ "$waited" -lt "$health_timeout" ]; do
        status=$(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' "$CONTAINER" 2>/dev/null || echo missing)
        case "$status" in
            "running healthy") return 0 ;;
            *unhealthy|exited*|dead*|restarting*|missing) log "container is $status"; return 1 ;;
        esac
        sleep 5; waited=$((waited + 5))
    done
    log "container not healthy after ${health_timeout}s ($status)"; return 1
}
deploy() {  # $1 = dated tag to run
    docker tag "$REPO:$1" "$REPO:current"
    docker compose up -d
    wait_for_healthy
}
prune() {  # keep the last $keep deployed builds; drop everything else (failed or never deployed)
    local t
    declare -A keepset=()
    if [ -f "$HIST" ]; then
        while read -r t; do
            [ -n "$t" ] && [ -n "$(image_id "$REPO:$t")" ] && keepset[$t]=1
            [ "${#keepset[@]}" -ge "$keep" ] && break
        done < <(tac "$HIST")
        tail -n 50 "$HIST" > "$HIST.new" && mv "$HIST.new" "$HIST"
    fi
    for t in $(dated_tags); do
        [ -n "${keepset[$t]:-}" ] && continue
        docker rmi "$REPO:$t" >/dev/null && log "removed build $t"
    done
    # Tag from before dated builds existed.
    if [ -n "$(image_id "$REPO:latest")" ] && [ "$(image_id "$REPO:latest")" != "$(image_id "$REPO:current")" ]; then
        docker rmi "$REPO:latest" >/dev/null 2>&1 && log "removed old :latest tag" || true
    fi
}

adopt_running

# --- rollback -------------------------------------------------------------------------------------
if [ "$rollback" = 1 ]; then
    prev=$(previous_tag)
    [ -n "$prev" ] || die "no earlier deployed build to roll back to (history: $(tr '\n' ' ' < "$HIST" 2>/dev/null))"
    log "rolling back to $prev"
    wait_for_empty_queue || die "print queue did not empty within ${queue_wait}s; not switching"
    deploy "$prev" || die "rolled back to $prev but it is not healthy; check 'docker logs $CONTAINER'"
    record_deploy "$prev"
    log "now running $prev"; exit 0
fi

# --- build ----------------------------------------------------------------------------------------
ts=$(date -u +%Y%m%d-%H%M%S)
if [ "$update" = 1 ]; then
    log "building $REPO:$ts from the newest base image and packages"
    IMAGE_TAG=$ts docker compose build --pull --no-cache
else
    log "building $REPO:$ts"
    IMAGE_TAG=$ts docker compose build
fi
check_config "$REPO:$ts"
log "config check passed"

cur_id=$(image_id "$REPO:current")
if [ -n "$cur_id" ] && { [ "$(image_id "$REPO:$ts")" = "$cur_id" ] || [ "$(fingerprint "$REPO:$ts")" = "$(fingerprint "$REPO:current")" ]; }; then
    docker rmi "$REPO:$ts" >/dev/null
    log "no changes compared with the running build; nothing to deploy"
    prune; exit 0
fi

if [ "$up" != 1 ]; then
    log "built $REPO:$ts (not deployed; run again with --up to deploy)"; exit 0
fi

before=$(tail -n 1 "$HIST" 2>/dev/null || true)   # what runs now, so a failed deploy can go back to it

wait_for_empty_queue || die "print queue did not empty within ${queue_wait}s; $REPO:$ts built but not deployed"
log "deploying $ts"
if deploy "$ts"; then
    record_deploy "$ts"
    log "now running $ts"
    prune; exit 0
fi
if [ -n "$before" ] && [ -n "$(image_id "$REPO:$before")" ]; then
    log "deploy of $ts failed; rolling back to $before"
    if deploy "$before"; then
        log "rolled back to $before"
        docker rmi "$REPO:$ts" >/dev/null 2>&1 && log "removed failed build $ts"
    else
        log "rollback to $before is not healthy either; check 'docker logs $CONTAINER'"
    fi
fi
exit 1
