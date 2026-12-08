"""Mock-API integration suite for tailscale-sync (no network, no secrets).

Run:  python3 tests/tailscale-sync-test.py
Each scenario builds a synthetic policy bundle (the documented TAILSCALE_SYNC_BUNDLE_DIR
seam), starts the tool's built-in scripted mock API on loopback, runs the real tool as a
subprocess, and asserts exit codes + the EXACT recorded request sequence/bodies + the
state-dir side effects (permissions included). Scenario list at the bottom + module doc
of tailscale-sync.py.
"""

import hashlib
import json
import os
import shutil
import socket
import subprocess
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
# packaged/in-sandbox runs point the seam at the store-copied script
TOOL = os.environ.get("TAILSCALE_SYNC_TOOL", os.path.join(REPO, "packages", "tailscale-sync.py"))
TOKEN_VALUE = "synthetic-SECRET-token-8f3a21-never-leak"
PORT = 18923
MOCKS = []

CANDIDATE = {
    "grants": [
        {"src": ["autogroup:member"], "dst": ["hp"], "ip": ["tcp:22"]},
        {"src": ["autogroup:member"], "dst": ["hp"], "ip": ["udp:53", "tcp:53"]},
    ],
    "groups": {"operators": ["ops@example.com"]},
    "hosts": {"hp": "100.92.36.52"},
    "tagOwners": {"tag:management": ["autogroup:member"]},
    "tests": [{"src": "autogroup:member", "proto": "tcp", "accept": ["hp:22"]}],
}
# a live policy that is a SUPERSET of the candidate (extra grant, no extra tests):
# candidate-vs-live is then a legitimate change, and the test-removal guard stays silent.
LIVE_OTHER = json.loads(json.dumps(CANDIDATE))
LIVE_OTHER["grants"].append({"src": ["group:operators"], "dst": ["hp"], "ip": ["tcp:443"]})

DEFAULT_DNS = {
    "manage": False, "magicDNS": None, "overrideLocalDNS": None,
    "nameservers": [], "searchPaths": [], "splitDNS": {},
    "remove": {"nameservers": False, "searchPaths": False, "splitDNS": []},
}


def build_bundle(d, dns=None, policy=None):
    policy = policy or CANDIDATE
    dns = dns or DEFAULT_DNS
    meta = {
        "tailnet": "tailtest",
        "authority": "hp",
        "renderedBy": "hp",
        "apiTokenPath": os.path.join(d, "token"),
        "tagsByHost": {"hp": ["tag:management"]},
        "tagOwners": {"tag:management": ["autogroup:member"]},
        "allowTestRemoval": False, "tagsReconcile": False, "tagsProtectUnmanaged": True,
        "reviewFlagsAllow": ["broad-grant-transit"],
    }
    os.makedirs(d, exist_ok=True)
    pb = json.dumps(policy, sort_keys=True).encode()
    open(os.path.join(d, "policy.json"), "wb").write(pb)
    open(os.path.join(d, "sha256"), "w").write(hashlib.sha256(pb).hexdigest())
    open(os.path.join(d, "check-names.json"), "w").write(json.dumps(
        [{"name": "members-ssh-hp", "doc": "recovery", "test": CANDIDATE["tests"][0]}]))
    open(os.path.join(d, "dns-desired.json"), "w").write(json.dumps(dns))
    open(os.path.join(d, "meta.json"), "w").write(json.dumps(meta))
    tok = os.path.join(d, "token")
    open(tok, "w").write(TOKEN_VALUE)
    os.chmod(tok, 0o400)
    return d


