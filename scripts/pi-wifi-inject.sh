#!/usr/bin/env bash
# pi-wifi-inject.sh — inject age-encrypted NetworkManager WPA2 credentials
# into pre-built Raspberry Pi disk images (pi{1,2,3}.img.zst), offline and
# rootless. A plaintext password or PMK NEVER touches disk, argv, logs or
# git: only age ciphertext and the per-Pi age identity (0600, on private
# tmpfs during the run) are ever materialized.
#
# Doctrine (approved):
#   * Per image (per Pi): a FRESH age keypair generated in RAM. The card
#     receives root-only 0600 files:
#       /var/lib/pi-wifi/identity.age
#       /var/lib/pi-wifi/1.nmconnection.age
#       /var/lib/pi-wifi/2.nmconnection.age   (exactly two, CLI order)
#     Per-device key on the card is an explicit flash-and-boot tradeoff,
#     not theft protection. NO USB and NO boot glue here:
#     pi-wifi-decrypt.service + absolute age store path are owned by the
#     Nix worker's image config (verified read-only in the /nix/store
#     closure — /etc is materialized by NixOS at first activation, so the
#     image never shows /etc units). Absent glue makes verification FAIL;
#     nothing half-wired ships.)
#   * The laptop's saved passphrase is read via `nmcli -e no -s -g` through
#     a pipe only (never argv/file/log); the WPA2 PMK is derived in RAM:
#       PBKDF2-HMAC-SHA1(passphrase, ACTUAL-SSID-bytes, 4096, 32)
#     (cross-checked == wpa_passphrase). The salt is the profile's real
#     802-11-wireless.ssid, which may differ from the connection id. The
#     keyfile stores psk=<64-hex PMK>, so the password is nowhere on the
#     card. A saved psk that is already 64-hex is treated as pre-derived.
#   * Keyfiles are rebuilt portable-by-construction (fresh uuidgen UUID,
#     autoconnect=true, no interface-name / MAC / BSSID / cloned-MAC /
#     user-permission / static-IP fields — the laptop profile binds wlo1)
#     and round-tripped through `nmcli --offline connection modify`, i.e.
#     NetworkManager's own keyfile parser/serializer, stdin/stdout pipes.
#   * Image surgery without loop devices, mounts or sudo: decompress once,
#     MBR via sfdisk -d (numbers are space-padded), dd the ext4 slice,
#     debugfs -w write + set_inode_field mode/uid/gid, e2fsck -f -y before
#     and after, splice head+slice+tail into zstd. Source images untouched.
#
# Tailscale enrollment mode (--tailscale / --ts-check):
#   * API token extracted IN MEMORY ONLY: sops --extract stdout -> process
#     substitution fd -> python stdin read (never argv/file/log). Sops file
#     from PI_TS_SOPS, default repo-relative sops/secrets.yaml next to this
#     script.
#   * Before minting, the LIVE tailnet tagOwners (GET .../acl) must resolve
#     EXACTLY: tag:server -> ["autogroup:admin"] and tag:ha-witness ->
#     ["autogroup:admin"] (classic tagOwners and grants forms both parsed);
#     anything else refuses with sanitized booleans/status only.
#   * POST .../keys mints ONE-OFF (reusable=false, NON-ephemeral),
#     PREAUTHORIZED keys tagged exactly both, expirySeconds=1209600 (14 days).
#     Origin is PINNED to https://api.tailscale.com (no env overrides, no
#     hooks in this file; tests monkeypatch a copy outside the repo). The
#     control plane RESPONSE is re-checked: capabilities/tags/expiry must
#     match the request and the key must be tskey-auth-*. Redirects refused;
#     tokens, key values and HTTP bodies never appear in logs or files.
#   * --tailscale refuses BEFORE minting unless the card image's closure
#     already ships the Nix-owned pi-tailscale-enroll unit (nothing sealed
#     that nothing can consume). Failures never publish: images are written
#     as *.partial and atomically moved into place only after verification,
#     so a good delivered image is never overwritten by a failed run.
#   * Each key is age-encrypted with that card's own identity and sealed to
#     /var/lib/pi-wifi/ts-authkey.age (0600). Verification decrypts in RAM
#     with the ON-CARD identity (debugfs cat) and checks the tskey- format
#     only. The boot glue (Nix-owned) consumes it once at first boot when
#     /var/lib/tailscale/tailscaled.state is absent.
#   * --ts-check: read-only tagOwners verification; no positional args.
#
# Usage:
#   scripts/pi-wifi-inject.sh [--report FILE] [--only piN[,piN...]] [--tailscale] [--verify DIR] OUT SSID SSID
#   scripts/pi-wifi-inject.sh --ts-check
#     writes OUT/pi{1,2,3}.img.zst + OUT/pi-wifi-manifest.json (0600).
#     Bases: PI_WIFI_BASE/result-piN/sd-image/piN.img.zst (fallback
#     PI_WIFI_BASE/piN.img.zst). SSID args name LAPTOP PROFILES.
#
# Requires: zstd, dd, sfdisk, blkid, nmcli, python3, age, age-keygen,
# sha256sum, debugfs + e2fsck (E2FSPROGS_BIN or nixpkgs e2fsprogs.bin);
# --tailscale/--ts-check additionally: sops (with a decrypt-capable identity).
# Reading saved Wi-Fi secrets needs the networkmanager group.

