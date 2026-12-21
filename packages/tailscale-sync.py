"""tailscale-sync - apply the NixOS fleet's declarative Tailscale policy to the tailnet.

The Nix config is the source of truth; this tool is its ONLY writer. Commands:

  check      evaluate the desired state + offline preflight. No network, no token.
  render     print the generated policy (secret-free).            No network.
  plan       read live state, show the semantic diff.              Read-only API.
  validate   preflight + the official validation endpoint.         No writes.
  apply      preflight -> plan gate -> validate -> ETag-guarded write -> readback.
  adopt      first-time baseline snapshot (no writes).
  tags       report device-tag drift (default); --apply needs tags.reconcile.
  dns-status read live tailnet DNS.                                Read-only API.

Safety doctrine (enforced in code, see RUNBOOK-tailscale-policy.md):
  * The candidate is evaluated from the flake exactly ONCE per run; the SAME bytes go to
    validate and to POST /acl. Validation failing (HTTP, semantic, or ambiguous) means
    zero mutating calls - including DNS writes.
  * POST /acl always carries If-Match: the ETag read this run. No unconditional writes,
    no fetch-fresh-and-retry. A 412 means someone else moved the tailnet: stop, re-plan.
  * Removing native tests, clearing DNS lists, or admin lockout patterns BLOCK unless the
    repository explicitly opted in (allowTestRemoval / dns.remove.* / reviewFlagsAllow).
    There is no --skip or --force bypass.
  * The API token is opened by THIS process at the sops path (0400 root). It never enters
    argv, environment, rendered files, diffs, logs or error text. HTTPS only, pinned
    origin, redirects never carry credentials.
Exit codes: 0 ok / no-op · 2 evaluation or local-preflight failure · 3 remote validation
failure · 4 drift / concurrency / adoption required · 5 authentication / secret access ·
6 post-apply (readback/mutation result) failure · 4 any partial-failure stop.
"""

import argparse
import fnmatch
import hashlib
import http.client
import http.server
import ipaddress
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import threading
import time
import urllib.parse
from datetime import datetime, timezone

API_HOST_DEFAULT = "api.tailscale.com"
STATE_DIR_DEFAULT = "/var/lib/tailscale-sync"
HTTP_TIMEOUT = 30
READ_RETRIES = 2  # safe GETs only, bounded backoff

# native policy sections the API accepts (tailscale-client-go-v2 ACL struct, 2026-12)
KNOWN_SECTIONS = {
    "acls", "attrConfig", "autoApprovers", "defaultSrcPosture", "derpMap",
    "disableIPv4", "externalTailnets", "grants", "groups", "hosts", "ipsets",
    "nodeAttrs", "oneCGNATRoute", "postures", "randomizeClientPort", "ssh",
    "sshTests", "tagOwners", "tests",
}
LIST_SECTIONS = {"acls", "grants", "nodeAttrs", "ssh", "sshTests", "tests"}
MAP_SECTIONS = {"attrConfig", "externalTailnets", "groups", "hosts", "ipsets", "postures", "tagOwners"}

RE_TAG = re.compile(r"^tag:[A-Za-z0-9_-]+$")
RE_GROUP = re.compile(r"^group:[A-Za-z0-9@._-]+$")
RE_AUTOGROUP = re.compile(r"^autogroup:[A-Za-z0-9-]+$")
RE_SVC = re.compile(r"^svc:[A-Za-z0-9_-]+$")
# keyless SSO identities are real Tailscale user selectors ("AkosPapp@github",
# "name@passkey") - the domain need not contain a dot (verified against the live
# tailnet's device user fields + the grants selector table, 2026-12-08)
RE_USER = re.compile(r"^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+$")
RE_IPSET = re.compile(r"^ipset:[a-zA-Z0-9_-]+$")
RE_ALIAS = re.compile(r"^[a-z][a-z0-9-]*$")
# The selector branch also takes a whole `svc:<name>` - Tailscale Services are
# legal native-test destinations (kb/1552), and the Nix twin's testDestProblem
# matches mSvc before the bare-IPv6 ambiguity rule (added 2026-12-21 with the
# svc:omniroute acceptance test; the two validators must not disagree).
RE_IPPORT = re.compile(r"^(\[[0-9A-Fa-f:]+\]|svc:[A-Za-z0-9_-]+|[^:/\[\]]+):(\d{1,5}(-\d{1,5})?)$")
RE_IPPORT_OR_STAR = re.compile(r"^(\[[0-9A-Fa-f:]+\]|svc:[A-Za-z0-9_-]+|[^:/\[\]]+):(\d{1,5}(-\d{1,5})?|\*(/\d+)?)$")


class Fail(Exception):
    def __init__(self, msg, code=2):
        super().__init__(msg)
        self.code = code


def eprint(*a):
    print(*a, file=sys.stderr)


# ----------------------------------------------------------------------------- nix eval

class Flake:
    """Evaluates the authority's rendered bundle from the CURRENT working tree (--impure):
    the desired state comes from the Nix config, never from /etc of the last rebuild."""

    def __init__(self, flake, host):
        self.flake = flake
        self.host = host
        # test seam (documented, env-gated): prebuilt bundle dir, no nix eval.
        self.override = os.environ.get("TAILSCALE_SYNC_BUNDLE_DIR")

    def _eval(self, attr, kind):
        target = f"{self.flake}#nixosConfigurations.{self.host}.config.{attr}"
        cmd = ["nix", "eval", "--raw", "--impure", "--no-update-lock-file", target] \
            if kind == "raw" else \
            ["nix", "build", "--no-link", "--impure", "--no-update-lock-file", "--print-out-paths", target]
        try:
            p = subprocess.run(cmd, capture_output=True, text=True, timeout=600)
        except FileNotFoundError:
            raise Fail("nix not found on PATH")
        except subprocess.TimeoutExpired:
            raise Fail("nix evaluation timed out (600s)")
        if p.returncode != 0:
            raise Fail(f"nix evaluation of {attr} failed:\n{p.stderr.strip()}")
        return p.stdout.strip()

    def bundle_path(self):
        # `nix build` materialises (and therefore build-checks) the bundle: the jq guards
        # inside the derivation run here, before any byte of the candidate is read.
        return self._eval("MODULES.networking.tailscalePolicy.policyBundle", "store")

    def load(self):
        """Evaluate EXACTLY ONCE; return (dir, candidate_bytes, sha, names, dns, meta)."""
        d = self.override or self.bundle_path()
        try:
            read = lambda name: open(os.path.join(d, name), "rb").read()
            candidate = read("policy.json")
            sha = read("sha256").decode().strip()
            names = json.loads(read("check-names.json").decode())
            dns = json.loads(read("dns-desired.json").decode())
            meta = json.loads(read("meta.json").decode())
        except OSError as e:
            raise Fail(f"cannot read the rendered bundle at {d}: {e.strerror}", 2)
        except json.JSONDecodeError as e:
            raise Fail(f"bundle at {d} contains malformed JSON: {e}", 2)
        if hashlib.sha256(candidate).hexdigest() != sha:
            raise Fail("bundle self-check: sha256 does not match policy.json")
        return dict(dir=d, candidate=candidate, sha=sha, names=names, dns=dns, meta=meta, bundle=d)


# ---------------------------------------------------------------------------- secrets

