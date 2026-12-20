#!/bin/bash
# Render the nginx site for the CUPS web UI (authentik forward auth + injected cloudadmin login).
#
#   host/render-nginx-site.sh --server-name print.example.com --printer-ip 192.168.1.35 \
#       --tls-include snippets/example-tls.conf [--outpost-url http://127.0.0.1:9000] > /etc/nginx/sites-available/print.example.com
#
# --tls-include: an nginx snippet with ssl_certificate/ssl_certificate_key (and any TLS settings).
# --outpost-url: where the authentik server (embedded outpost) listens on this host.
set -euo pipefail
name="" ip="" tls="" outpost=http://127.0.0.1:9000
while [ $# -gt 0 ]; do
    case "$1" in
        --server-name) name=$2 ;;
        --printer-ip) ip=$2 ;;
        --tls-include) tls=$2 ;;
        --outpost-url) outpost=$2 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac; shift 2
done
[[ $name =~ ^[A-Za-z0-9.-]+$ ]] || { echo "--server-name is required" >&2; exit 2; }
[[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || { echo "--printer-ip is required" >&2; exit 2; }
[[ $tls =~ ^[A-Za-z0-9./_-]+$ ]] || { echo "--tls-include is required" >&2; exit 2; }
[[ $outpost =~ ^https?://[A-Za-z0-9.:\[\]-]+$ ]] || { echo "--outpost-url must be like http://127.0.0.1:9000" >&2; exit 2; }
sed -e "s|@@SERVER_NAME@@|$name|g" -e "s|@@PRINTER_IP@@|$ip|g" \
    -e "s|@@OUTPOST_URL@@|$outpost|g" -e "s|@@TLS_INCLUDE@@|$tls|g" \
    "$(dirname "$0")/nginx-site.conf.tmpl"