set -euo pipefail
umask 077

usage() { echo "usage: $0 [--report FILE] [--only piN[,piN...]] [--tailscale] [--verify DIR] OUT SSID SSID | --ts-check" >&2; exit 2; }
[ $# -ge 1 ] || usage
REPORT=""
VERIFY=""
TSCHECK=0
TAILSCALE=0
ONLY="1 2 3"
while [ $# -gt 0 ] && [ "${1:0:2}" = "--" ]; do
  case "$1" in
    --report)    [ $# -ge 2 ] || usage; REPORT="$2"; shift 2 ;;
    --only)      [ $# -ge 2 ] || usage
                 ONLY="${2//,/ }"; ONLY="${ONLY//pi/}"; shift 2 ;;
    --verify)    [ $# -ge 2 ] || usage; VERIFY="$2"; shift 2 ;;
    --tailscale) TAILSCALE=1; shift ;;
    --ts-check)  TSCHECK=1; shift ;;
    *) usage ;;
  esac
done
# positional args (OUT SSID SSID) are validated after the ts_* functions exist
POS=("$@")

E2S="${E2FSPROGS_BIN:-$(nix build --no-link --print-out-paths 'nixpkgs#e2fsprogs.bin' 2>/dev/null)}"
DEBUGFS="$E2S/bin/debugfs"; E2FSCK="$E2S/bin/e2fsck"
for t in zstd dd sfdisk blkid nmcli python3 age age-keygen sha256sum; do
  command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 1; }
done
{ [ -x "$DEBUGFS" ] && [ -x "$E2FSCK" ]; } || { echo "missing debugfs/e2fsck (E2FSPROGS_BIN)"; exit 1; }

BASE="${PI_WIFI_BASE:-/tmp/pi-wifi-base}"
# SEC: secret-bearing material (age identities, ciphertexts, digests) on
# private tmpfs = volatile RAM, nothing to shred. WORK: big scratch
# (decompressed raw images, ext4 slices) holding only age CIPHERTEXT, plus
# transient cleartext nowhere. Do not shred these multigig files.
SEC="$(mktemp -d /dev/shm/piwifi-sec.XXXXXX)"; chmod 700 "$SEC"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/piwifi-work.XXXXXX")"; chmod 700 "$WORK"
cleanup() { rm -rf "$SEC"; rm -rf "$WORK"; }
trap cleanup EXIT INT TERM

# ---- Tailscale control plane (token: sops -> pipe -> RAM, nothing else) ------
# Pinned origin https://api.tailscale.com — no env override, no test hooks in
# this file; tests monkeypatch urllib OUTSIDE the repo on a copy. Schema per
# official tailscale-client-go: POST /keys request
#   {capabilities:{devices:{create:{reusable,ephemeral,tags,preauthorized}}},
#    expirySeconds, description};  response Key{id,key,capabilities,expires}.
# check: GET /acl; tagOwners must be admin-only EXACTLY for both tags; prints
#        {"acl_ok":bool,"problems":[...]} (tag names are policy metadata, not
#        secrets; owner lists never echoed).
# mint:  check, then POST /keys ONE-OFF (reusable=false) NON-ephemeral
#        PREAUTHORIZED key, tags exactly both, expirySeconds=1209600 (14d);
#        response must echo the same capabilities, expire ~14d, and its key
#        must start with tskey-auth-; the key is age-encrypted to the card
#        identity ($SEC/$tag.identity, prepared by prepare_pi) into
#        $SEC/$tag.ts.age (0600). Key value never leaves RAM.
ts_python() { # $1=mode $2=tag $3=token-fd-path
  python3 - "$1" "$2" "$SEC" "$3" <<'PY'
import base64, json, os, re, subprocess, sys, urllib.error, urllib.request
from datetime import datetime, timezone
mode, tag, sec, tokpath = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
token = open(tokpath).readline().strip()
if not token:
    raise SystemExit("token_unavailable")
auth = "Basic " + base64.b64encode((token + ":").encode()).decode()
del token
API = "https://api.tailscale.com/api/v2/tailnet/-"   # pinned; no overrides

class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k): return None
opener = urllib.request.build_opener(NoRedirect)

