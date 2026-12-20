#!/bin/bash
# Print server entrypoint: renders the config from environment variables, then runs dbus + cupsd + avahi.
# If any of them exits, the container exits so Docker restarts it.
#
# Environment (see .env.example):
#   PRINTER_URI          required, e.g. socket://<printer-ip>:9100
#   PRINTER_QUEUE        CUPS queue name                    (default Canon_MF4370dn)
#   PRINTER_INFO         description / AirPrint name        (default "Canon MF4370dn")
#   PRINTER_PPD          PPD from Canon's driver            (default CNRCUPSMF4390ZS.ppd)
#   PRINTER_MAKE_MODEL   AirPrint "ty" record               (default "Canon MF4360-4390")
#   PRINTER_PRODUCT      AirPrint "product" record          (default "(mf4390)")
#   CUPS_SERVER_ALIAS    extra host names CUPS answers to, space separated (e.g. the reverse proxy name)
#   CUPS_ADMIN_ALLOW     addresses/CIDRs allowed to use /admin besides localhost (e.g. the reverse proxy
#                        host); IPv6 ranges need brackets, e.g. [fd00::]/8
#   AIRPRINT_SERVICE     1 = also publish the static AirPrint record (CUPS publishes its own as well)
#
# "entrypoint.sh --check" renders cupsd.conf into a temporary copy and validates it; nothing is started.
set -euo pipefail
TMPL=/usr/local/share/printers
SEED=/usr/local/share/cups-seed

die() { echo "entrypoint: $*" >&2; exit 2; }

