#!/usr/bin/env python3
"""App Store Connect and code signing for the iPad app. Runs on a macOS build host over SSH. Standard library only.

    provision.py provision      bundle id, App Store profile, dedicated keychain (the default; safe to repeat)
    provision.py status         read only: bundle id, app record, beta groups, builds
    provision.py require-app    exit 3 when the App Store Connect app record does not exist
    provision.py beta EMAIL     internal beta group with all builds, and the tester in it (needs the app record)
    provision.py verify IPA N   check signature, certificate, profile and build number of an exported .ipa

Configuration is read from environment variables, falling back to scripts/release.env
(or the file named by RELEASE_CONFIG). See scripts/release.env.example.

What it never does: create or revoke a certificate, register another bundle id, touch the login keychain, the default
keychain or the user's keychain search list, or print a key, a token or a password.

Signing runs with HOME set to SIGNING_HOME. The keychain search list is read from $HOME/Library/Preferences, so signing
tools see only this dedicated keychain, and every other app on the Mac keeps its own list. Locked interactive keychains
would otherwise fail or prompt on screen over SSH.
"""
import base64
import hashlib
import json
import os
import plistlib
import re
import secrets
import shlex
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

API = "https://api.appstoreconnect.apple.com/v1/"
PLACEHOLDERS = {
    "",
    "YOUR_TEAM_ID",
    "YOUR_ASC_KEY_ID",
    "00000000-0000-0000-0000-000000000000",
    "0000000000000000000000000000000000000000",
}


class ApiError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status


def stop(message, code=1):
    print("STOP: " + message, file=sys.stderr)
    raise SystemExit(code)


def private(path):
    if path.stat().st_mode & 0o077:
        stop("%s is readable by others" % path)
    return path


def load_config():
    """Load key=value defaults from RELEASE_CONFIG or scripts/release.env; environment variables win."""
    repo_root = Path(__file__).resolve().parent.parent
    cfg_path = Path(os.environ.get("RELEASE_CONFIG", str(repo_root / "scripts/release.env"))).expanduser()
    file_vals = {}
    if cfg_path.is_file():
        private(cfg_path)
        for raw_line in cfg_path.read_text().splitlines():
            line = raw_line.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("export "):
                line = line[len("export "):].strip()
            key, sep, value = line.partition("=")
            if not sep:
                continue
            key = key.strip()
            parts = shlex.split(value, comments=True)
            val = parts[0] if parts else ""
            merged = dict(os.environ)
            merged.update(file_vals)
            val = re.sub(r"\$\{([A-Za-z_][A-Za-z0-9_]*)\}", lambda m: merged.get(m.group(1), ""), val)
            val = re.sub(r"\$([A-Za-z_][A-Za-z0-9_]*)", lambda m: merged.get(m.group(1), ""), val)
            file_vals[key] = val

    def get(name, default=None):
        val = os.environ.get(name)
        if val is not None and val != "":
            return val
        val = file_vals.get(name)
        if val is not None and val != "":
            return val
        return default

    prefix = get("BUNDLE_ID_PREFIX", "com.example")
    bundle = get("APP_BUNDLE_ID", prefix + ".skymic")
    signing_root = Path(get("SIGNING_ROOT", str(Path.home() / ".skymic-signing"))).expanduser()
    return {
        "BUNDLE": bundle,
        "BUNDLE_NAME": get("APP_NAME", "SkyMic"),
        "TEAM": get("APPLE_TEAM_ID", ""),
        "PROFILE_NAME": get("PROFILE_NAME", "SkyMic App Store"),
        "BETA_GROUP": get("BETA_GROUP", "Internal"),
        "SIGNING_ROOT": signing_root,
        "KEYCHAIN": Path(get("SIGNING_KEYCHAIN", str(signing_root / "signing.keychain-db"))).expanduser(),
        "PASSWORD_FILE": Path(get("SIGNING_PASSWORD_FILE", str(signing_root / "keychain.pass"))).expanduser(),
        "SIGN_HOME": Path(get("SIGNING_HOME", str(signing_root / "home"))).expanduser(),
        "PROFILE_FILE": Path(get("SIGNING_PROFILE_FILE", str(signing_root / "appstore.mobileprovision"))).expanduser(),
        "CERT_SHA1": (get("SIGNING_CERT_SHA1", "") or "").strip().upper(),
        "CERT_PIN_FILE": get("SIGNING_CERT_PIN_FILE"),
        "KEY_PEM": Path(get("SIGNING_KEY_PEM", str(signing_root / "key.pem"))).expanduser(),
        "CERT_PEM": Path(get("SIGNING_CERT_PEM", str(signing_root / "cert.pem"))).expanduser(),
        "ASC_KEY_ID": get("ASC_KEY_ID", ""),
        "ASC_ISSUER_ID": get("ASC_ISSUER_ID", ""),
        "ASC_KEY_PATH": get("ASC_KEY_PATH", ""),
    }