def call(path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    headers = {"Authorization": auth, "Accept": "application/json"}
    if data:
        headers["Content-Type"] = "application/json"
    r = urllib.request.Request(API + path, data=data,
                               method="POST" if data else "GET",
                               headers=headers)
    try:
        with opener.open(r, timeout=30) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as e:
        return e.code, b""      # never log bodies, URLs or headers
    except Exception:
        return 0, b""           # generic status, sanitized by design

st, body = call("/acl")
if st != 200:
    raise SystemExit(f"acl_fetch_status_{st}")
owners = {}
try:
    acl = json.loads(body)
except Exception:
    raise SystemExit("acl_unparsable")
# tagOwners is the canonical ownership map ({"tag:x": ["autogroup:admin"]});
# grants dst entries are destinations, not owners -> deliberately NOT merged.
for t, o in (acl.get("tagOwners") or {}).items():
    owners.setdefault(t, set()).update(o)
WANT = {"autogroup:admin"}
problems = []
for t in ("tag:server", "tag:ha-witness"):
    if t not in owners:
        problems.append(f"missing:{t}")
    elif owners[t] != WANT:
        problems.append(f"owner_mismatch:{t}")   # booleans only, no owners

if mode == "check":
    print(json.dumps({"acl_ok": not problems, "problems": problems}))
    sys.exit(0 if not problems else 3)

if problems:
    raise SystemExit("refusing: " + ",".join(problems))

st, body = call("/keys", {
    "capabilities": {"devices": {"create": {
        "reusable": False, "ephemeral": False, "preauthorized": True,
        "tags": ["tag:server", "tag:ha-witness"]}}},
    "expirySeconds": 1209600,                     # exactly 14 days
    "description": "pi-witness sealed one-off enrollment"})
if st not in (200, 201):
    raise SystemExit(f"key_create_status_{st}")
try:
    resp = json.loads(body)
except Exception:
    resp = {}
key = resp.get("key", "")
if not key.startswith("tskey-auth-") or len(key) < 20:
    raise SystemExit("key_create_format")
# the CONTROL PLANE'S OWN answer must confirm what we asked for — never
# trust our request echo blindly:
cap = (((resp.get("capabilities") or {}).get("devices") or {})
       .get("create") or {})
if (cap.get("reusable") is not False or cap.get("ephemeral") is not False
        or cap.get("preauthorized") is not True
        or sorted(cap.get("tags") or []) != ["tag:ha-witness", "tag:server"]):
    raise SystemExit("key_caps_mismatch")
try:
    # RFC3339 with fractional seconds and/or numeric offsets must parse too:
    # fromisoformat handles both once Z is normalized (Python >=3.11 handles
    # Z natively; replace keeps older runtimes safe).
    expdt = datetime.fromisoformat(str(resp["expires"]).replace("Z", "+00:00"))
except Exception:
    raise SystemExit("key_expiry_unreadable")
if expdt.tzinfo is None:
    raise SystemExit("key_expiry_unreadable")
days = (expdt - datetime.now(timezone.utc)).total_seconds() / 86400
if not (13.7 < days < 14.2):
    raise SystemExit("key_expiry_mismatch")   # past/expired lands here too
pub = subprocess.run(["age-keygen", "-y", "/dev/stdin"],
                     input=open(f"{sec}/{tag}.identity", "rb").read(),
                     capture_output=True).stdout.decode().strip()
ct = subprocess.run(["age", "-r", pub], input=key.encode(), capture_output=True)
del key, pub
if ct.returncode or not ct.stdout.startswith(b"age-encryption"):
    raise SystemExit("seal_failed")
with open(f"{sec}/{tag}.ts.age", "wb") as f:
    f.write(ct.stdout)
os.chmod(f"{sec}/{tag}.ts.age", 0o600)
print(json.dumps({"sealed": tag, "expires_days": round(days, 1),
                  "caps_ok": True}))
PY
}

ts_run() { # $1=check|mint $2=tag
  command -v sops >/dev/null || { echo "missing tool: sops" >&2; return 1; }
  local sopsfile="${PI_TS_SOPS:-$(dirname "$(readlink -f "$0")")/../sops/secrets.yaml}"
  [ -f "$sopsfile" ] || { echo "sops file not found: $sopsfile" >&2; return 1; }
  # token flows: sops stdout -> pipe (process-substitution fd /dev/fd/N) ->
  # python open(). argv carries only the fd path; no intermediate anywhere.
  ts_python "$1" "${2:-}" \
    <(sops --extract '["tailscale_api_access_token"]' --decrypt "$sopsfile" 2>/dev/null)
}