class Token:
    """Opens the sops-mounted token file; contents never leave the instance."""

    def __init__(self, path):
        self.path = path
        self._value = None

    def load(self, optional=False):
        try:
            st = os.stat(self.path)
            if st.st_mode & 0o077:
                eprint(f"REFUSING token file with group/other bits: {self.path} (mode {oct(st.st_mode & 0o777)})")
                raise Fail("insecure token file permissions", 5)
            with open(self.path, "r") as f:
                v = f.read().strip()
            if not v:
                raise Fail("token file is empty", 5)
            self._value = v
        except FileNotFoundError:
            if optional:
                return
            raise Fail(f"API token not found at {self.path} - add the sops key on this host and switch", 5)
        except PermissionError:
            raise Fail(f"cannot read {self.path} (tailscale-sync needs root; the token is 0400 root)", 5)

    def header(self):
        if self._value is None:
            raise Fail("token not loaded", 5)
        return "Bearer " + self._value

    def present(self):
        return self._value is not None


# ------------------------------------------------------------------------------ API

class ApiError(Fail):
    def __init__(self, message, data=None, status=None):
        self.status = status
        self.data = data or []
        text = message
        for item in self.data:
            if not isinstance(item, dict):
                continue
            src = item.get("user") or item.get("src") or "?"
            for err in item.get("errors", []) or []:
                text += f"\n  test src={src}: {err}"
            for w in item.get("warnings", []) or []:
                text += f"\n  warning src={src}: {w}"
        super().__init__(text, 3)


class Ambiguous(Fail):
    def __init__(self, msg):
        super().__init__(msg, 6)


class API:
    def __init__(self, tailnet, host=API_HOST_DEFAULT, token=None):
        self.prefix = "/api/v2/tailnet/" + urllib.parse.quote(tailnet, safe="")
        if ":" in host:
            self.host, port = host.rsplit(":", 1)
            self.port = int(port)
        else:
            self.host, self.port = host, 443
        self.token = token
        self._requests = []  # (method, path) audit for tests

    # ---- transport ----------------------------------------------------------------
    def _request(self, method, path, body=None, headers=None, expect_empty=False):
        h = {"Accept": "application/json", "User-Agent": "tailscale-sync/1.0"}
        if self.token is not None and self.token.present():
            h["Authorization"] = self.token.header()
        h.update(headers or {})
        data = None
        if body is not None:
            data = body if isinstance(body, bytes) else json.dumps(body).encode()
            h.setdefault("Content-Type", "application/json")
        self._requests.append((method, path))
        # No redirect following, ever (http.client does not redirect by itself); HTTPS-only
        # EXCEPT the test seam: plain HTTP is permitted ONLY to loopback and ONLY when the
        # environment explicitly opts in (used by tests/tailscale-sync-test.py's mock).
        insecure = (os.environ.get("TAILSCALE_SYNC_MOCK_HTTP") == "1"
                    and (self.host.startswith("127.0.0.1") or self.host.startswith("[::1]")))
        if not insecure and not self.host.startswith(("api.tailscale.com", "127.0.0.1", "[::1]")):
            raise Fail(f"refusing to talk to non-official API origin {self.host!r}", 2)
        if insecure:
            conn = http.client.HTTPConnection(self.host, self.port, timeout=HTTP_TIMEOUT)
        else:
            conn = http.client.HTTPSConnection(self.host, self.port, timeout=HTTP_TIMEOUT)
        try:
            conn.request(method, path, body=data, headers=h)
            resp = conn.getresponse()
            payload = resp.read()
            resp_headers = {k.lower(): v for k, v in resp.getheaders()}
        except (TimeoutError, socket.timeout):
            raise Ambiguous(f"{method} {path}: timed out")
        except http.client.HTTPException as e:
            # outcome-unknown on any break: GETs retry via _get's backoff, a broken
            # MUTATION is resolved by read-back, never by blind retry.
            raise Ambiguous(f"{method} {path}: connection error: {e.__class__.__name__}")
        finally:
            conn.close()
        return resp.status, resp_headers, payload

    def _get(self, path):
        last = None
        for attempt in range(READ_RETRIES + 1):
            try:
                status, headers, payload = self._request("GET", path)
                return self._parse(status, headers, payload, path)
            except Ambiguous as e:
                last = e
                time.sleep(0.5 * (2 ** attempt))
        raise last

    def _parse(self, status, headers, payload, path):
        if status == 401:
            raise Fail("API rejected the token (401) - expired or revoked? regenerate and sops-set it", 5)
        if status == 403:
            raise Fail("API token lacks permission for this tailnet/operation (403)", 5)
        if status == 404:
            raise Fail(f"404 from {path} - wrong tailnet id?", 3)
        if status not in (200, 204):
            raise self._apierr(status, payload, path)
        if not payload:
            return headers, None
        try:
            return headers, json.loads(payload.decode())
        except (json.JSONDecodeError, UnicodeDecodeError):
            raise Ambiguous(f"{path}: malformed JSON body")

    def _apierr(self, status, payload, path):
        message, data = f"HTTP {status} from {path}", []
        try:
            j = json.loads(payload.decode())
            message = j.get("message", message)
            data = j.get("data", []) or []
            if isinstance(data, str):
                message = f"{message}: {data}"
                data = []
        except Exception:
            pass
        cls = ApiError if status in (400,) else Fail
        code = 3 if status < 500 else 6
        err = cls(message, data) if cls is ApiError else Fail(message, code)
        return err

    # ---- policy -------------------------------------------------------------------
    def get_policy(self):
        headers, obj = self._get(self.prefix + "/acl")
        etag = headers.get("etag", "").strip('"')
        if not isinstance(obj, dict) or obj == {}:
            raise Ambiguous("live policy is empty/unreadable - refusing to proceed")
        return obj, etag

    def validate(self, candidate_bytes):
        """Full candidate (policy + its embedded tests) to the validation-only endpoint.
        Contract (verified against the LIVE API 2026-12-08, not just the docs): a pass is
        HTTP 200 with the body `{}` (the mock's empty body also passes); a failure is a
        200 carrying {"message","data":[...]} (e.g. "test(s) failed"). A 4xx/5xx is an
        API error. Anything unclassifiable is ambiguous -> fail closed: never treat an
        unreadable verdict as a pass, and never let the mutation endpoint be reached."""
        status, _, payload = self._request("POST", self.prefix + "/acl/validate", body=candidate_bytes)
        if status in (401, 403):
            self._parse(status, {}, payload, "acl/validate")  # raises with the auth hint
        if status != 200:
            raise self._apierr(status, payload, "acl/validate")
        if len(payload.strip()) == 0:
            return
        try:
            j = json.loads(payload.decode())
        except Exception:
            raise Ambiguous("validate returned a 200 with an unparseable body - verdict unknown, nothing applied")
        if not isinstance(j, dict):
            raise Ambiguous(f"validate returned a 200 with a non-object body ({type(j).__name__}) - verdict unknown")
        if j == {}:
            return  # the documented/live PASS shape
        if "message" in j or "data" in j:
            data = j.get("data", []) or []
            raise ApiError(j.get("message", "validation failed"),
                           data if isinstance(data, list) else [], status=200)
        raise Ambiguous(f"validate returned an unrecognised 200 body (keys {sorted(j)!r}) - verdict unknown")

    def set_policy_if_match(self, candidate_bytes, etag):
        if not etag:
            raise Fail("refusing to write without an ETag (no concurrency protection)", 6)
        _, obj = self._req2("POST", self.prefix + "/acl", body=candidate_bytes,
                            headers={"If-Match": f'"{etag}"', "Content-Type": "application/json"})
        return obj

    def _req2(self, method, path, body=None, headers=None):
        status, rh, payload = self._request(method, path, body, headers)
        if status in (412, 409):
            raise Fail(f"{method} {path}: {status} - the live policy changed since our read "
                       "(someone else wrote). NOTHING was applied; re-run plan.", 4)
        if status not in (200, 204):
            raise self._apierr(status, payload, path)
        if not payload:
            return rh, None
        try:
            return rh, json.loads(payload.decode())
        except Exception:
            raise Ambiguous(f"{method} {path}: malformed JSON response")

    # ---- dns (no ETag documented for these endpoints - single-writer discipline) ----
    def dns(self):
        _, pref = self._get(self.prefix + "/dns/preferences")
        _, ns = self._get(self.prefix + "/dns/nameservers")
        _, sp = self._get(self.prefix + "/dns/searchpaths")
        _, sd = self._get(self.prefix + "/dns/split-dns")
        if not isinstance(pref, dict) or "magicDNS" not in pref:
            raise Ambiguous("dns/preferences response missing magicDNS")
        return {
            "magicDNS": pref["magicDNS"],
            "overrideLocalDNS": pref.get("overrideLocalDNS"),
            "nameservers": (ns or {}).get("dns", []),
            "searchPaths": (sp or {}).get("searchPaths", []),
            "splitDNS": sd or {},
        }

    def dns_post(self, sub, body, method="POST"):
        status, _, payload = self._request(method, self.prefix + "/dns/" + sub, body=body)
        if status not in (200, 204):
            raise self._apierr(status, payload, "dns/" + sub)

    # ---- devices --------------------------------------------------------------------
    def devices(self):
        _, obj = self._get(self.prefix + "/devices")
        return (obj or {}).get("devices", [])

    def set_device_tags(self, dev_key, tags):
        # NOT under /tailnet/{id}/: the singular /api/v2/device/{keyOrId}/tags endpoint
        # (verified live 2026-12-08: tailnet-prefixed variants 404). keyOrId accepts the
        # stable nodekey: - which is what the drift report keys on.
        status, _, payload = self._request(
            "POST", "/api/v2/device/" + urllib.parse.quote(dev_key, safe="") + "/tags",
            body={"tags": tags})
        if status not in (200, 204):
            raise self._apierr(status, payload, "device tags")