class Mock:
    def __init__(self, dir, live, dns_live=None, devices=None):
        self.dir = dir
        os.makedirs(dir, exist_ok=True)
        open(os.path.join(dir, "live.json"), "w").write(json.dumps(live))
        open(os.path.join(dir, "etag"), "w").write('W/"abc123"')
        dns_live = dns_live or {"magicDNS": True}
        open(os.path.join(dir, "dns-preferences.json"), "w").write(
            json.dumps({"magicDNS": dns_live.get("magicDNS", True)}))
        open(os.path.join(dir, "dns-nameservers.json"), "w").write(
            json.dumps({"dns": dns_live.get("nameservers", [])}))
        open(os.path.join(dir, "dns-searchpaths.json"), "w").write(
            json.dumps({"searchPaths": dns_live.get("searchPaths", [])}))
        open(os.path.join(dir, "dns-split-dns.json"), "w").write(
            json.dumps(dns_live.get("splitDNS", {})))
        open(os.path.join(dir, "devices.json"), "w").write(json.dumps(
            {"devices": devices or [{"id": "n1", "name": "hp", "user": "o@e.com",
                                     "tags": ["tag:management"]}]}))
        # the mock authenticates against the SAME synthetic token the bundle names, so a
        # wrong token really does 401 (secret-scan / unauth depend on this).
        open(os.path.join(dir, "expected-token"), "w").write(TOKEN_VALUE)
        self.proc = subprocess.Popen(
            [sys.executable, TOOL, "mock", "serve", "--dir", dir, "--port", str(PORT)],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env={**os.environ})
        MOCKS.append(self)
        for _ in range(100):
            try:
                socket.create_connection(("127.0.0.1", PORT), 0.1).close()
                return
            except OSError:
                time.sleep(0.05)
        raise RuntimeError("mock did not start")

    def stop(self):
        self.proc.terminate()
        try:
            self.proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.proc.kill()
        if self in MOCKS:
            MOCKS.remove(self)

    def reset_log(self):
        open(os.path.join(self.dir, "requests.log"), "w").close()

    def requests(self):
        p = os.path.join(self.dir, "requests.log")
        if not os.path.exists(p):
            return []
        return [json.loads(l) for l in open(p) if l.strip()]

    def posts(self):
        return [r for r in self.requests() if r["m"] in ("POST", "PATCH", "PUT")]

    def writes(self):
        """MUTATING calls only - acl/validate is a validation endpoint, never a write."""
        return [r for r in self.posts()
                if not r["p"].endswith("acl/validate")
                and (r["p"].endswith("/acl") or "/dns/" in r["p"] or r["p"].endswith("/tags"))]

    def mutating(self):
        return self.writes()

    def set(self, name, content):
        open(os.path.join(self.dir, name), "w").write(content)


def run(args, bundle_dir, state_dir, env_extra=None, expect=None):
    env = {**os.environ,
           "TAILSCALE_SYNC_BUNDLE_DIR": bundle_dir,
           "TAILSCALE_SYNC_MOCK_HTTP": "1",
           "TAILSCALE_SYNC_HOST": "hp"}
    env.update(env_extra or {})
    p = subprocess.run([sys.executable, TOOL, "--api-host", f"127.0.0.1:{PORT}",
                        "--state-dir", state_dir] + args,
                       capture_output=True, text=True, env=env, timeout=90)
    if expect is not None and p.returncode != expect:
        raise AssertionError(
            f"{' '.join(args)}: exit {p.returncode} != {expect}\n"
            f"STDOUT ...{p.stdout[-600:]}\nSTDERR ...{p.stderr[-600:]}")
    return p


def scenario(name):
    def deco(fn):
        def wrapper():
            root = os.path.join(os.environ.get("TAILSCALE_SYNC_TEST_DIR", "/tmp"), "ts-sync-test-" + name)
            shutil.rmtree(root, ignore_errors=True)
            bundle = build_bundle(os.path.join(root, "bundle"))
            state = os.path.join(root, "state")
            try:
                fn(bundle, state, root)
                print(f"  PASS  {name}")
                return True
            except Exception as e:
                print(f"  FAIL  {name}: {e}")
                return False
            finally:
                for m in list(MOCKS):
                    m.stop()
        wrapper.__name__ = name
        return wrapper
    return deco


# --------------------------------------------------------------------------- scenarios

@scenario("happy-validate")
def s_validate(bundle, state, root):
    mock = Mock(os.path.join(root, "mock"), CANDIDATE)
    run(["validate"], bundle, state, expect=0)
    assert mock.writes() == [], "validate must never reach a write endpoint"
    posts = mock.posts()
    assert posts and all(r["p"].endswith("acl/validate") for r in posts), posts
    v = posts[0]
    assert v["sha256"] == hashlib.sha256(
        open(os.path.join(bundle, "policy.json"), "rb").read()).hexdigest()
    assert v["ctype"] == "application/json"


@scenario("no-writes-offline")
def s_check(bundle, state, root):
    mock = Mock(os.path.join(root, "mock"), CANDIDATE)
    r = run(["check"], bundle, state, expect=0)
    assert "preflight: OK" in r.stdout
    assert mock.requests() == [], mock.requests()
    r = run(["render"], bundle, state, expect=0)
    assert json.loads(r.stdout) == CANDIDATE
    assert mock.requests() == []
    # offline check works with the secret GONE (never opens the token)
    os.unlink(os.path.join(bundle, "token"))
    run(["check"], bundle, state, expect=0)
    assert mock.requests() == []