# ---- verify the sealed ts key using the identity ON THE CARD -----------------
ts_verify() { # $1=slice $2=dbg -> prints ok | reason (no secrets)
  python3 - "$1" "$2" <<'PY'
import os, re, subprocess, sys
slice_, dbg = sys.argv[1:3]
def sh(cmd, inp=None):
    return subprocess.run(cmd, input=inp, capture_output=True)
ident = sh([dbg, "-R", "cat /var/lib/pi-wifi/identity.age", slice_]).stdout
ct = sh([dbg, "-R", "cat /var/lib/pi-wifi/ts-authkey.age", slice_]).stdout
if not ident.startswith(b"AGE-SECRET-KEY-"):
    print("no-identity"); sys.exit(1)
if not ct.startswith(b"age-encryption"):
    print("no-ts-blob"); sys.exit(1)
fd_id = os.memfd_create("id"); os.write(fd_id, ident)
fd_ct = os.memfd_create("ct"); os.write(fd_ct, ct)
d = sh(["age", "-d", "-i", f"/proc/{os.getpid()}/fd/{fd_id}",
        f"/proc/{os.getpid()}/fd/{fd_ct}"])
os.close(fd_id); os.close(fd_ct)
if d.returncode:
    print("decrypt_fail"); sys.exit(1)
print("ok" if re.fullmatch(rb"tskey-auth-[A-Za-z0-9._-]{8,}", d.stdout.strip())
      else "format_fail")
sys.exit(0 if re.fullmatch(rb"tskey-auth-[A-Za-z0-9._-]{8,}", d.stdout.strip()) else 1)
PY
}

if [ "$TSCHECK" = 1 ]; then
  # read-only ACL/tagOwners preflight; no positional args required
  ts_run check ""
  exit $?
fi
# The boot glue consumes exactly two profiles (1/2.nmconnection.age).
[ "${#POS[@]}" -eq 3 ] || usage
OUT="${POS[0]}"; SSIDS=("${POS[@]:1}"); NPROF=2

# unit_present SLICE NAME: is a systemd unit NAME shipped as a Nix per-unit
# derivation in the image's /nix/store closure? (debugfs never exits non-zero
# on lookup misses -> grep the listing output.)
unit_present() {
  local slice="$1" name="$2"
  $DEBUGFS -R 'ls /nix/store' "$slice" 2>/dev/null | tr ' ' '\n' |
    grep -E -- "-unit-${name}\.service$" >/dev/null
}

# slice_geometry RAW OUTFILE → writes "OFFSET LEN\n" in BYTES for the type-83
# (Linux/ext4) partition of an uncompressed image. sfdisk pads numbers:
#   part1 : start=       16384, size=       61440, type=b
#   part2 : start=       77824, size=     7498352, type=83, bootable
slice_geometry() {
  local raw="$1" out="$2" ent s z
  dd if="$raw" of="$WORK/geom-mbr" bs=512 count=1 status=none
  ent="$(sfdisk -d "$WORK/geom-mbr" 2>/dev/null | grep 'type=83' | tail -1)"
  [ -n "$ent" ] || { echo "no type-83 partition" >&2; return 1; }
  read -r s z <<<"$(sed -n 's/.*start=[[:space:]]*\([0-9]*\)[[:space:]]*,[[:space:]]*size=[[:space:]]*\([0-9]*\).*/\1 \2/p' <<<"$ent")"
  [ -n "${s:-}" ] && [ -n "${z:-}" ] || { echo "unparsable partition line" >&2; return 1; }
  printf '%s %s\n' "$((s*512))" "$((z*512))" > "$out"
}