# --------------------------------------------------------------------------- preflight

def valid_ip(s):
    try:
        ipaddress.ip_address(s.strip("[]"))
        return True
    except ValueError:
        return False


def valid_prefix(s):
    try:
        ipaddress.ip_network(s, strict=False)
        return True
    except ValueError:
        return False


def selector_ok(s, aliases, tags, groups, services=None, subnets=None):
    if s == "*" or s == "autogroup:member" or RE_AUTOGROUP.match(s) or RE_TAG.match(s) \
            or RE_GROUP.match(s) or RE_SVC.match(s) or RE_USER.match(s):
        return True
    if RE_IPSET.match(s):
        # aliases carries the RAW ipset section keys, which per the native grammar must
        # themselves carry the `ipset:` prefix (acl/validate rejects bare keys 2026-12-08).
        return s in aliases
    if valid_ip(s) or valid_prefix(s):
        return True
    return s in aliases or s in tags or s in groups or (services and s in services) \
        or (subnets and s in subnets)


def check_dest(d, aliases, tags, groups, services=None, subnets=None):
    """Validate one native-test destination. Returns error string or None."""
    if "/" in d:
        return f"CIDR destination {d!r}: native tests require concrete entities"
    if "*" in d:
        return f"wildcard destination {d!r}: native tests require concrete ports and entities"
    m = RE_IPPORT.match(d)
    if not m:
        return f"unparseable destination {d!r} (want selector:port[-port], IPv6 bracketed)"
    sel, port = m.group(1), m.group(2)
    try:
        pieces = port.split("-")
        parts = [int(p) for p in pieces]
        if len(parts) not in (1, 2) or any(p < 0 or p > 65535 for p in parts) \
                or (len(parts) == 2 and parts[1] < parts[0]):
            raise ValueError
    except ValueError:
        return f"invalid port in destination {d!r}"
    bare = sel.strip("[]")
    sel_ok = RE_TAG.match(sel) or RE_GROUP.match(sel) or RE_SVC.match(sel) or RE_USER.match(sel) \
        or RE_AUTOGROUP.match(sel) or valid_ip(sel) \
        or (sel in aliases or sel in tags or sel in groups
            or (services and sel in services) or (subnets and sel in subnets))
    if sel.startswith("["):
        sel_ok = valid_ip(sel)
    if not sel_ok:
        return f"dangling/invalid selector in destination {d!r}"
    return None