@scenario("happy-apply")
def s_apply(bundle, state, root):
    mock = Mock(os.path.join(root, "mock"), LIVE_OTHER)
    run(["adopt"], bundle, state, expect=0)
    mock.reset_log()
    r = run(["apply"], bundle, state, expect=0)
    kinds = [(x["m"], "/acl/validate" if x["p"].endswith("acl/validate") else "/acl")
             for x in mock.requests()
             if x["p"].endswith("acl") or x["p"].endswith("acl/validate")]
    # read -> validate candidate -> recheck ETag -> conditional write -> readback
    assert kinds == [("GET", "/acl"), ("POST", "/acl/validate"), ("GET", "/acl"),
                     ("POST", "/acl"), ("GET", "/acl")], kinds
    val = next(x for x in mock.requests() if x["p"].endswith("acl/validate"))
    post = next(x for x in mock.requests() if x["p"].endswith("/acl") and x["m"] == "POST")
    assert val["sha256"] == post["sha256"], "validate bytes != apply bytes"
    assert "abc123" in post["ifmatch"], post["ifmatch"]
    assert "applied and verified by readback" in r.stdout
    assert json.load(open(os.path.join(state, "base.json"))) == CANDIDATE
    snaps = [f for f in os.listdir(state) if f.startswith("live-2")]
    assert snaps, os.listdir(state)
    assert TOKEN_VALUE not in open(os.path.join(state, snaps[0])).read()
    assert os.stat(state).st_mode & 0o777 == 0o700
    for f in os.listdir(state):
        if f == ".lock":
            continue
        assert os.stat(os.path.join(state, f)).st_mode & 0o777 == 0o600, f


@scenario("semantic-200-fail")
def s_semfail(bundle, state, root):
    mock = Mock(os.path.join(root, "mock"), LIVE_OTHER)
    mock.set("fail-validate", json.dumps({
        "message": "ACL validation failed",
        "data": [{"user": "autogroup:member",
                  "errors": ["expected accept hp:22, got denied"]}]}))
    run(["adopt"], bundle, state, expect=0)
    r = run(["apply"], bundle, state, expect=3)
    assert "expected accept hp:22" in (r.stderr + r.stdout)
    assert mock.writes() == [], mock.posts()      # semantic failure => zero mutations
    assert any(x["p"].endswith("acl/validate") for x in mock.posts())
    # the live policy MUST be untouched
    assert json.load(open(os.path.join(mock.dir, "live.json"))) == LIVE_OTHER


@scenario("ambiguous-body")
def s_ambiguous(bundle, state, root):
    mock = Mock(os.path.join(root, "mock"), LIVE_OTHER)
    mock.set("fail-validate-raw", "this is not json {{{")
    run(["adopt"], bundle, state, expect=0)
    r = run(["apply"], bundle, state, expect=6)
    assert "unparseable" in (r.stderr + r.stdout).lower()
    assert mock.writes() == []


@scenario("unauth")
def s_unauth(bundle, state, root):
    mock = Mock(os.path.join(root, "mock"), LIVE_OTHER)
    tok = os.path.join(bundle, "token")
    os.chmod(tok, 0o600)
    open(tok, "w").write("wrong-token")
    os.chmod(tok, 0o400)
    r = run(["plan"], bundle, state, expect=5)
    assert "401" in (r.stderr + r.stdout) or "token" in (r.stderr + r.stdout)
    assert mock.mutating() == []
    r = run(["apply"], bundle, state, expect=5)
    assert mock.mutating() == []


@scenario("stale-etag")
def s_stale(bundle, state, root):
    mock = Mock(os.path.join(root, "mock"), LIVE_OTHER)
    run(["adopt"], bundle, state, expect=0)
    mock.reset_log()
    # deterministic concurrency: the mock's etag is stolen the instant validation passes
    mock.set("flip-on-validate", "")
    r = run(["apply"], bundle, state, expect=4)
    out = r.stderr + r.stdout
    assert "412" in out or "stale" in out.lower(), out[-300:]
    posts = [x for x in mock.mutating() if x["p"].endswith("/acl")]
    assert len(posts) == 1, posts          # the rejected write; never an unconditional retry
    assert not any("/dns/" in x["p"] for x in mock.mutating()), "no DNS writes after a lost race"
    assert json.load(open(os.path.join(mock.dir, "live.json"))) == LIVE_OTHER
    # the state dir must NOT claim the write happened
    assert not os.path.exists(os.path.join(state, "applied.json"))