# ---- prepare_pi TAG: vault -> pipe -> RAM PMK -> portable keyfile -> age ----
# Secret path: nmcli stdout pipe -> python bytes -> age stdout pipe -> $SEC
# files (0600). Nothing here ever writes the passphrase or PMK to disk.
prepare_pi() {
  python3 - "$SEC" "$1" "${SSIDS[@]}" <<'PY'
import hashlib, os, re, subprocess, sys, uuid
sec, tag, ssids = sys.argv[1], sys.argv[2], sys.argv[3:]
HEX64 = re.compile(r"^[0-9a-fA-F]{64}$")

def sh(cmd, stdin_bytes=None):
    p = subprocess.run(cmd, input=stdin_bytes, capture_output=True)
    if p.returncode:
        # never echo stderr: an error text could quote the keyfile
        raise SystemExit(f"tool failed: {cmd[0]}")
    return p.stdout

# fresh age keypair per Pi; age-keygen: stdout = "# created" comment +
# AGE-SECRET identity line, stderr = "Public key: ..." comment
idk = subprocess.run(["age-keygen"], capture_output=True)
ident = next((l for l in idk.stdout.decode().splitlines()
              if l.startswith("AGE-SECRET-KEY-")), "")
if idk.returncode or not ident:
    raise SystemExit("age-keygen failed")
pub = sh(["age-keygen", "-y", "/dev/stdin"],
         stdin_bytes=(ident + "\n").encode()).decode().strip()
with open(f"{sec}/{tag}.identity", "w") as f:
    f.write(ident + "\n")
os.chmod(f"{sec}/{tag}.identity", 0o600)

with open(f"{sec}/{tag}.digests", "w") as digest:
    for i, name in enumerate(ssids, 1):
        # PBKDF2 salt = the network's ACTUAL SSID (may differ from profile id);
        # -e no: verbatim, no terse escaping of : ; , =
        ssid = sh(["nmcli", "-e", "no", "-g", "802-11-wireless.ssid",
                   "connection", "show", name]).decode().rstrip("\n") or name
        if ssid != name:
            print(f"profile {i}: laptop id '{name}', on-air SSID '{ssid}'",
                  file=sys.stderr)
        # passphrase through a pipe only (-e no: verbatim, no terse escaping)
        psk = sh(["nmcli", "-e", "no", "-s",
                  "-g", "802-11-wireless-security.psk",
                  "connection", "show", name]).decode().rstrip("\n")
        km = sh(["nmcli", "-g", "802-11-wireless-security.key-mgmt",
                 "connection", "show", name]).decode().strip()
        if km != "wpa-psk":
            raise SystemExit(f"refusing non-wpa-psk profile: {name}")
        if not psk:
            raise SystemExit(f"no stored secret for: {name}")
        if "\n" in ssid or "\n" in psk:
            raise SystemExit(f"unsupported newline in ssid/psk: {name}")
        pmk = psk if HEX64.fullmatch(psk) else hashlib.pbkdf2_hmac(
            "sha1", psk.encode(), ssid.encode(), 4096, 32).hex()
        del psk

        # portable keyfile in RAM; NM's own parser/serializer normalizes it
        kf = (f"[connection]\ntype=802-11-wireless\nid={ssid}\n"
              f"uuid={uuid.uuid4()}\nautoconnect=true\n\n"
              "[802-11-wireless]\n"
              f"ssid={ssid}\nmode=infrastructure\n\n"
              "[802-11-wireless-security]\nkey-mgmt=wpa-psk\n"
              f"psk={pmk}\n\n[ipv4]\nmethod=auto\n\n[ipv6]\nmethod=auto\n").encode()
        kf = sh(["nmcli", "--offline", "connection", "modify",
                 "connection.autoconnect-priority", "0"], stdin_bytes=kf)
        m = re.search(rb"(?m)^psk=(\S+)$", kf)
        if not m or m.group(1).decode() != pmk:
            raise SystemExit(f"serializer altered secret: {name}")
        del pmk, m
        for leak in (b"interface-name=", b"mac-address=", b"bssid=",
                     b"cloned-mac-address=", b"permissions=", b"address1="):
            if leak in kf:
                raise SystemExit(f"portability leak: {name}")

        ct = sh(["age", "-r", pub], stdin_bytes=kf)
        del kf
        with open(f"{sec}/{tag}.{i}.age", "wb") as f:
            f.write(ct)
        os.chmod(f"{sec}/{tag}.{i}.age", 0o600)
        digest.write(f"{i}\t{ssid}\t{hashlib.sha256(ct).hexdigest()}\t{name}\n")
print(f"prepared {tag}: {len(ssids)} profiles (age-encrypted)", file=sys.stderr)
PY
}

# ---- inject_slice SLICE TAG: debugfs surgery, no mount ----------------------
inject_slice() {
  local slice="$1" tag="$2" ds="$WORK/dbg.$tag" i out p mkdirs=""
  # debugfs exits 0 even on lookup misses -> probe via output text
  for p in /var /var/lib /var/lib/pi-wifi; do
    out="$($DEBUGFS -R "ls -d $p" "$slice" 2>&1)"
    printf '%s' "$out" | grep -q 'not found' && mkdirs+="mkdir $p
"
  done
  {
    printf '%s' "$mkdirs"
    for i in $(seq 1 "$NPROF"); do
      echo "write $SEC/$tag.$i.age /var/lib/pi-wifi/$i.nmconnection.age"
      echo "set_inode_field /var/lib/pi-wifi/$i.nmconnection.age mode 0100600"
      echo "set_inode_field /var/lib/pi-wifi/$i.nmconnection.age uid 0"
      echo "set_inode_field /var/lib/pi-wifi/$i.nmconnection.age gid 0"
    done
    if [ "$TAILSCALE" = 1 ] && [ ! -f "$SEC/$tag.ts.age" ]; then
      echo "missing-sealed-ts-key" > /dev/null; return 1
    fi
    if [ "$TAILSCALE" = 1 ]; then
      echo "write $SEC/$tag.ts.age /var/lib/pi-wifi/ts-authkey.age"
      echo "set_inode_field /var/lib/pi-wifi/ts-authkey.age mode 0100600"
      echo "set_inode_field /var/lib/pi-wifi/ts-authkey.age uid 0"
      echo "set_inode_field /var/lib/pi-wifi/ts-authkey.age gid 0"
    fi
    echo "write $SEC/$tag.identity /var/lib/pi-wifi/identity.age"
    echo "set_inode_field /var/lib/pi-wifi/identity.age mode 0100600"
    echo "set_inode_field /var/lib/pi-wifi/identity.age uid 0"
    echo "set_inode_field /var/lib/pi-wifi/identity.age gid 0"
  } > "$ds"
  $DEBUGFS -w -f "$ds" "$slice" >"$WORK/dbgout.$tag" 2>&1 ||
    { echo "$tag: debugfs rc: $(head -c 160 "$WORK/dbgout.$tag")" >&2; return 1; }
  # rc is always 0; any real failure shows up as error text
  if grep -qiE 'error|not found|no such|in use' "$WORK/dbgout.$tag"; then
    echo "$tag: debugfs errors: $(grep -iE 'error|not found|no such|in use' "$WORK/dbgout.$tag" | head -c 160)" >&2
    return 1
  fi
}