def preflight(candidate, names_map, meta, dns_desired, current=None):
    """Offline, secret-free, network-free checks. Returns (errors, warnings, flags).
    errors block everything; flags block apply unless reviewFlagsAllow names them."""
    errors, warnings, flags = [], [], []
    if not isinstance(candidate, dict) or not candidate:
        return ["policy is not a non-empty object"], warnings, flags
    unknown = set(candidate) - KNOWN_SECTIONS
    if unknown:
        errors.append(f"unknown policy sections: {sorted(unknown)}")
    if candidate.get("tests") == [] or candidate.get("sshTests") == []:
        errors.append("tests/sshTests present but empty (empty list != unmanaged)")

    hosts = candidate.get("hosts", {}) or {}
    tags_owners = candidate.get("tagOwners", {}) or {}
    groups = candidate.get("groups", {}) or {}
    # ipsets/hosts aliases usable as selectors
    aliases = set(hosts) | set(candidate.get("ipsets", {}) or {})
    # native grammar: ipset section keys themselves must carry the `ipset:` prefix
    # (acl/validate rejects bare keys - "ipsets[\"servers\"]: name must begin with \"ipset:\")
    bare = sorted(k for k in (candidate.get("ipsets", {}) or {}) if not k.startswith("ipset:"))
    if bare:
        errors.append(f"ipsets keys must begin with 'ipset:': {bare}")
    tags = set(tags_owners)
    gnames = set(groups)
    subnets = set((candidate.get("autoApprovers") or {}).get("routes", {}) or {})

    # shape + reference integrity of every generated section
    for t in candidate.get("tests", []) or []:
        if not isinstance(t, dict) or "src" not in t:
            errors.append(f"test entry malformed: {t!r}")
            continue
        if not selector_ok(t["src"], aliases, tags, gnames, subnets=subnets):
            errors.append(f"test src dangling: {t['src']!r}")
        if "*" in t["src"]:
            errors.append(f"test src wildcard: {t['src']!r}")
        for key in ("accept", "deny"):
            for d in t.get(key, []) or []:
                err = check_dest(d, aliases, tags, gnames, subnets=subnets)
                if err:
                    errors.append(f"test {t['src']}: {err}")
        if not (t.get("accept") or t.get("deny")):
            errors.append(f"test {t['src']} vacuous (no accept and no deny)")
        if t.get("proto") not in (None, "tcp", "udp", "icmp"):
            errors.append(f"test {t['src']}: unsupported proto {t.get('proto')!r}")
        if t.get("proto") == "icmp":
            for key in ("accept", "deny"):
                for d in t.get(key, []) or []:
                    if not d.endswith(":0"):
                        errors.append(f"icmp test {t['src']}: destination {d!r} must use port 0")
    for t in candidate.get("sshTests", []) or []:
        if not isinstance(t, dict) or "src" not in t or "dst" not in t:
            errors.append(f"sshTest entry malformed: {t!r}")
            continue
        if not selector_ok(t["src"], aliases, tags, gnames, subnets=subnets):
            errors.append(f"sshTest src dangling: {t['src']!r}")
        for d in t.get("dst", []) or []:
            if not selector_ok(d, aliases, tags, gnames, subnets=subnets) or "*" in d:
                errors.append(f"sshTest dst dangling/wildcard: {d!r}")

    for i, g in enumerate(candidate.get("grants", []) or []):
        for side in ("src", "dst"):
            for s in g.get(side, []) or []:
                if not selector_ok(s, aliases, tags, gnames, subnets=subnets):
                    errors.append(f"grant[{i}].{side}: dangling selector {s!r}")
        for iperm in g.get("ip", ["*:*"]):
            if iperm != "*:*" and not re.match(r"^(tcp|udp|icmp):(\d{1,5}(-\d{1,5})?|\*)$", iperm):
                errors.append(f"grant[{i}].ip: bad permission {iperm!r}")

    # duplicate test/sshTest entries (server rejects duplicates: they collapse silently)
    for key in ("tests", "sshTests"):
        seen = set()
        for e in candidate.get(key, []) or []:
            j = json.dumps(e, sort_keys=True)
            if j in seen:
                errors.append(f"duplicate {key} entry: {j[:80]}")
            seen.add(j)

    # hosts/aliases + DNS sanity (managed fields only)
    for a, ip in hosts.items():
        if not (valid_ip(ip) or valid_prefix(ip)):
            errors.append(f"hosts.{a}: {ip!r} is not an IP or CIDR")
    if dns_desired.get("manage"):
        for zone, resolvers in (dns_desired.get("splitDNS") or {}).items():
            if not re.match(r"^[A-Za-z](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z](?:[A-Za-z0-9-]*[A-Za-z0-9])?)*$", zone):
                errors.append(f"dns.splitDNS zone {zone!r} is not a valid domain")
            for r in resolvers:
                if not valid_ip(r):
                    errors.append(f"dns.splitDNS[{zone}] resolver {r!r} is not an IP")
            if len(set(resolvers)) != len(resolvers):
                errors.append(f"dns.splitDNS[{zone}] duplicate resolvers")
        for r in dns_desired.get("nameservers", []):
            if not valid_ip(r):
                errors.append(f"dns.nameservers {r!r} is not an IP")
        # resolver reachability follows from grants; check every managed split-DNS zone's
        # resolvers are granted udp/tcp 53 by SOME grant (else DNS is configured dead).
        grant_dsts = []
        for g in candidate.get("grants", []) or []:
            ports = " ".join(g.get("ip", ["*:*"]))
            if re.search(r"(udp|tcp|\*):?(53\b|\*)|\*:\*", ports) and ("udp:53" in ports or "tcp:53" in ports or "*:*" in ports):
                grant_dsts.extend(g.get("dst", []) or [])
        resolvers_needed = {r for rs in (dns_desired.get("splitDNS") or {}).values() for r in rs}
        resolvers_needed |= set(dns_desired.get("nameservers", []))
        granted = set(grant_dsts)
        alias_to_ip = {a: ip for a, ip in hosts.items()}
        for r in resolvers_needed:
            ok = r in granted or any(alias_to_ip.get(a) == r for a in granted) or "*" in granted
            if not ok:
                errors.append(f"DNS resolver {r} is configured but no grant lets clients reach it on 53")
        # forwarding-loop guard: MagicDNS's own address must never be a managed resolver
        for r in resolvers_needed:
            if r == "100.100.100.100":
                errors.append("100.100.100.100 (MagicDNS) used as a split-DNS resolver - forwarding loop")

    # ---- review flags (block apply unless explicitly allowed in-repo) -------------------
    allowed = set(meta.get("reviewFlagsAllow", []) or [])
    def flag(name, why):
        if name in allowed:
            warnings.append(f"{name}: {why} (allowed by reviewFlagsAllow)")
        else:
            flags.append((name, why))

    for i, g in enumerate(candidate.get("grants", []) or []):
        ips = g.get("ip", ["*:*"])
        if "*:*" in ips and "*" not in g.get("dst", []):
            flag("broad-grant-transit", f"grant[{i}] holds *:* to {g.get('dst')} (route/exit transit is the usual reason - confirm it is the intent)")
        if "*" in g.get("dst", []) and any(ip != "*:*" for ip in ips) and not (set(g.get("src", [])) <= {"autogroup:member", "autogroup:admin", "autogroup:member-auto"}):
            flag("public-destination", f"grant[{i}] opens a PUBLIC destination to {g.get('src')} - a public-IP grant also makes this node eligible to be an exit-node target")
    aa = candidate.get("autoApprovers", {}) or {}
    if aa.get("exitNode"):
        flag("autoapprove-exit-node", f"exit-node auto-approval for {aa['exitNode']}")
    for cidr, who in (aa.get("routes") or {}).items():
        if cidr in ("0.0.0.0/0", "::/0") or "*" in who:
            flag("autoapprove-unrestricted", f"autoApprover routes {cidr} -> {who}")

    # test-removal + lockout guards need live state
    if current is not None:
        def norm_tests(c):
            return {canon(t): t for t in (c.get("tests") or []) + (c.get("sshTests") or [])}
        live_tests, cand_tests = norm_tests(current), norm_tests(candidate)
        lost = set(live_tests) - set(cand_tests)
        if lost:
            # names_map: local name -> the rendered test object (exact canon match)
            named = {canon(o): n for n, o in names_map.items()}
            lost_names = ", ".join(sorted(named.get(k, k[:60]) for k in lost))
            if not meta.get("allowTestRemoval"):
                errors.append(f"apply would REMOVE {len(lost)} live native test(s) (names: {lost_names}) "
                              "- set MODULES.networking.tailscalePolicy.allowTestRemoval = true "
                              "only in a reviewed change")
            else:
                warnings.append(f"allowTestRemoval is on: {len(lost)} live test(s) dropped ({lost_names})")
        admins_live = set(((current.get("tagOwners") or {}).get("autogroup:admin", []) or []))
        for section in ("tagOwners", "groups"):
            if section in current and section not in candidate:
                errors.append(f"live section {section} would VANISH (the candidate omits it)")
        for k, v in (current.get("hosts") or {}).items():
            if k not in (candidate.get("hosts") or {}) and k in json.dumps(current.get("tests") or []):
                errors.append(f"live host alias {k} dropped while live tests still reference it")
        for k, v in (current.get("tagOwners") or {}).items():
            if k not in tags_owners:
                errors.append(f"live tag owner {k} dropped - devices carrying it would lose re-enrollment rights")

    # admin lockout: candidate must not leave zero admin-ish selectors
    if not tags_owners:
        errors.append("tagOwners empty: nobody could assign any tag (lockout pattern)")
    if not (candidate.get("grants") or candidate.get("acls")):
        errors.append("no grants and no acls: this policy would deny the entire tailnet to itself")

    return errors, warnings, flags


# --------------------------------------------------------------------------- diffing

def canon(obj):
    return json.dumps(obj, sort_keys=True, separators=(",", ":"))


