# Log in to the CUPS web UI through authentik's flow executor as a given user, then try CUPS admin.
#
#   TEST_PW=... python3 tests/sso_test.py --site https://print.example.com --auth https://auth.example.com \
#       --user someone [--queue Canon_MF4370dn] [--flow default-authentication-flow]
#
# Prints one verdict line: SIGNED IN (with admin checks) or DENIED by authentik.
# The admin check makes the queue the server default again (harmless if it already is).
import argparse, http.cookiejar, json, os, re, sys, urllib.error, urllib.parse, urllib.request

ap = argparse.ArgumentParser()
ap.add_argument("--site", required=True)
ap.add_argument("--auth", required=True)
ap.add_argument("--user", required=True)
ap.add_argument("--queue", default="Canon_MF4370dn")
ap.add_argument("--flow", default="default-authentication-flow")
a = ap.parse_args()
SITE, AUTH, user, pw = a.site.rstrip("/"), a.auth.rstrip("/"), a.user, os.environ["TEST_PW"]
auth_host = urllib.parse.urlparse(AUTH).netloc
site_host = urllib.parse.urlparse(SITE).netloc

cj = http.cookiejar.CookieJar()
op = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(cj))
def cookie(name):
    return next((c.value for c in cj if c.name == name), "")

r = op.open(SITE + "/admin/conf/cupsd.conf")
u = urllib.parse.urlparse(r.geturl())
if u.netloc != auth_host:
    print(user, "FAIL: not redirected to authentik:", r.geturl()); sys.exit(1)
nxt = urllib.parse.parse_qs(u.query)["next"][0]
api = f"{AUTH}/api/v3/flows/executor/{a.flow}/?query=" + urllib.parse.quote(u.query)
json.load(op.open(api))
body = json.dumps({"component": "ak-stage-identification", "uid_field": user, "password": pw}).encode()
req = urllib.request.Request(api, data=body, headers={"Content-Type": "application/json",
                                                      "X-authentik-CSRF": cookie("authentik_csrf")})
ch = json.load(op.open(req))
if ch.get("component") != "xak-flow-redirect":
    print(user, "FAIL: login stage returned", ch.get("component"), ch.get("response_errors")); sys.exit(1)

try:
    r = op.open(AUTH + nxt)
    final, code, text = r.geturl(), r.status, r.read().decode(errors="replace")
except urllib.error.HTTPError as e:
    final, code, text = e.geturl(), e.code, e.read().decode(errors="replace")

if urllib.parse.urlparse(final).netloc != site_host:
    denied = "denied" in text.lower() or "/flows/-/default/" in final or code == 403
    print(user, "DENIED by authentik" if denied else "UNEXPECTED", code, final[:100]); sys.exit(0)

ok_conf = code == 200 and "Listen" in text
# CUPS web admin actions post to /admin/ with the org.cups.sid cookie echoed in the form.
op.open(f"{SITE}/printers/{a.queue}")
form = urllib.parse.urlencode({"org.cups.sid": cookie("org.cups.sid"), "OP": "set-as-default",
                               "printer_name": a.queue}).encode()
t = op.open(urllib.request.Request(SITE + "/admin/", data=form)).read().decode(errors="replace")
ok_action = "has been made the default printer" in re.sub(r"\s+", " ", re.sub(r"<[^>]+>", " ", t))
print(user, "SIGNED IN;", "admin config page:", "OK" if ok_conf else f"FAIL {code}",
      "| set-as-default via web UI:", "OK" if ok_action else "FAIL")