@scenario("idempotent")
def s_idem(bundle, state, root):
    mock = Mock(os.path.join(root, "mock"), CANDIDATE)
    run(["adopt"], bundle, state, expect=0)
    mock.reset_log()
    r = run(["apply"], bundle, state, expect=0)
    posts = [x for x in mock.mutating() if x["p"].endswith("/acl")]
    assert posts == [], "semantic no-op must not POST /acl"
    assert any(x["p"].endswith("acl/validate") for x in mock.requests()), "validate still runs"
    assert "no semantic change" in r.stdout


@scenario("no-adoption-gate")
def s_noadopt(bundle, state, root):
    mock = Mock(os.path.join(root, "mock"), LIVE_OTHER)
    r = run(["apply"], bundle, state, expect=4)  # no baseline recorded yet
    assert "adopt" in (r.stderr + r.stdout)
    assert [x for x in mock.mutating() if x["p"].endswith("/acl")] == []


@scenario("drift-gate")
def s_drift(bundle, state, root):
    mock = Mock(os.path.join(root, "mock"), LIVE_OTHER)
    run(["adopt"], bundle, state, expect=0)
    # someone edits the tailnet outside Nix
    edited = json.loads(json.dumps(LIVE_OTHER))
    edited["hosts"]["rogue"] = "100.99.99.99"
    mock.set("live.json", json.dumps(edited))
    r = run(["apply"], bundle, state, expect=4)
    assert "DRIFT" in (r.stderr + r.stdout)
    assert [x for x in mock.mutating() if x["p"].endswith("/acl")] == []


@scenario("test-removal-block")
def s_removal(bundle, state, root):
    live = json.loads(json.dumps(CANDIDATE))
    live["tests"] = live["tests"] + [
        {"src": "autogroup:member", "proto": "tcp", "accept": ["hp:8443"]}]
    mock = Mock(os.path.join(root, "mock"), live)
    run(["adopt"], bundle, state, expect=0)
    r = run(["apply"], bundle, state, expect=4)
    assert "REMOVE" in (r.stderr + r.stdout) and "allowTestRemoval" in (r.stderr + r.stdout)
    assert mock.mutating() == []


@scenario("dns-preserve")
def s_dns(bundle, state, root):
    dns = dict(DEFAULT_DNS, manage=True, splitDNS={"hp": ["100.92.36.52"]})
    shutil.rmtree(bundle, ignore_errors=True)
    build_bundle(bundle, dns=dns)
    mock = Mock(os.path.join(root, "mock"), CANDIDATE, dns_live={
        "magicDNS": True, "nameservers": ["8.8.8.8"], "searchPaths": ["lan"],
        "splitDNS": {"other-tenant": ["1.2.3.4"]}})
    run(["adopt"], bundle, state, expect=0)
    mock.reset_log()
    run(["apply"], bundle, state, expect=0)
    patches = [x for x in mock.requests() if x["m"] == "PATCH" and "split-dns" in x["p"]]
    assert len(patches) == 1, patches
    merged = json.load(open(os.path.join(mock.dir, "dns-split-dns.json")))
    assert merged == {"other-tenant": ["1.2.3.4"], "hp": ["100.92.36.52"]}, merged
    assert json.load(open(os.path.join(mock.dir, "dns-nameservers.json"))) == {"dns": ["8.8.8.8"]}
    assert not [x for x in mock.mutating()
                if "nameservers" in x["p"] or "searchpaths" in x["p"]]


@scenario("dns-remove-explicit")
def s_dnsrm(bundle, state, root):
    dns = dict(DEFAULT_DNS, manage=True,
               remove={"nameservers": False, "searchPaths": False, "splitDNS": ["zombie"]})
    shutil.rmtree(bundle, ignore_errors=True)
    build_bundle(bundle, dns=dns)
    mock = Mock(os.path.join(root, "mock"), CANDIDATE, dns_live={
        "magicDNS": True, "splitDNS": {"zombie": ["9.9.9.9"], "keepme": ["5.5.5.5"]}})
    run(["adopt"], bundle, state, expect=0)
    run(["apply"], bundle, state, expect=0)
    merged = json.load(open(os.path.join(mock.dir, "dns-split-dns.json")))
    assert merged == {"keepme": ["5.5.5.5"]}, merged