# ---- patch_image SRC DST TAG -------------------------------------------------
patch_image() {
  local src="$1" dst="$2" tag="$3"
  local raw="$WORK/raw.$tag" slice="$WORK/slice.$tag" geom="$WORK/geom.$tag"
  echo "  pass1 decompress" >&2
  zstd -dc "$src" > "$raw"
  slice_geometry "$raw" "$geom" || return 1
  local off len; read -r off len < "$geom"
  dd if="$raw" of="$slice" bs=1M iflag=skip_bytes,count_bytes skip="$off" count="$len" status=none
  blkid "$slice" | grep -q 'TYPE="ext4"' || { echo "$tag: root not ext4" >&2; return 1; }
  local rc=0
  $E2FSCK -f -y "$slice" >/dev/null 2>&1 || rc=$?
  [ "$rc" -le 1 ] || { echo "$tag: pre-fsck rc=$rc" >&2; return 1; }

  echo "  pass2 derive + encrypt + inject" >&2
  prepare_pi "$tag" || return 1
  if [ "$TAILSCALE" = 1 ]; then
    echo "  pass2b tailscale: enroll-unit gate, live ACL check, mint, age seal (RAM)" >&2
    unit_present "$slice" pi-tailscale-enroll ||
      { echo "$tag: pi-tailscale-enroll unit absent in base closure - refusing to mint" >&2; return 1; }
    ts_run mint "$tag" >/dev/null || { echo "$tag: tailscale mint refused/failed" >&2; return 1; }
  fi
  inject_slice "$slice" "$tag" || return 1

  echo "  pass3 fsck + splice + recompress" >&2
  rc=0
  $E2FSCK -f -y "$slice" >"$WORK/fsck.$tag" 2>&1 || rc=$?
  [ "$rc" -le 1 ] || { echo "$tag: post-fsck rc=$rc" >&2; tail -3 "$WORK/fsck.$tag" >&2; return 1; }
  {
    dd if="$raw" bs=1M iflag=count_bytes count="$off" status=none
    cat "$slice"
    dd if="$raw" bs=1M iflag=skip_bytes skip="$((off+len))" status=none || true
  } | zstd -T0 -3 -q -f -o "$dst"
  rm -f "$raw" "$slice"
}