def semantic_diff(current, candidate, names_map):
    """Section-wise human-readable diff (additions/removals/changes + UNMANAGED kept)."""
    out = []
    for section in sorted(set(current) | set(candidate)):
        cur, cand = current.get(section), candidate.get(section)
        if canon(cur) == canon(cand):
            continue
        if cand is None:
            out.append(f"  {section}: KEPT UNMANAGED (live only, not rendered by Nix: {canon(cur)[:120]})")
            continue
        if cur is None:
            out.append(f"  {section}: + created by Nix")
        if section in MAP_SECTIONS:
            ck, nk = set(cur or {}), set(cand or {})
            for k in sorted(nk - ck):
                out.append(f"  {section}: + {k} = {cand[k]}")
            for k in sorted(ck - nk):
                out.append(f"  {section}: - {k} (was {cur[k]})")
            for k in sorted(ck & nk):
                if canon(cur[k]) != canon(cand[k]):
                    out.append(f"  {section}: ~ {k}: {cur[k]} -> {cand[k]}")
        elif section in LIST_SECTIONS:
            cs = {canon(x): x for x in (cur or [])}
            ns = {canon(x): x for x in (cand or [])}
            for k in sorted(set(cs) - set(ns)):
                out.append(f"  {section}: - {label_for(cs[k], names_map)}")
            for k in sorted(set(ns) - set(cs)):
                out.append(f"  {section}: + {label_for(ns[k], names_map)}")
            for k in sorted((set(cs) & set(ns))):
                pass  # equal by definition
        else:
            out.append(f"  {section}: {canon(cur)[:60]} -> {canon(cand)[:60]}")
    return out


def label_for(entry, names_map):
    j = canon(entry)
    for name, obj in names_map.items():
        if isinstance(obj, dict) and canon(obj) == j:
            return f"[{name}] {j[:110]}"
    return j[:120]


# --------------------------------------------------------------------------- state dir

class State:
    def __init__(self, dir):
        self.dir = dir

    def ensure(self):
        os.makedirs(self.dir, mode=0o700, exist_ok=True)
        # tighten if it existed loose
        os.chmod(self.dir, 0o700)

    def save(self, name, data_bytes):
        self.ensure()
        p = os.path.join(self.dir, name)
        with open(p, "wb") as f:
            f.write(data_bytes)
        os.chmod(p, 0o600)
        return p

    def load(self, name):
        try:
            with open(os.path.join(self.dir, name), "rb") as f:
                return f.read()
        except FileNotFoundError:
            return None

    def save_live_snapshot(self, policy, etag, dns):
        ts = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        p = self.save(f"live-{ts}.json", canon(policy).encode())
        meta = {"etag": etag, "sha256": hashlib.sha256(canon(policy).encode()).hexdigest(),
                "dns": dns, "ts": ts}
        self.save("live-last.json", canon(policy).encode())
        self.save("live-last-meta.json", json.dumps(meta).encode())
        return p


# --------------------------------------------------------------------------- commands

def build_state(args):
    flake = Flake(args.flake, args.host)
    bundle = flake.load()
    return bundle


def cmd_check(args, out):
    bundle = build_state(args)
    errors, warnings, flags = preflight(
        json.loads(bundle["candidate"]), index_names(bundle["names"]), bundle["meta"], bundle["dns"])
    report(bundle, errors, warnings, flags, out)
    if errors:
        raise Fail("preflight FAILED", 2)
    print("preflight: OK (offline checks; Tailscale's validator is authoritative for semantics)")


def index_names(names_list):
    return {n["name"]: n["test"] for n in names_list}


def cmd_render(args, out):
    bundle = build_state(args)
    sys.stdout.buffer.write(bundle["candidate"])
    sys.stdout.buffer.flush()


def read_live(api, state):
    policy, etag = api.get_policy()
    try:
        dns = api.dns()
    except Fail as e:
        dns = None
        eprint(f"(live DNS unreadable: {e} - DNS phase will refuse until readable)")
    return policy, etag, dns


def cmd_plan(args, out):
    bundle = build_state(args)
    cand = json.loads(bundle["candidate"])
    api = api_for(args, bundle, optional=True)
    errors, warnings, flags = preflight(cand, index_names(bundle["names"]), bundle["meta"], bundle["dns"])
    report(bundle, errors, warnings, flags, out)
    if errors:
        raise Fail("preflight FAILED", 2)
    if api is None or not api.token_present():
        eprint("(no token available: plan shows desired state only, live diff skipped)")
        return
    current, etag, dns = read_live(api, args.state_dir_obj)
    args.state_dir_obj.save_live_snapshot(current, etag, dns)
    print(f"live policy read (ETag {etag})")
    diff = semantic_diff(current, cand, index_names(bundle["names"]))
    if not diff:
        print("  (semantic no-op: live policy already equals the candidate)")
    for line in diff:
        print(line)
    # drift vs last applied baseline
    base = load_base(args.state_dir_obj)
    if base is None:
        print("\nNO ADOPTION BASELINE: run `tailscale-sync adopt` once after reviewing this plan.")
    elif canon(base) != canon(current):
        print("\nDRIFT: the live policy changed since the last applied/adopted baseline - resolve deliberately:")
        for line in semantic_diff(base, current, {}):
            print("  live-vs-baseline " + line)
    if bundle["dns"].get("manage"):
        print_dns_plan(dns, bundle["dns"])


def load_base(state):
    b = state.load("base.json")
    return json.loads(b) if b else None


def print_dns_plan(dns, desired):
    print("\ntailnet DNS (managed=on):")
    if dns is None:
        print("  (live unreadable - DNS phase will be refused)")
        return
    if desired.get("magicDNS") is not None and desired["magicDNS"] != dns["magicDNS"]:
        print(f"  magicDNS: {dns['magicDNS']} -> {desired['magicDNS']}")
    if desired.get("overrideLocalDNS") is not None and desired["overrideLocalDNS"] != dns.get("overrideLocalDNS"):
        print(f"  overrideLocalDNS: {dns.get('overrideLocalDNS')} -> {desired['overrideLocalDNS']}")
    if desired.get("nameservers"):
        if canon(sorted(desired["nameservers"])) != canon(sorted(dns["nameservers"])):
            print(f"  nameservers: {dns['nameservers']} -> {desired['nameservers']}")
    if desired.get("searchPaths"):
        if canon(sorted(desired["searchPaths"])) != canon(sorted(dns["searchPaths"])):
            print(f"  searchPaths: {dns['searchPaths']} -> {desired['searchPaths']}")
    for zone, rs in sorted((desired.get("splitDNS") or {}).items()):
        cur = sorted(dns["splitDNS"].get(zone, []))
        print(f"  splitDNS {zone}: {'(absent)' if cur == [] else cur} -> {sorted(rs)}")
    for zone in sorted(desired.get("remove", {}).get("splitDNS", [])):
        print(f"  splitDNS {zone}: WILL BE DELETED (explicit dns.remove)")


def api_for(args, bundle, optional=False):
    # production reads the sops-mounted path from meta; tests may override the path only
    # (never the token VALUE - this process is the only thing that ever holds it)
    path = getattr(args, "token_file", None) or bundle["meta"]["apiTokenPath"]
    token = Token(path)
    try:
        token.load(optional=optional)
    except Fail:
        if not optional:
            raise
    api = API(bundle["meta"]["tailnet"], host=args.api_host, token=token)
    api.token_present = token.present
    return api if token.present() or optional else None