@scenario("dns-off-means-silent")
def s_dnsoff(bundle, state, root):
    mock = Mock(os.path.join(root, "mock"), LIVE_OTHER)
    run(["adopt"], bundle, state, expect=0)
    mock.reset_log()
    run(["apply"], bundle, state, expect=0)
    assert not [x for x in mock.mutating() if "/dns/" in x["p"]], "dns.manage=false must never write DNS"


@scenario("secret-scan")
def s_secret(bundle, state, root):
    mock = Mock(os.path.join(root, "mock"), LIVE_OTHER)
    for cmd in ("check", "render", "validate", "plan"):
        r = run([cmd], bundle, state, expect=0)
        assert TOKEN_VALUE not in r.stdout and TOKEN_VALUE not in r.stderr, cmd
    run(["adopt"], bundle, state, expect=0)
    r = run(["apply"], bundle, state, expect=0)
    assert TOKEN_VALUE not in r.stdout and TOKEN_VALUE not in r.stderr
    for f in os.listdir(state):
        assert TOKEN_VALUE not in open(os.path.join(state, f), errors="replace").read(), f
    assert TOKEN_VALUE not in open(os.path.join(mock.dir, "requests.log")).read()


@scenario("token-perms")
def s_perms(bundle, state, root):
    mock = Mock(os.path.join(root, "mock"), LIVE_OTHER)
    tok = os.path.join(bundle, "token")
    os.chmod(tok, 0o444)
    r = run(["validate"], bundle, state, expect=5)
    assert "permission" in (r.stderr + r.stdout).lower()
    assert mock.mutating() == []


@scenario("missing-token")
def s_missing(bundle, state, root):
    mock = Mock(os.path.join(root, "mock"), LIVE_OTHER)
    os.unlink(os.path.join(bundle, "token"))
    r = run(["apply"], bundle, state, expect=5)
    assert mock.mutating() == []
    run(["check"], bundle, state, expect=0)  # offline path unaffected


@scenario("tags-report")
def s_tags(bundle, state, root):
    devices = [
        {"id": "n1", "name": "hp", "user": "o@e.com", "tags": ["tag:management"]},
        {"id": "n2", "name": "plain", "user": "o@e.com", "tags": ["tag:external-service"]},
    ]
    mock = Mock(os.path.join(root, "mock"), CANDIDATE, devices=devices)
    r = run(["tags"], bundle, state, expect=0)
    assert "DRIFT" in r.stdout
    assert "protected" in r.stdout
    assert not [x for x in mock.requests() if x["m"] == "POST" and x["p"].endswith("/tags")]
    r = run(["tags", "--apply"], bundle, state, expect=2)
    assert "reconcile" in (r.stderr + r.stdout)
    assert not [x for x in mock.requests() if x["m"] == "POST" and x["p"].endswith("/tags")]


@scenario("origin-pin")
def s_origin(bundle, state, root):
    r = run(["--api-host", "evil.example.com", "plan"], bundle, state, expect=2)
    assert "origin" in (r.stderr + r.stdout).lower()


@scenario("broad-grant-flag")
def s_flag(bundle, state, root):
    pol = json.loads(json.dumps(CANDIDATE))
    pol["grants"].append({"src": ["autogroup:member"], "dst": ["hp"], "ip": ["*:*"]})
    shutil.rmtree(bundle, ignore_errors=True)
    bundle = build_bundle(bundle, policy=pol)
    mock = Mock(os.path.join(root, "mock"), pol)
    # *: * transit is in reviewFlagsAllow -> allowed, surfaces as WARN only
    r = run(["check"], bundle, state, expect=0)
    assert "reviewFlagsAllow" in r.stdout
    pol2 = json.loads(json.dumps(pol))
    pol2["autoApprovers"] = {"routes": {"0.0.0.0/0": ["autogroup:member"]}}
    shutil.rmtree(bundle, ignore_errors=True)
    bundle = build_bundle(bundle, policy=pol2)
    r = run(["check"], bundle, state, expect=0)
    assert "REVIEW-FLAG" in r.stdout  # flagged; apply (not run here) would block on it


SCENARIOS = [
    s_validate, s_check, s_apply, s_semfail, s_ambiguous, s_unauth, s_stale,
    s_idem, s_noadopt, s_drift, s_removal, s_dns, s_dnsrm, s_dnsoff, s_secret,
    s_perms, s_missing, s_tags, s_origin, s_flag,
]


def main():
    print("tailscale-sync mock-API suite")
    failed = [fn.__name__ for fn in SCENARIOS if not fn()]
    print(f"\n{len(SCENARIOS) - len(failed)} passed, {len(failed)} failed"
          + (": " + ", ".join(failed) if failed else ""))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