# ---- verify_image IMG TAG: from the FINAL compressed artifact; sets NOTE ----
verify_image() {
  local img="$1" tag="$2"
  local raw="$WORK/vraw.$tag" slice="$WORK/vslice.$tag" geom="$WORK/vgeom.$tag"
  NOTE=""
  zstd -dc "$img" > "$raw"
  slice_geometry "$raw" "$geom" || { NOTE=geom; return 1; }
  local off len; read -r off len < "$geom"
  dd if="$raw" of="$slice" bs=1M iflag=skip_bytes,count_bytes skip="$off" count="$len" status=none
  rm -f "$raw"

  local rc=0
  $E2FSCK -fn "$slice" >"$WORK/vfsck.$tag" 2>&1 || rc=$?
  [ "$rc" -le 1 ] || { NOTE="fsck:rc$rc"; return 1; }

  local lst i w g out hit=""
  lst="$($DEBUGFS -R 'ls -l /var/lib/pi-wifi' "$slice" 2>/dev/null)" ||
    { NOTE=missing-dir; return 1; }
  for i in $(seq 1 "$NPROF"); do
    printf '%s' "$lst" | grep -qE '100600 .* 0 +0 +[0-9]+ .*. '"$i"'\.nmconnection\.age$' ||
      { NOTE="mode-or-owner:$i"; return 1; }
    # ct-integrity vs run digests only when the digests exist (--verify mode
    # of a delivered image has none and proves self-consistency instead)
    if [ -f "$SEC/$tag.digests" ]; then
      $DEBUGFS -R "cat /var/lib/pi-wifi/$i.nmconnection.age" "$slice" 2>/dev/null > "$SEC/vct.$tag.$i"
      w="$(awk -F'\t' -v k="$i" '$1==k{print $3}' "$SEC/$tag.digests")"
      g="$(sha256sum "$SEC/vct.$tag.$i" | cut -d' ' -f1)"
      [ -n "$w" ] && [ "$w" = "$g" ] || { NOTE="ct-integrity:$i"; return 1; }
    fi
  done
  printf '%s' "$lst" | grep -qE '100600 .* 0 +0 +[0-9]+ .* identity\.age$' ||
    { NOTE=identity-mode; return 1; }

  # decrypt in RAM with the identity AS STORED IN THE IMAGE (extracted with
  # debugfs cat, never the scratch copy), parser-validate, silently compare
  # psk against a freshly re-derived PMK (laptop vault -> pipe)
  python3 - "$SEC" "$tag" "$DEBUGFS" "$slice" "${SSIDS[@]}" <<'PY'
import hashlib, os, re, subprocess, sys
sec, tag, dbg, slice_ = sys.argv[1:5]
ssids = sys.argv[5:]
HEX64 = re.compile(rb"^[0-9a-f]{64}$")

def sh(cmd, stdin_bytes=None):
    return subprocess.run(cmd, input=stdin_bytes, capture_output=True)

# card identity: read from the image itself
ident = sh([dbg, "-R", "cat /var/lib/pi-wifi/identity.age", slice_]).stdout
if not ident.startswith(b"AGE-SECRET-KEY-"):
    raise SystemExit("identity_missing_in_image")
genp = f"{sec}/{tag}.identity"
if os.path.exists(genp) and ident != open(genp, "rb").read():
    raise SystemExit("identity_differs_from_generated")

def derive(name, ssid):
    # vault lookup is by LAPTOP PROFILE NAME; the salt is the ACTUAL SSID
    p = sh(["nmcli", "-e", "no", "-s", "-g",
            "802-11-wireless-security.psk", "connection", "show", name])
    psk = p.stdout.decode().rstrip("\n")
    if not psk:
        raise SystemExit(f"no stored secret for verification: {name}")
    if HEX64.fullmatch(psk.encode()):
        return psk.encode()
    return hashlib.pbkdf2_hmac("sha1", psk.encode(), ssid.encode(), 4096, 32).hex().encode()

dfile = f"{sec}/{tag}.digests"
if os.path.exists(dfile):
    rows = [l.rstrip("\n").split("\t") for l in open(dfile)]
else:  # --verify of a delivered image: derive rows from CLI profiles
    rows = [[str(i), s, "", s] for i, s in enumerate(ssids, 1)]
for row in rows:
    i, name = row[0], row[3] if len(row) > 3 else row[1]
    # actual on-air SSID (the PMK salt), read with -e no, same as injection
    ssid = sh(["nmcli", "-e", "no", "-g", "802-11-wireless.ssid",
               "connection", "show", name]).stdout.decode().rstrip("\n") or name
    want = derive(name, ssid)
    ct = sh([dbg, "-R", f"cat /var/lib/pi-wifi/{i}.nmconnection.age",
             slice_]).stdout
    fd_id = os.memfd_create("id"); os.write(fd_id, ident)
    fd_ct = os.memfd_create("ct"); os.write(fd_ct, ct)
    d = sh(["age", "-d", "-i", f"/proc/{os.getpid()}/fd/{fd_id}",
            f"/proc/{os.getpid()}/fd/{fd_ct}"])
    os.close(fd_id); os.close(fd_ct)
    if d.returncode:
        raise SystemExit(f"decrypt_fail:{i}")
    m = re.search(rb"(?m)^psk=(\S+)$", d.stdout)
    if not m or m.group(1) != want:
        raise SystemExit(f"pmk_mismatch:{i}")
    q = sh(["nmcli", "--offline", "connection", "modify",
            "connection.autoconnect-priority", "0"], stdin_bytes=d.stdout)
    if q.returncode:
        raise SystemExit(f"parser_reject:{i}")
    for leak in (b"interface-name=", b"mac-address=", b"bssid=",
                 b"cloned-mac-address=", b"permissions=", b"address1="):
        if leak in q.stdout:
            raise SystemExit(f"portability_leak:{i}")
PY
  [ $? -eq 0 ] || { NOTE=decrypt-or-parser-fail; return 1; }

  # sealed Tailscale key: decrypt in RAM with the identity AS STORED IN THE
  # IMAGE and check the tskey- shape only (never print the value)
  if [ "$TAILSCALE" = 1 ]; then
    local tsv rc2=0
    tsv="$(ts_verify "$slice" "$DEBUGFS")" || rc2=1
    [ "$rc2" = 0 ] || { NOTE="ts:$tsv"; return 1; }
  fi

  # boot glue is Nix-owned: look in the /nix/store closure, NOT /etc
  # (NixOS materializes /etc at first activation). systemd units ship as
  # per-unit store derivations "<hash>-unit-pi-wifi-<name>.service", each
  # containing etc/systemd/system/<name>.service.
  local storelist="$WORK/store.$tag"
  $DEBUGFS -R 'ls /nix/store' "$slice" 2>/dev/null | tr ' ' '\n' |
    grep -E -- '-unit-pi-wifi-[a-z0-9-]+\.service$' | sort -u > "$storelist" || true
  local missing="" u
  for u in decrypt unblock; do
    grep -qE -- "-unit-pi-wifi-$u\.service$" "$storelist" || missing+=" $u"
  done
  if [ "$TAILSCALE" = 1 ]; then
    # enrollment consumption glue is a SEPARATE Nix-owned unit
    unit_present "$slice" pi-tailscale-enroll || missing+=" pi-tailscale-enroll"
  fi
  # missing boot glue = hard failure: sealed credentials nobody can consume
  # must never ship as "ok"
  if [ -n "$missing" ]; then NOTE="glue-absent:$missing"; rm -f "$slice"; return 1; fi
  NOTE="ok"
  rm -f "$slice"
}