def require_adoption(args, current):
    base = load_base(args.state_dir_obj)
    if base is None:
        raise Fail("first adoption required: review `tailscale-sync plan`, then run "
                   "`tailscale-sync adopt` to record the live baseline before the first apply", 4)
    if canon(base) != canon(current):
        raise Fail("DRIFT vs the last applied baseline - someone edited the tailnet outside Nix. "
                   "Re-run plan, understand the live-vs-baseline diff, then re-adopt or fix Nix. "
                   "Refusing to overwrite.", 4)


def cmd_adopt(args, out):
    bundle = build_state(args)
    api = api_for(args, bundle)
    current, etag, dns = read_live(api, args.state_dir_obj)
    args.state_dir_obj.save("base.json", canon(current).encode())
    args.state_dir_obj.save("base-meta.json", json.dumps({
        "etag": etag, "sha256": hashlib.sha256(canon(current).encode()).hexdigest(),
        "ts": datetime.now(timezone.utc).isoformat(),
        "renderedSha256": bundle["sha"],
    }).encode())
    if dns is not None:
        args.state_dir_obj.save("dns-base.json", canon(dns).encode())
    print(f"adopted live policy (ETag {etag}) as the baseline. The next `plan` shows the Nix-vs-live diff;")
    print("apply stays BLOCKED until that diff is reviewed. No writes performed.")


def do_dns_phase(args, bundle, api):
    """Sequenced AFTER the policy phase succeeded. Per-field opt-in, preserve-rest,
    re-read for concurrency, no ETag documented -> single-writer disclosed in the runbook."""
    desired = bundle["dns"]
    if not desired.get("manage"):
        return "unmanaged"
    live = api.dns()
    changes = []
    if desired.get("magicDNS") is not None and desired["magicDNS"] != live["magicDNS"]:
        changes.append(("preferences", {"magicDNS": desired["magicDNS"]}))
    # overrideLocalDNS: the stable /dns/preferences contract carries magicDNS only
    # (verified against the official v2 Go client); the Nix module asserts it stays null.
    if desired.get("overrideLocalDNS") is not None:
        raise Fail("dns.overrideLocalDNS was declared, but the stable DNS API cannot write "
                   "it (alpha /dns/configuration only) - refusing to guess", 2)
    if desired.get("nameservers") and canon(sorted(desired["nameservers"])) != canon(sorted(live["nameservers"])):
        changes.append(("nameservers", {"dns": desired["nameservers"]}))
    if desired.get("remove", {}).get("nameservers") and live["nameservers"]:
        changes.append(("nameservers", {"dns": []}))
    if desired.get("searchPaths") and canon(sorted(desired["searchPaths"])) != canon(sorted(live["searchPaths"])):
        changes.append(("searchpaths", {"searchPaths": desired["searchPaths"]}))
    if desired.get("remove", {}).get("searchPaths") and live["searchPaths"]:
        changes.append(("searchpaths", {"searchPaths": []}))
    sd_changes = {}
    for zone, rs in (desired.get("splitDNS") or {}).items():
        if canon(sorted(rs)) != canon(sorted(live["splitDNS"].get(zone, []))):
            sd_changes[zone] = rs
    for zone in desired.get("remove", {}).get("splitDNS", []):
        sd_changes[zone] = None  # PATCH null = explicit delete of that zone
    did = []
    for sub, body in changes:
        if sub == "preferences-full":
            api.dns_post("preferences", body)
        else:
            api.dns_post(sub, body)
        did.append(sub)
    if sd_changes:
        # PATCH merge semantics: only named zones change; everything else survives.
        api.dns_post("split-dns", sd_changes, method="PATCH")
        did.append(f"split-dns({len(sd_changes)} zones)")
    if did:
        verify = api.dns()
        args.state_dir_obj.save("dns-last.json", canon(verify).encode())
        print("DNS phase applied: " + ", ".join(did))
        print("readback: " + canon(verify)[:200])
    else:
        print("DNS phase: already in sync (no writes)")
    return ",".join(did) if did else "noop"


def cmd_validate(args, out):
    bundle = build_state(args)
    cand = json.loads(bundle["candidate"])
    errors, warnings, flags = preflight(cand, index_names(bundle["names"]), bundle["meta"], bundle["dns"])
    report(bundle, errors, warnings, flags, out)
    if errors:
        raise Fail("preflight FAILED", 2)
    api = api_for(args, bundle)
    api.validate(bundle["candidate"])
    print("official validation: ALL TESTS PASS (no writes)")


def cmd_apply(args, out):
    # 1. lock + single evaluation
    lock = acquire_lock(args.state_dir_obj)
    try:
        bundle = build_state(args)
        cand = json.loads(bundle["candidate"])
        errors, warnings, flags = preflight(cand, index_names(bundle["names"]), bundle["meta"], bundle["dns"])
        report(bundle, errors, warnings, flags, out)
        if errors:
            raise Fail("preflight FAILED", 2)
        if flags:
            for name, why in flags:
                eprint(f"REVIEW BLOCK {name}: {why}")
            raise Fail("review flags block apply; accept each in-repo via reviewFlagsAllow (dated) or fix the grant", 2)
        api = api_for(args, bundle)
        # 2. live state + ETag + snapshot
        current, etag, dns = read_live(api, args.state_dir_obj)
        snap = args.state_dir_obj.save_live_snapshot(current, etag, dns)
        print(f"live snapshot: {snap}")
        # 3. adoption + drift gates
        require_adoption(args, current)
        errors2, warnings2, _ = preflight(cand, index_names(bundle["names"]), bundle["meta"],
                                          bundle["dns"], current=current)
        if errors2:
            for e in errors2:
                eprint("drift-guard: " + e)
            raise Fail("candidate conflicts with the live policy (see drift-guards)", 4)
        diff = semantic_diff(current, cand, index_names(bundle["names"]))
        if not diff:
            print("no semantic change vs live; still validating candidate (explicit apply)...")
        for line in diff:
            print(line)
        # 4. validate the EXACT candidate bytes
        api.validate(bundle["candidate"])
        print("official validation passed")
        if diff:
            # 4b. concurrency: ETag unchanged?
            current2, etag2 = api.get_policy()
            if etag2 != etag:
                raise Fail("the policy changed WHILE we validated (ETag moved). Nothing written; re-run.", 4)
            # 5. conditional write with the SAME bytes + read-back with bounded backoff
            def readback_matches():
                r, _ = api.get_policy()
                return canon(r) == canon(cand)
            try:
                api.set_policy_if_match(bundle["candidate"], etag)
            except Ambiguous:
                # ambiguous write outcome: NEVER blindly retry - read back
                eprint("write outcome ambiguous; reading back to establish state...")
                for attempt in range(4):
                    if readback_matches():
                        print("readback: the policy DID apply. Treating as success, verify manually.")
                        break
                    time.sleep(1.5 * (attempt + 1))
                else:
                    raise Fail("mutation outcome UNKNOWN (ambiguous write, readback still differs). "
                               f"Recovery: live bytes preserved at {snap} (ETag {etag}); "
                               "inspect the tailnet before retrying.", 6)
            except Fail as e:
                if "412" in str(e) or "409" in str(e):
                    raise
                # server-side rejection (incl. failing native tests): nothing applied
                raise
            if not readback_matches():
                for attempt in range(3):
                    time.sleep(1.0)
                    if readback_matches():
                        break
                else:
                    raise Fail("applied policy does NOT match the candidate on readback - stop, "
                               f"recover from {snap}", 6)
            print("policy applied and verified by readback")
        # 6. persist success state
        args.state_dir_obj.save("base.json", canon(cand).encode())
        args.state_dir_obj.save("applied.json", canon(cand).encode())
        args.state_dir_obj.save("applied-meta.json", json.dumps({
            "sha256": bundle["sha"], "etagPrior": etag,
            "ts": datetime.now(timezone.utc).isoformat(),
            "snapshot": snap,
        }).encode())
        # 7. DNS phase, separate + sequenced
        try:
            do_dns_phase(args, bundle, api)
        except Fail as e:
            eprint(f"PARTIAL FAILURE: policy phase applied, DNS phase FAILED: {e}")
            eprint("Policy state: verified applied. DNS state: live (unchanged or partially "
                   "changed - run `tailscale-sync dns-status` to see exactly; recovery per the runbook).")
            raise Fail("DNS phase failed after policy apply", 6)
        print("apply complete")
    finally:
        release_lock(lock)