CFG = load_config()


def require_setting(key):
    val = CFG.get(key, "")
    if not val or val in PLACEHOLDERS:
        stop("set %s in the environment or in scripts/release.env (see scripts/release.env.example)" % key)
    return val


# --- App Store Connect ---------------------------------------------------------------------------------------------

def b64(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=")


def raw_signature(der):
    """openssl writes ES256 as DER SEQUENCE(r, s); a JWT wants r and s as 32 bytes each. Both lengths fit one byte."""
    out, pos = b"", 2
    for _ in range(2):
        length = der[pos + 1]
        out += der[pos + 2:pos + 2 + length].lstrip(b"\0").rjust(32, b"\0")
        pos += 2 + length
    return out


def token():
    key_id = require_setting("ASC_KEY_ID")
    issuer_id = require_setting("ASC_ISSUER_ID")
    key_path = require_setting("ASC_KEY_PATH")
    now = int(time.time())
    head = {"alg": "ES256", "kid": key_id, "typ": "JWT"}
    claims = {"iss": issuer_id, "iat": now, "exp": now + 600, "aud": "appstoreconnect-v1"}
    text = b64(json.dumps(head).encode()) + b"." + b64(json.dumps(claims).encode())
    key = private(Path(key_path).expanduser())
    done = subprocess.run(["/usr/bin/openssl", "dgst", "-sha256", "-sign", str(key)], input=text, capture_output=True)
    if done.returncode:
        stop("signing the API token failed")
    return (text + b"." + b64(raw_signature(done.stdout))).decode()


TOKEN = None


def call(method, path, query=None, body=None):
    global TOKEN
    TOKEN = TOKEN or token()
    url = (path if path.startswith(API) else API + path) + ("?" + urllib.parse.urlencode(query) if query else "")
    request = urllib.request.Request(url, method=method, data=json.dumps(body).encode() if body else None,
                                     headers={"Authorization": "Bearer " + TOKEN, "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(request, timeout=60) as answer:
            return json.loads(answer.read() or b"{}")
    except urllib.error.HTTPError as error:
        try:
            first = json.loads(error.read())["errors"][0]
            reason = "%s: %s" % (first.get("code"), first.get("detail") or first.get("title"))
        except (ValueError, KeyError, IndexError):
            reason = "no reason given"
        raise ApiError(error.code, "%s %s: HTTP %d, %s" % (method, path, error.code, reason)) from None


def rows(path, query=None):
    page = call("GET", path, dict(query or {}, limit="200"))
    found = page["data"]
    while page.get("links", {}).get("next"):
        page = call("GET", page["links"]["next"])
        found += page["data"]
    return found


def exact(path, filter_name, attribute, value):
    """Apple's filters also match longer prefixes (e.g. com.example.skymic matches com.example.skymic.mac)."""
    return next((r for r in rows(path, {"filter[%s]" % filter_name: value}) if r["attributes"][attribute] == value), None)


def bundle_row():
    return exact("bundleIds", "identifier", "identifier", CFG["BUNDLE"])


def app_row():
    return exact("apps", "bundleId", "bundleId", CFG["BUNDLE"])


def ensure_bundle_id():
    bundle = CFG["BUNDLE"]
    row = bundle_row()
    if row:
        print("bundle id   %s exists (%s)" % (bundle, row["id"]))
        return row["id"]
    try:
        row = call("POST", "bundleIds", body={"data": {"type": "bundleIds", "attributes": {
            "identifier": bundle, "name": CFG["BUNDLE_NAME"], "platform": "IOS"}}})["data"]
    except ApiError as error:
        stop("%s was not registered. %s" % (bundle, error))
    print("bundle id   %s CREATED (%s)" % (bundle, row["id"]))
    return row["id"]


def pinned_sha1():
    if CFG["CERT_SHA1"] and CFG["CERT_SHA1"] not in PLACEHOLDERS:
        return CFG["CERT_SHA1"]
    if CFG["CERT_PIN_FILE"]:
        pin_file = private(Path(CFG["CERT_PIN_FILE"]).expanduser())
        return json.loads(pin_file.read_text())["certificate_sha1"].strip().upper()
    stop("set SIGNING_CERT_SHA1 (or SIGNING_CERT_PIN_FILE) in the environment or scripts/release.env")


def certificate_id():
    """Find the pinned distribution certificate without creating a new one."""
    pin = pinned_sha1()
    for row in rows("certificates"):
        content = base64.b64decode(row["attributes"]["certificateContent"] or "")
        if hashlib.sha1(content).hexdigest().upper() == pin:
            print("certificate %s is live until %s" % (row["id"], row["attributes"]["expirationDate"][:10]))
            return row["id"]
    stop("the pinned distribution certificate is not in the Apple account any more")


def profile_payload(content):
    return plistlib.loads(re.search(rb"<\?xml.*?</plist>", content, re.S).group(0))


def profile_usable(row):
    team = require_setting("TEAM")
    if row["attributes"]["profileState"] != "ACTIVE":
        return False
    payload = profile_payload(base64.b64decode(row["attributes"]["profileContent"]))
    certificates = [hashlib.sha1(c).hexdigest().upper() for c in payload["DeveloperCertificates"]]
    return (pinned_sha1() in certificates
            and payload["Entitlements"]["application-identifier"] == team + "." + CFG["BUNDLE"])


def ensure_profile(bundle_id, cert_id):
    profile_name = CFG["PROFILE_NAME"]
    row = exact("profiles", "name", "name", profile_name)
    if row and not profile_usable(row):
        call("DELETE", "profiles/" + row["id"])
        print("profile     '%s' was not usable, removed" % profile_name)
        row = None
    state = "exists"
    if not row:
        state = "CREATED"
        row = call("POST", "profiles", body={"data": {
            "type": "profiles",
            "attributes": {"name": profile_name, "profileType": "IOS_APP_STORE"},
            "relationships": {"bundleId": {"data": {"type": "bundleIds", "id": bundle_id}},
                              "certificates": {"data": [{"type": "certificates", "id": cert_id}]}}}})["data"]
    content = base64.b64decode(row["attributes"]["profileContent"])
    uuid = profile_payload(content)["UUID"]
    folder = CFG["SIGN_HOME"] / "Library/Developer/Xcode/UserData/Provisioning Profiles"
    folder.mkdir(parents=True, exist_ok=True)
    (folder / (uuid + ".mobileprovision")).write_bytes(content)
    CFG["PROFILE_FILE"].write_bytes(content)
    print("profile     '%s' %s (%s)" % (profile_name, state, uuid))


# --- Keychain ------------------------------------------------------------------------------------------------------

def sign_env():
    return dict(os.environ, HOME=str(CFG["SIGN_HOME"]), CFFIXED_USER_HOME=str(CFG["SIGN_HOME"]))


def security(*args, secret=False):
    """Run `security` seeing only the isolated keychain. secret=True sends arguments on stdin to hide passwords."""
    if secret:
        done = subprocess.run(["/usr/bin/security", "-i"], input=" ".join(shlex.quote(a) for a in args) + "\n",
                              capture_output=True, text=True, env=sign_env(), timeout=60)
    else:
        done = subprocess.run(["/usr/bin/security", *args], capture_output=True, text=True, env=sign_env(), timeout=60)
    if done.returncode or (secret and "returned" in done.stderr):
        stop("security %s failed: %s" % (args[0], "exit %d" % done.returncode if secret else done.stderr.strip()))
    return done.stdout


def unlock():
    security("unlock-keychain", "-p", private(CFG["PASSWORD_FILE"]).read_text().strip(), str(CFG["KEYCHAIN"]), secret=True)


def import_identity():
    key_pem, cert_pem = CFG["KEY_PEM"], CFG["CERT_PEM"]
    for path in (key_pem, cert_pem):
        private(path)
    der = subprocess.run(["/usr/bin/openssl", "x509", "-in", str(cert_pem), "-outform", "DER"],
                         check=True, capture_output=True).stdout
    if hashlib.sha1(der).hexdigest().upper() != pinned_sha1():
        stop("%s is not the pinned certificate" % cert_pem)
    with tempfile.TemporaryDirectory(dir=str(CFG["SIGNING_ROOT"])) as folder:
        p12, once = str(Path(folder) / "identity.p12"), secrets.token_hex(24)
        done = subprocess.run(["/usr/bin/openssl", "pkcs12", "-export", "-inkey", str(key_pem), "-in", str(cert_pem),
                               "-out", p12, "-passout", "env:P12_ONCE"],
                              capture_output=True, env=dict(os.environ, P12_ONCE=once))
        if done.returncode:
            stop("packing the signing identity failed")
        security("import", p12, "-f", "pkcs12", "-k", str(CFG["KEYCHAIN"]), "-P", once, "-T", "/usr/bin/codesign", secret=True)


def ensure_keychain():
    keychain = CFG["KEYCHAIN"]
    password_file = CFG["PASSWORD_FILE"]
    (CFG["SIGN_HOME"] / "Library/Preferences").mkdir(parents=True, exist_ok=True)
    state = "exists"
    if not keychain.exists():
        state = "CREATED"
        password_file.write_text(secrets.token_hex(32) + "\n")
        security("create-keychain", "-p", password_file.read_text().strip(), str(keychain), secret=True)
    unlock()
    security("set-keychain-settings", "-lut", "7200", str(keychain))
    security("list-keychains", "-d", "user", "-s", str(keychain))
    if pinned_sha1() not in security("find-identity", "-p", "codesigning", str(keychain)):
        import_identity()
    # Set the partition list on every run so headless codesign never displays an interactive keychain prompt.
    security("set-key-partition-list", "-S", "apple-tool:,apple:,codesign:", "-s", "-k",
             password_file.read_text().strip(), str(keychain), secret=True)
    if pinned_sha1() not in security("find-identity", "-v", "-p", "codesigning", str(keychain)):
        stop("%s does not hold a valid pinned identity" % keychain)
    with tempfile.TemporaryDirectory(dir=str(CFG["SIGNING_ROOT"])) as folder:
        probe = Path(folder) / "probe"
        probe.write_text("probe")
        try:
            done = subprocess.run(["/usr/bin/codesign", "--sign", pinned_sha1(), "--keychain", str(keychain),
                                   "--timestamp=none", str(probe)], capture_output=True, text=True, env=sign_env(),
                                  timeout=30)
        except subprocess.TimeoutExpired:
            stop("the signing test hung; check for a keychain prompt on the macOS screen")
        if done.returncode:
            stop("the signing test failed: " + done.stderr.strip())
    print("keychain    %s %s, unlocked, signing test passed" % (keychain, state))


# --- Commands ------------------------------------------------------------------------------------------------------

def provision():
    require_setting("TEAM")
    CFG["SIGNING_ROOT"].mkdir(mode=0o700, parents=True, exist_ok=True)
    CFG["SIGN_HOME"].mkdir(mode=0o700, parents=True, exist_ok=True)
    bundle_id = ensure_bundle_id()
    ensure_profile(bundle_id, certificate_id())
    ensure_keychain()


def require_app():
    app = app_row()
    if not app:
        stop("App Store Connect has no app record for %s. Create it once in App Store Connect first."
             % CFG["BUNDLE"], 3)
    return app


def status():
    row, app = bundle_row(), app_row()
    print("bundle id   %s" % ("%s, name '%s', team %s" % (row["id"], row["attributes"]["name"],
                                                          row["attributes"]["seedId"]) if row else "not registered"))
    if not app:
        print("app record  none")
        return
    print("app record  %s '%s'" % (app["id"], app["attributes"]["name"]))
    for group in rows("apps/%s/betaGroups" % app["id"]):
        a = group["attributes"]
        print("beta group  '%s' internal=%s all-builds=%s testers=%d" % (
            a["name"], a["isInternalGroup"], a["hasAccessToAllBuilds"], len(rows("betaGroups/%s/betaTesters" % group["id"]))))
    for build in rows("builds", {"filter[app]": app["id"], "sort": "-uploadedDate"})[:5]:
        print("build       %s %s" % (build["attributes"]["version"], build["attributes"]["processingState"]))


def beta(email):
    beta_group = CFG["BETA_GROUP"]
    app = require_app()
    group = next((g for g in rows("apps/%s/betaGroups" % app["id"])
                  if g["attributes"]["name"] == beta_group and g["attributes"]["isInternalGroup"]), None)
    if group and not group["attributes"]["hasAccessToAllBuilds"]:
        stop("beta group '%s' exists without access to all builds" % beta_group)
    if not group:
        group = call("POST", "betaGroups", body={"data": {
            "type": "betaGroups",
            "attributes": {"name": beta_group, "isInternalGroup": True, "hasAccessToAllBuilds": True},
            "relationships": {"app": {"data": {"type": "apps", "id": app["id"]}}}}})["data"]
    members = rows("betaGroups/%s/betaTesters" % group["id"])
    if not any((m["attributes"].get("email") or "").lower() == email.lower() for m in members):
        # Create a new tester record for this app; linking a record from another app returns HTTP 409.
        call("POST", "betaTesters", body={"data": {
            "type": "betaTesters", "attributes": {"email": email},
            "relationships": {"betaGroups": {"data": [{"type": "betaGroups", "id": group["id"]}]}}}})
    print("beta group  '%s' ready, tester in it" % beta_group)


def verify(ipa, build_number):
    team = require_setting("TEAM")
    bundle = CFG["BUNDLE"]
    profile_name = CFG["PROFILE_NAME"]
    def codesign(*args):
        return subprocess.run(["/usr/bin/codesign", *args], check=True, capture_output=True)
    with tempfile.TemporaryDirectory(dir=str(Path(ipa).resolve().parent)) as folder:
        subprocess.run(["/usr/bin/ditto", "-x", "-k", ipa, folder], check=True)
        app = next((Path(folder) / "Payload").glob("*.app"))
        codesign("--verify", "--deep", "--strict", str(app))
        codesign("-d", "--extract-certificates=" + folder + "/signer-", str(app))
        signer = hashlib.sha1((Path(folder) / "signer-0").read_bytes()).hexdigest().upper()
        rights = plistlib.loads(codesign("-d", "--entitlements", "-", "--xml", str(app)).stdout)
        profile = profile_payload((app / "embedded.mobileprovision").read_bytes())
        info = plistlib.loads((app / "Info.plist").read_bytes())
        icons = bool(info.get("CFBundleIcons") or info.get("CFBundleIcons~ipad"))
    checks = {
        "signer is the pinned certificate": signer == pinned_sha1(),
        "profile is ours": profile["Name"] == profile_name and profile["TeamIdentifier"] == [team],
        "profile is for the App Store": "ProvisionedDevices" not in profile
                                        and profile["Entitlements"].get("beta-reports-active") is True,
        "application identifier": rights.get("application-identifier") == team + "." + bundle,
        "not debuggable": not rights.get("get-task-allow", False),
        "bundle id": info["CFBundleIdentifier"] == bundle,
        "build number": info["CFBundleVersion"] == build_number,
        "export compliance answered": info.get("ITSAppUsesNonExemptEncryption") is False,
    }
    failed = [name for name, good in checks.items() if not good]
    if failed:
        stop("the .ipa is wrong: " + ", ".join(failed))
    print("verified    signature, certificate %s, profile '%s', version %s (%s)%s" % (
        signer[:8], profile["Name"], info["CFBundleShortVersionString"], build_number,
        "" if icons else "; NO APP ICON, Apple will refuse the upload"))


def main(argv):
    if sys.platform != "darwin":
        stop("run this on macOS")
    session = subprocess.run(["/bin/launchctl", "managername"], capture_output=True, text=True).stdout.strip()
    if session != "Background":
        stop("this is a '%s' session, where a signing dialog could reach the screen. Run over SSH." % session)
    os.umask(0o077)
    commands = {("provision", 0): provision, ("status", 0): status, ("require-app", 0): require_app,
                ("beta", 1): beta, ("verify", 2): verify}
    name, rest = (argv or ["provision"])[0], argv[1:]
    if (name, len(rest)) not in commands:
        stop(__doc__.split("\n\n")[1], 2)
    try:
        commands[(name, len(rest))](*rest)
    except ApiError as error:
        stop(str(error))


if __name__ == "__main__":
    main(sys.argv[1:])
