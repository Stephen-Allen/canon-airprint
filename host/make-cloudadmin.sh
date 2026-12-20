#!/bin/bash
# Create or rotate the shared "cloudadmin" CUPS login that nginx injects after authentik SSO.
# Writes the password hash for the container and the nginx Authorization snippet. The password is
# random and never printed; nobody needs to know it.
#
#   sudo host/make-cloudadmin.sh [--admin-dir <repo>/data/admin] [--snippet /etc/nginx/snippets/printers-cups-auth.conf]
#
# Afterwards: restart the container (it applies hashes at start) and reload nginx.
set -euo pipefail
admin_dir="$(cd "$(dirname "$0")/.." && pwd)/data/admin"
snippet=/etc/nginx/snippets/printers-cups-auth.conf
while [ $# -gt 0 ]; do
    case "$1" in
        --admin-dir) admin_dir=$2 ;;
        --snippet) snippet=$2 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac; shift 2
done
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 2; }
umask 077
mkdir -p "$admin_dir" "$(dirname "$snippet")"
pw=$(openssl rand -base64 48 | tr -d '/+=\n' | cut -c1-40)
[ ${#pw} -eq 40 ] || { echo "password generation failed" >&2; exit 1; }
printf %s "$pw" | openssl passwd -6 -stdin > "$admin_dir/cloudadmin.hash"
{
    echo "# CUPS login for cloudadmin, injected after authentik forward auth. Root-only; do not print."
    printf 'proxy_set_header Authorization "Basic %s";\n' "$(printf 'cloudadmin:%s' "$pw" | base64 -w0)"
} > "$snippet"
unset pw
echo "Wrote $admin_dir/cloudadmin.hash and $snippet."
echo "Next: docker compose restart printers && nginx -t && systemctl reload nginx"