def acquire_lock(state):
    state.ensure()
    path = os.path.join(state.dir, ".lock")
    try:
        fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    except FileExistsError:
        try:
            pid = int(open(path).read().strip())
            os.kill(pid, 0)
            raise Fail(f"another tailscale-sync (pid {pid}) holds {path}", 4)
        except (ValueError, ProcessLookupError):
            os.unlink(path)
            return acquire_lock(state)
    os.write(fd, str(os.getpid()).encode())
    os.close(fd)
    return path


def release_lock(path):
    try:
        os.unlink(path)
    except OSError:
        pass


def cmd_tags(args, out):
    bundle = build_state(args)
    api = api_for(args, bundle)
    devices = api.devices()
    declared = bundle["meta"]["tagsByHost"]
    managed_tags = set(bundle["meta"]["tagOwners"])
    print(f"{'DEVICE':<28} {'IDENTITY':<20} LIVE TAGS                 DECLARED (Nix)      VERDICT")
    drift = []
    for d in devices:
        name = d.get("name", "?")
        host_key = next((h for h in declared if name.split(".")[0] == h), None)
        want = set(declared.get(host_key, [])) if host_key else set()
        have = set(d.get("tags", []) or [])
        unmanaged = have - managed_tags
        verdict = "ok"
        if have != want:
            verdict = "DRIFT"
            drift.append((d["id"], name, sorted(want), sorted(have), sorted(unmanaged)))
        if unmanaged and bundle["meta"]["tagsProtectUnmanaged"]:
            verdict += " (protected: unmanaged tags present)"
        print(f"{name:<28} {d.get('user', ''):<20} {' '.join(sorted(have)) or '-':<25} "
              f"{' '.join(sorted(want)) or '-':<17} {verdict}")
    if not drift:
        print("no tag drift")
        return
    if not args.apply:
        print(f"\n{len(drift)} device(s) drift. Reconcile explicitly with --apply (needs tags.reconcile=true in Nix).")
        return
    if not bundle["meta"]["tagsReconcile"]:
        raise Fail("MODULES.networking.tailscalePolicy.tags.reconcile is false - refusing to rewrite tags", 2)
    for dev_id, name, want, have, unmanaged in drift:
        if unmanaged and bundle["meta"]["tagsProtectUnmanaged"]:
            eprint(f"skipping {name}: carries tags outside every tagOwners set ({unmanaged})")
            continue
        if not want:
            eprint(f"skipping {name}: no declared tags (never strip to empty implicitly)")
            continue
        api.set_device_tags(dev_id, want)
        print(f"re-tagged {name}: {have} -> {want}")


def cmd_dns_status(args, out):
    bundle = build_state(args)
    api = api_for(args, bundle)
    live = api.dns()
    print("live tailnet DNS:")
    print(json.dumps(live, indent=2, sort_keys=True))
    desired = bundle["dns"]
    print("\nNix-desired (manage=%s; unmanaged fields are PRESERVED, never cleared):" % desired.get("manage"))
    print(json.dumps(desired, indent=2, sort_keys=True))
    args.state_dir_obj.save("dns-live.json", canon(live).encode())


def cmd_rollback(args, out):
    # explicit recovery: re-adopt a stored live snapshot as the baseline (no tailnet write)
    src = args.snapshot
    data = open(src, "rb").read()
    obj = json.loads(data)
    if args.apply:
        raise Fail("rollback never auto-writes: the recovered policy must be reviewed against the "
                   "CURRENT tailnet. Steps: 1) `tailscale-sync adopt` (re-baselines to live), "
                   f"2) diff {src} vs live (plan), 3) if restoring is decided, paste the reviewed "
                   "bytes back via the console or a reviewed Nix change that reproduces them.", 2)
    print(f"(dry) snapshot {src}: {len(obj)} sections, tests={len(obj.get('tests', []))}")


def report(bundle, errors, warnings, flags, out):
    meta = bundle["meta"]
    print(f"tailnet: {meta['tailnet']}  authority: {meta['authority']}  "
          f"renderedBy: {meta['renderedBy']}  candidate sha256: {bundle['sha']}")
    cand = json.loads(bundle["candidate"])
    print(f"sections: {sorted(cand)}  tests: {len(cand.get('tests', []))}  "
          f"sshTests: {len(cand.get('sshTests', []))}  grants: {len(cand.get('grants', []))}")
    for w in warnings:
        print("WARN: " + w)
    for name, why in flags:
        print(f"REVIEW-FLAG (blocks apply): {name}: {why}")
    for e in errors:
        print("ERROR: " + e)


# --------------------------------------------------------------------------- mock mode