# ---- main -------------------------------------------------------------------
for n in $ONLY; do
  [[ "$n" =~ ^[0-9]+$ ]] || { echo "--only needs piN or N (got $n)" >&2; exit 2; }
done
overall=0; declare -a RESULTS=()
if [ -n "$VERIFY" ]; then
  # verify already-injected images in place (read-only on them)
  for n in $ONLY; do
    tag="pi$n"
    if verify_image "$VERIFY/$tag.img.zst" "$tag"; then RESULTS+=("$tag|$NOTE")
    else RESULTS+=("$tag|VERIFY_FAIL:${NOTE:-unknown}"); overall=1; fi
  done
  printf 'results:\n'; for r in "${RESULTS[@]}"; do printf '  %s\n' "$r"; done
  exit $overall
fi
mkdir -p "$OUT"; chmod 700 "$OUT"
for n in $ONLY; do
  tag="pi$n"
  src="$BASE/result-$tag/sd-image/$tag.img.zst"
  [ -f "$src" ] || src="$BASE/$tag.img.zst"
  echo "== $tag ==" >&2
  if [ ! -f "$src" ]; then
    RESULTS+=("$tag|nobase:$src"); overall=1; continue
  fi
  # never clobber a previously good image: write .partial, publish only on
  # full patch+verify success
  local_out="$OUT/$tag.img.zst.partial"
  if patch_image "$src" "$local_out" "$tag" && verify_image "$local_out" "$tag"; then
    mv -f "$local_out" "$OUT/$tag.img.zst"
    chmod 600 "$OUT/$tag.img.zst"
    RESULTS+=("$tag|$NOTE")
  else
    rm -f "$local_out"
    RESULTS+=("$tag|${NOTE:+FAIL:$NOTE}${NOTE:-PATCH_OR_VERIFY_FAIL}"); overall=1
  fi
done

# ---- sanitized artifacts ------------------------------------------------------
MANIFEST="$OUT/pi-wifi-manifest.json"
{
  printf '{\n  "profiles": [\n'
  for i in $(seq 1 "$NPROF"); do
    printf '    {"file": "%s.nmconnection.age", "laptop_profile": "%s", "auth": "wpa-psk(PMK-injected)"}%s\n' \
      "$i" "${SSIDS[$((i-1))]}" "$([ "$i" -lt "$NPROF" ] && printf ,)"
  done
  printf '  ],\n  "results": [\n'
  for r in "${RESULTS[@]}"; do printf '    "%s",\n' "$r"; done | sed '$s/,$//'
  printf '  ]\n}\n'
} > "$MANIFEST"
chmod 600 "$MANIFEST"

if [ -n "$REPORT" ]; then
  {
    echo "pi-wifi injection verification — $(date -Is)"
    echo "output dir: $OUT (0700), images 0600, manifest 0600"
    echo "profiles (CLI order -> card file; all 0600 root:root under /var/lib/pi-wifi):"
    for i in $(seq 1 "$NPROF"); do
      printf '  %d. laptop profile %-16s -> %s.nmconnection.age\n' "$i" "${SSIDS[$((i-1))]}" "$i"
    done
    echo "auth: WPA2-PSK; card stores PBKDF2-derived 64-hex PMK, never the password"
    echo "salt: profile's real 802-11-wireless.ssid (logged above if it differs from profile id)"
    echo "encryption: fresh age keypair per Pi; identity.age on card 0600 (documented tradeoff)"
    echo "portability: autoconnect=true; stripped iface/MAC/BSSID/cloned-MAC/user/static-IP; DHCP"
    echo "fs: ext4 root edited via debugfs (no mount/loop); e2fsck clean pre+post"
    echo "secrets: passphrase & PMK only in pipe/RAM (memfd); identities+ciphertexts on tmpfs"
    if [ "$TAILSCALE" = 1 ]; then
      echo "tailscale: --tailscale mode — per-card ts-authkey.age (0600): ONE-OFF non-ephemeral"
      echo "  preauthorized key, tag:server+tag:ha-witness, 14d expiry; LIVE ACL tagOwners"
      echo "  verified admin-only BEFORE mint; key value only ever in RAM + age ciphertext."
      echo "  IMAGES ARE NOT YET ENROLLED: enrollment runs at first boot (Nix glue)."
    fi
    echo "results (ok = integrity+decrypt+parser+PMK match+0600+fsck+glue; NOT enrolled until first boot):"
    for r in "${RESULTS[@]}"; do printf '  %s\n' "$r"; done
  } > "$REPORT"
  chmod 600 "$REPORT"
fi
echo "manifest: $MANIFEST" >&2
exit $overall
