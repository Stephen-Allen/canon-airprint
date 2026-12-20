#!/bin/bash
# End-to-end SSO test. Run as root on the Docker host that runs authentik and nginx. Creates two
# temporary authentik users with random passwords (never printed): one in the allowed group, one not.
# Logs in as each via tests/sso_test.py, then always deletes both users.
#
#   sudo tests/run_sso_test.sh --site https://print.example.com --auth https://auth.example.com \
#       --group "Printer Admins" --authentik-dir <authentik compose dir> [--queue Canon_MF4370dn]
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
site="" auth="" group="" akdir="" queue=Canon_MF4370dn
while [ $# -gt 0 ]; do
    case "$1" in
        --site) site=$2 ;; --auth) auth=$2 ;; --group) group=$2 ;;
        --authentik-dir) akdir=$2 ;; --queue) queue=$2 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac; shift 2
done
[ -n "$site" ] && [ -n "$auth" ] && [ -n "$group" ] && [ -n "$akdir" ] || { echo "--site, --auth, --group and --authentik-dir are required" >&2; exit 2; }
cd "$akdir"
cleanup() {
    docker compose exec -T server ak shell 2>&1 <<'PY' | grep -E "^(OK|ERR)"
from authentik.core.models import User
print("OK cleanup: deleted", User.objects.filter(username__startswith="printers-sso-test-").delete()[0], "objects")
PY
}
trap cleanup EXIT
P1=$(openssl rand -hex 16); P2=$(openssl rand -hex 16)
docker compose exec -T -e P1="$P1" -e P2="$P2" -e GROUP="$group" server ak shell 2>&1 <<'PY' | grep -E "^(OK|ERR)"
import os
from authentik.core.models import User, Group
from authentik.stages.password.models import PasswordDevice
try:
    a = User.objects.create(username="printers-sso-test-admin", name="Printers SSO test (temporary)")
    a.groups.add(Group.objects.get(name=os.environ["GROUP"]))
    PasswordDevice.set_password(a, os.environ["P1"])
    b = User.objects.create(username="printers-sso-test-user", name="Printers SSO test (temporary)")
    PasswordDevice.set_password(b, os.environ["P2"])
    print("OK temp users created (one in the group, one not)")
except Exception as e:
    print("ERR", type(e).__name__, e)
PY
TEST_PW="$P1" python3 "$here/sso_test.py" --site "$site" --auth "$auth" --user printers-sso-test-admin --queue "$queue" || true
TEST_PW="$P2" python3 "$here/sso_test.py" --site "$site" --auth "$auth" --user printers-sso-test-user --queue "$queue" || true