class MockHandler(http.server.BaseHTTPRequestHandler):
    """A stand-in Tailscale API for offline tests (no real credentials, no network).
    Serves: GET/POST acl, POST acl/validate, dns/*, devices, device tags. Scripted
    behaviour comes from files in the mock dir (live.json, etag, fail-validate, ...)."""

    def log_message(self, *a):
        pass

    @property
    def mockdir(self):
        return self.server.mockdir

    def _read(self):
        n = int(self.headers.get("Content-Length", 0))
        return self.rfile.read(n) if n else b""

    def _send(self, code, body=b"", headers=None):
        self.send_response(code)
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _log(self, entry):
        with open(os.path.join(self.mockdir, "requests.log"), "a") as f:
            f.write(json.dumps(entry) + "\n")

    def _auth_ok(self):
        auth = self.headers.get("Authorization", "")
        expected_file = os.path.join(self.mockdir, "expected-token")
        expected = open(expected_file).read().strip() if os.path.exists(expected_file) else "mock-token"
        return auth == "Bearer " + expected or os.environ.get("TAILSCALE_SYNC_MOCK_ALLOW_ANY_TOKEN")

    def do_GET(self):
        body = self._read()
        self._log({"m": "GET", "p": self.path, "body": body.decode("utf-8", "replace")})
        if not self._auth_ok():
            self._send(401, b'{"message":"mock: bad token"}')
            return
        if self.path.endswith("/acl"):
            live = open(os.path.join(self.mockdir, "live.json")).read().strip()
            etag = open(os.path.join(self.mockdir, "etag")).read().strip()
            self._send(200, live.encode(), {"ETag": etag})
            # deterministic 412 test: a "concurrent writer" lands AFTER the tool's
            # second GET (its ETag recheck), so the following If-Match POST must 412.
            if os.path.exists(os.path.join(self.mockdir, "flip-on-validate")):
                n = self.server.get_acl_count = getattr(self.server, "get_acl_count", 0) + 1
                if n == 2:
                    open(os.path.join(self.mockdir, "etag"), "w").write('"stolen"')
        elif "/dns/" in self.path:
            sub = self.path.split("/dns/")[1]
            f = os.path.join(self.mockdir, f"dns-{sub}.json")
            if os.path.exists(f):
                self._send(200, open(f, "rb").read())
            else:
                self._send(200, b"{}")
        elif self.path.endswith("/devices") or "/devices?" in self.path:
            f = os.path.join(self.mockdir, "devices.json")
            self._send(200, open(f, "rb").read() if os.path.exists(f) else b'{"devices": []}')
        elif "/tags" in self.path and self.path.startswith("/api"):
            self._send(200, b"[]")
        else:
            self._send(404, b'{"message":"mock 404"}')

    def _mutating(self):
        return self.path.endswith("/acl") or "/dns/" in self.path or self.path.endswith("/tags")

    def do_POST(self):
        body = self._read()
        self._log({"m": "POST", "p": self.path,
                   "ifmatch": self.headers.get("If-Match", ""),
                   "ctype": self.headers.get("Content-Type", ""),
                   "sha256": hashlib.sha256(body).hexdigest()})
        auth = self.headers.get("Authorization", "")
        if not self._auth_ok():
            self._send(401, b'{"message":"mock: bad token"}')
            return
        if self.path.endswith("/acl/validate"):
            if os.path.exists(os.path.join(self.mockdir, "fail-validate-raw")):
                # send the file bytes verbatim: the ambiguity test needs a NON-JSON body
                self._send(200, open(os.path.join(self.mockdir, "fail-validate-raw"), "rb").read())
            elif os.path.exists(os.path.join(self.mockdir, "fail-validate")):
                detail = json.loads(open(os.path.join(self.mockdir, "fail-validate")).read().strip())
                self._send(200, json.dumps(detail).encode())
            else:
                # the LIVE pass shape is 200 + `{}` (measured 2026-12-08); serve exactly that
                self._send(200, b"{}")
            return
        if self.path.endswith("/acl"):
            if os.path.exists(os.path.join(self.mockdir, "fail-apply")):
                detail = open(os.path.join(self.mockdir, "fail-apply")).read().strip()
                self._send(400, json.dumps({"message": detail, "data": []}).encode())
                return
            expected = open(os.path.join(self.mockdir, "etag")).read().strip().strip('"')
            got = (self.headers.get("If-Match") or "").strip().strip('"')
            if got != expected:
                self._send(412, b'{"message":"mock: etag mismatch"}')
                return
            open(os.path.join(self.mockdir, "live.json"), "wb").write(body)
            newtag = '"etag2"'
            open(os.path.join(self.mockdir, "etag"), "w").write(newtag)
            self._send(200, body, {"ETag": newtag})
            return
        if "/dns/" in self.path:
            open(os.path.join(self.mockdir, "requests-dns.log"), "a").write(json.dumps(
                {"p": self.path, "body": json.loads(body or b"null")}) + "\n")
            self._send(200, body)
            return
        if self.path.endswith("/tags"):
            self._send(200, body)
            return
        self._send(404, b'{"message":"mock 404"}')

    def do_PATCH(self):
        body = self._read()
        self._log({"m": "PATCH", "p": self.path})
        if "/dns/split-dns" in self.path:
            f = os.path.join(self.mockdir, "dns-split-dns.json")
            cur = json.loads(open(f).read()) if os.path.exists(f) else {}
            req = json.loads(body or b"{}")
            for k, v in req.items():
                if v is None:
                    cur.pop(k, None)
                else:
                    cur[k] = v
            open(f, "w").write(json.dumps(cur))
            self._send(200, json.dumps(cur).encode())
            return
        self._send(404, b'{"message":"mock 404"}')

    def do_PUT(self):
        self.do_POST()


def cmd_mock(args, out):
    """tailscale-sync mock serve --dir D : run a scripted mock API on 127.0.0.1:PORT."""
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", args.port), MockHandler)
    srv.mockdir = args.dir
    print(f"mock api on http://127.0.0.1:{args.port} serving {args.dir}", flush=True)
    srv.serve_forever()


# --------------------------------------------------------------------------- main

def main(argv=None):
    ap = argparse.ArgumentParser(prog="tailscale-sync", description=__doc__.splitlines()[0])
    ap.add_argument("--flake", default="/home/akos/Projects/nix",
                    help="flake (path or URL) holding the authority config")
    ap.add_argument("--host", default=None, help="authority host name (default: read hosts/hp convention via Nix)")
    ap.add_argument("--api-host", default=API_HOST_DEFAULT, help="API origin override (loopback for tests ONLY)")
    ap.add_argument("--token-file", default=None, help="token path override (tests); production uses meta.apiTokenPath")
    ap.add_argument("--state-dir", default=STATE_DIR_DEFAULT)
    ap.set_defaults(func=None)

    sub = ap.add_subparsers(dest="cmd")
    for name, h in [("check", "offline evaluation + preflight (no network)"),
                    ("render", "print the generated policy JSON"),
                    ("plan", "semantic live diff, no writes"),
                    ("validate", "preflight + official validation, no writes"),
                    ("apply", "full guarded apply"),
                    ("adopt", "record the live policy as the baseline (no writes)"),
                    ("dns-status", "read live tailnet DNS")]:
        sub.add_parser(name, help=h).set_defaults(func=name)
    p_tags = sub.add_parser("tags", help="device tag drift report")
    p_tags.add_argument("--apply", action="store_true",
                        help="reconcile tags (needs tags.reconcile = true in Nix)")
    p_tags.set_defaults(func="tags")
    rb = sub.add_parser("rollback", help="explicit recovery of a snapshot")
    rb.add_argument("--snapshot", required=True)
    rb.add_argument("--apply", action="store_true")
    rb.set_defaults(func="rollback")

    mk = sub.add_parser("mock", help="(tests) scripted mock API")
    mks = mk.add_subparsers(dest="subcmd")
    ms = mks.add_parser("serve")
    ms.add_argument("--dir", required=True)
    ms.add_argument("--port", type=int, default=18443)
    ms.set_defaults(func="mock-serve")

    args = ap.parse_args(argv)
    if args.func is None:
        ap.print_help()
        return 0
    if args.func == "mock-serve":
        args.dir = args.dir
        cmd_mock(args, sys.stdout)
        return 0

    args.state_dir_obj = State(args.state_dir)

    # default authority host: the one hp per the fleet design (documented safe default)
    if args.host is None:
        args.host = os.environ.get("TAILSCALE_SYNC_HOST", "hp")

    try:
        cmd = args.func
        if cmd == "check":
            cmd_check(args, sys.stdout)
        elif cmd == "render":
            cmd_render(args, sys.stdout)
        elif cmd == "plan":
            cmd_plan(args, sys.stdout)
        elif cmd == "validate":
            cmd_validate(args, sys.stdout)
        elif cmd == "apply":
            cmd_apply(args, sys.stdout)
        elif cmd == "adopt":
            cmd_adopt(args, sys.stdout)
        elif cmd == "tags":
            cmd_tags(args, sys.stdout)
        elif cmd == "dns-status":
            cmd_dns_status(args, sys.stdout)
        elif cmd == "rollback":
            cmd_rollback(args, sys.stdout)
        else:
            ap.print_help()
        return 0
    except Fail as e:
        eprint(f"tailscale-sync: {e}")
        return e.code
    except KeyboardInterrupt:
        return 130


if __name__ == "__main__":
    sys.exit(main())