# Only allow plain host names, addresses and CIDRs in values that end up in cupsd.conf.
check_list() {
    local name=$1 value=$2 item
    for item in ${value//,/ }; do
        [[ $item =~ ^[][A-Za-z0-9.:/_-]+$ ]] || die "$name: invalid entry '$item'"
    done
}

render_cupsd() {
    check_list CUPS_SERVER_ALIAS "${CUPS_SERVER_ALIAS:-}"
    check_list CUPS_ADMIN_ALLOW "${CUPS_ADMIN_ALLOW:-}"
    awk -v aliases="${CUPS_SERVER_ALIAS:-}" -v allow="${CUPS_ADMIN_ALLOW:-}" '
        $0 == "@@SERVER_ALIASES@@" { n = split(aliases, a, /[ ,]+/); for (i = 1; i <= n; i++) if (a[i] != "") print "ServerAlias " a[i]; next }
        $0 == "@@ADMIN_ALLOW@@"    { n = split(allow, a, /[ ,]+/);   for (i = 1; i <= n; i++) if (a[i] != "") print "  Allow from " a[i]; next }
        { print }' "$TMPL/cupsd.conf.tmpl" > "$1"
}

validate_cupsd() {  # $1 = directory holding cupsd.conf + cups-files.conf
    local out
    out=$(cupsd -t -c "$1/cupsd.conf" -s "$1/cups-files.conf" 2>&1 || true)
    echo "$out" | grep -v "Printer drivers are deprecated" >&2 || true
    ! grep -q "contains errors" <<<"$out"
}

if [ "${1:-}" = "--check" ]; then
    d=$(mktemp -d)
    if [ -e /etc/cups/cups-files.conf ]; then cp -a /etc/cups/. "$d/"; else cp -a "$SEED/." "$d/"; fi
    render_cupsd "$d/cupsd.conf"
    rc=0; validate_cupsd "$d" || rc=1
    rm -rf "$d"
    exit $rc
fi

[ -n "${PRINTER_URI:-}" ] || die "PRINTER_URI is required (e.g. socket://<printer-ip>:9100)"
[[ $PRINTER_QUEUE =~ ^[A-Za-z0-9_-]+$ ]] || die "PRINTER_QUEUE must be letters, digits, _ or -"
[ -f "/usr/share/cups/model/$PRINTER_PPD" ] || die "PPD not found: /usr/share/cups/model/$PRINTER_PPD"

# First start with an empty /etc/cups volume: seed it from the image.
[ -e /etc/cups/cups-files.conf ] || cp -a "$SEED/." /etc/cups/

# cupsd.conf is always rendered from the template, so the environment is the source of truth.
render_cupsd /etc/cups/cupsd.conf.new
chown root:lp /etc/cups/cupsd.conf.new; chmod 640 /etc/cups/cupsd.conf.new
mv /etc/cups/cupsd.conf.new /etc/cups/cupsd.conf
validate_cupsd /etc/cups || die "rendered cupsd.conf is invalid"

# CUPS admin logins (Basic auth via PAM, group lpadmin): one <user>.hash per account in this volume,
# so accounts and passwords survive rebuilds. See set-admin-password.
for h in /var/lib/printers-admin/*.hash; do
    [ -s "$h" ] || continue
    u=$(basename "$h" .hash)
    [[ $u =~ ^[a-z][a-z0-9_-]*$ ]] || continue
    id "$u" >/dev/null 2>&1 || useradd -M -s /usr/sbin/nologin -G lpadmin "$u"
    usermod -p "$(cat "$h")" "$u"
done

mkdir -p /run/dbus /run/avahi-daemon
rm -f /run/dbus/pid /run/avahi-daemon/pid /etc/avahi/services/AirPrint_*.service

trap 'kill -TERM $(jobs -p) 2>/dev/null; wait; exit 0' TERM INT

dbus-daemon --system --nofork &
for _ in $(seq 50); do [ -S /run/dbus/system_bus_socket ] && break; sleep 0.1; done

cupsd -f &
for _ in $(seq 100); do lpstat -r >/dev/null 2>&1 && break; sleep 0.2; done

# Create the queue on first start; keep its device URI in step with PRINTER_URI afterwards.
if ! lpstat -p "$PRINTER_QUEUE" >/dev/null 2>&1; then
    lpadmin -p "$PRINTER_QUEUE" -E -v "$PRINTER_URI" -m "$PRINTER_PPD" -D "$PRINTER_INFO" \
        -o printer-is-shared=true -o printer-error-policy=retry-job
    lpadmin -d "$PRINTER_QUEUE"
    echo "entrypoint: created queue $PRINTER_QUEUE -> $PRINTER_URI" >&2
else
    current=$(lpstat -v "$PRINTER_QUEUE" | sed -E 's/^device for [^:]+: //')
    if [ "$current" != "$PRINTER_URI" ]; then
        lpadmin -p "$PRINTER_QUEUE" -v "$PRINTER_URI"
        echo "entrypoint: queue $PRINTER_QUEUE device changed to $PRINTER_URI" >&2
    fi
fi

if [ "${AIRPRINT_SERVICE:-1}" = "1" ]; then
    uuid=""
    for _ in $(seq 50); do
        uuid=$(awk -v q="$PRINTER_QUEUE" '
            $0 ~ "^<(Default)?Printer " q ">$" { inq = 1; next }
            /^<\/(Default)?Printer>$/ { inq = 0 }
            inq && $1 == "UUID" { sub(/^urn:uuid:/, "", $2); print $2; exit }' /etc/cups/printers.conf 2>/dev/null || true)
        [ -n "$uuid" ] && break; sleep 0.2
    done
    # avahi TXT values escape spaces and parentheses with a backslash: "Canon\ MF4360-4390", "\(mf4390\)"
    mm=${PRINTER_MAKE_MODEL// /\\ }
    pr=${PRINTER_PRODUCT//(/\\(}; pr=${pr//)/\\)}
    esc() { printf '%s' "$1" | sed -e 's/[&|\\]/\\&/g'; }   # make a value safe as a sed replacement
    sed -e "s|@@QUEUE@@|$(esc "$PRINTER_QUEUE")|g" \
        -e "s|@@INFO@@|$(esc "$PRINTER_INFO")|g" \
        -e "s|@@MAKE_MODEL@@|$(esc "$mm")|g" \
        -e "s|@@PRODUCT@@|$(esc "$pr")|g" \
        -e "s|@@HOSTNAME@@|$(esc "$(hostname)")|g" \
        -e "s|@@UUID@@|$(esc "$uuid")|g" \
        "$TMPL/airprint.service.tmpl" > "/etc/avahi/services/AirPrint_${PRINTER_QUEUE}.service"
    [ -n "$uuid" ] || echo "entrypoint: warning: no UUID found for $PRINTER_QUEUE; AirPrint record has an empty UUID" >&2
fi

avahi-daemon --no-chroot &

rc=0; wait -n || rc=$?
echo "entrypoint: a service exited (status $rc); stopping so Docker restarts the container" >&2
kill -TERM $(jobs -p) 2>/dev/null || true
wait
exit 1
