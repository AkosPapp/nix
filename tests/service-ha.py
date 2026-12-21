# Service-HA rehearsal script (S0-S6; scenario list in tests/service-ha.nix).
# Scenario ids refer to the list in tests/service-ha.nix's header.

import time

t0 = time.time()


def mark(name):
    print(f"### DRILL-TIMING {name}: {round(time.time() - t0, 1)}s", flush=True)


def alive_now(node):
    # single-shot probe (never poll - alive() polls FOR success; asserting
    # "not 200" with it inverts the wait and times out - measured)
    return node.succeed(
        "curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:8222/alive || echo 000"
    ).strip()


def alive(node):
    # poll: the unit being "active" (notify/simple) can precede rocket's
    # socket by a moment - wait for the real 200 (measured: an immediate
    # curl raced it once).
    node.wait_until_succeeds(
        "test \"$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:8222/alive || echo 000)\" = 200",
        timeout=60,
    )
    return "200"


with subtest("S0 boot: mesh up, resources connected, app on no boot path"):
    for n in (hp, akos01, pi1, pi2):
        n.wait_for_unit("multi-user.target")
    for n in (hp, akos01):
        n.wait_for_unit("drbd.service", timeout=180)
        n.succeed("ip -o -4 addr show dev tailscale0")
        n.wait_for_unit("drbd-reactor", timeout=180)
        for res in ("vaultwarden", "omniroute"):
            # all 3 peer connections ESTABLISHED => mesh complete (topology
            # is fixed: the other data host + pi1 + pi2 per side). events2
            # --now key:value lines verified against the pinned
            # drbdsetup_events2.c printers (the status --json variant with
            # combined filters never emitted what the greps expected -
            # measured).
            n.wait_until_succeeds(
                f"drbdsetup {res} events2 --now | grep -c 'connection:Connected' | grep -q 3",
                timeout=180,
            )
    # manage.vaultwarden=true means the promoter is the ONLY starter:
    # connected mesh, yet nothing started by anyone:
    for n in (hp, akos01):
        assert "inactive" in n.succeed("systemctl is-active vaultwarden || true")
        assert "inactive" in n.succeed("systemctl is-active ha-vaultwarden.target || true")
        assert "inactive" in n.succeed("systemctl is-active drbd-services@vaultwarden.target || true")
    # pi3 (reserved, inactive) never exists as a node here and never renders:
    hp.succeed("! grep -q pi3 /etc/drbd.conf")
    mark("S0")

with subtest("S1 blank zvols: plain promote REFUSED (prod's exit-17 'Need access to UpToDate data')"):
    # Measured (drbd-utils 9.34): the refusal surfaces as EXIT CODE 17 with
    # EMPTY stdout/stderr - 17 is the SS_-code whose string (verified in the
    # pinned drbd_strings.c) is exactly "Need access to UpToDate data"; the
    # text itself lands in the kernel log via the drbd helper, not drbdadm's
    # stdout. Assert the code (the prod-reported symptom) and that nothing
    # was half-promoted.
    for n in (akos01, hp):
        # (no inner single quotes: the driver shells the string through
        # its own quoting layer)
        out = n.succeed(
            "if drbdadm primary vaultwarden; then echo RC=0; else echo RC=$?; fi;"
            " dmesg | grep Need | tail -2 || true"
        )
        assert "RC=17" in out, out
        assert "Secondary" in n.succeed("drbdadm role vaultwarden")
    mark("S1")

with subtest("S2 RUNBOOK 10.1 cutover on origin akos01, promoter-driven"):
    # quiet the promoter while the storage is manipulated by hand (prod's
    # §10 bootstrap happens before the promoter even exists on disk; here
    # the switch is already deployed, so stop it explicitly)
    akos01.succeed("systemctl stop drbd-reactor")
    hp.succeed("systemctl stop drbd-reactor")
    akos01.succeed("systemctl stop vaultwarden || true")
    # No wipe-md/create-md here: the boot units made the fresh md on both
    # sides - that IS prod's post-§9 starting state for the §10 cutover
    # (measured: a re-wipe-mid-session wedges the resource; and it would
    # only duplicate what §9 already did).
    # THE one deliberate force (documented bootstrap with blank peer data)
    akos01.succeed("if drbdadm primary --force vaultwarden; then echo RC=0; else echo RC=$?; fi")
    assert "Primary" in akos01.succeed("drbdadm role vaultwarden")
    akos01.succeed("mkfs.ext4 -qL ha-vaultwarden /dev/drbd0")
    # the RUNBOOK's own alternates: no /etc/fstab entry exists (units are
    # the config surface), so start the mount unit by name
    akos01.succeed("systemctl start srv-ha-vaultwarden.mount")
    akos01.succeed("echo 'cutover-marker-S2' > /srv/ha/vaultwarden/drill-marker && sync")
    # the fresh ext4 root is root:root; prod's rsync -aHAX carries the real
    # ownership over - replicate the effect the app depends on (its unit's
    # StateDirectory= does NOT re-chown an existing bind target).
    akos01.succeed("chown vaultwarden:vaultwarden /srv/ha/vaultwarden && sync")
    akos01.succeed("systemctl stop srv-ha-vaultwarden.mount")

    # the exact RUNBOOK 10.1 cutover: reload + start the promoter's chain by
    # name (the promoter itself only ever acts on DRBD events; on a manual
    # bootstrap §10 starts the target directly - the identical unit graph
    # the promoter walks on failover, incl. its BindsTo=drbd-promote@ drop-in)
    akos01.succeed("systemctl daemon-reload && systemctl start drbd-reactor")
    rc = akos01.succeed("if systemctl start ha-vaultwarden.target; then echo RC=0; else echo RC=$?; fi; true")
    if "RC=0" not in rc:
        print("### DRILL-TARGET-START-FAIL\n" + akos01.succeed("systemctl status ha-vaultwarden.target vaultwarden.service drbd-promote@vaultwarden.service srv-ha-vaultwarden.mount var-lib-vaultwarden.mount --no-pager -l || true; journalctl -u drbd-reactor --no-pager | tail -40 || true"), flush=True)
    akos01.wait_for_unit("srv-ha-vaultwarden.mount", timeout=120)
    akos01.wait_for_unit("var-lib-vaultwarden.mount", timeout=60)
    akos01.wait_for_unit("ha-vaultwarden.target", timeout=60)
    akos01.wait_for_unit("vaultwarden.service", timeout=120)

    # takeover identity: the DRBD device backs /srv, the bind IS the app's
    # state dir, and the marker written pre-cutover under /srv reads back
    # from /var/lib (same inode view). The promote unit the chain pulled in
    # is the REACTOR's drop-in-wrapped drbd-promote@ (graph proof):
    assert "active" in akos01.succeed("systemctl is-active drbd-promote@vaultwarden.service")
    # the chain the target walked is the REACTOR's generated graph: its
    # drop-ins under /run/systemd/system wire ha-unlock -> drbd-promote@ ->
    # the mounts -> the app (and only the reactor writes these files)
    akos01.succeed("test -e /run/systemd/system/ha-vaultwarden.target.d/reactor.conf")
    akos01.succeed("grep -q 'drbd-promote@vaultwarden' /run/systemd/system/srv-ha-vaultwarden.mount.d/reactor.conf")
    srv_src = akos01.succeed("findmnt -n -o SOURCE /srv/ha/vaultwarden").strip()
    assert srv_src == "/dev/drbd0", srv_src
    # bind identity by inode, not by findmnt's SOURCE rendering (mountinfo
    # shows a bind's superblock source for the second view): same st_dev +
    # st_ino through BOTH paths = /var/lib IS the DRBD-backed view.
    ids = akos01.succeed("stat -c '%d:%i' /srv/ha/vaultwarden/drill-marker /var/lib/vaultwarden/drill-marker")
    a, b = ids.split()
    assert a == b, ids
    assert akos01.succeed("cat /var/lib/vaultwarden/drill-marker").strip() == "cutover-marker-S2"
    assert alive(akos01) == "200"
    akos01.succeed("echo 'post-app-write' >> /var/lib/vaultwarden/drill-marker && sync")

    # hp: promoter on; with a live Primary elsewhere it must NOT promote and
    # must NOT start the app. It only catches data up, ending
    # Secondary/UpToDate. (akos01's force-primary consider-uptodate marks
    # hp's copy outdated per DRBD doctrine - two blank new mds diverge by
    # birth; `drbdadm invalidate` - the standard "throw my stale copy away
    # and sync from the authoritative one" verb - starts that catch-up,
    # same as the real repair flow does.)
    hp.succeed("systemctl daemon-reload && systemctl start drbd-reactor")
    hp.succeed("drbdadm invalidate vaultwarden || true")
    # anchored to the LOCAL device line: 'exists device' (a looser grep also
    # matches the peer-device line's peer-disk:UpToDate and passes while the
    # local disk is still resyncing - measured: the crash then caught hp
    # SyncTarget mid-resync, disk Inconsistent, unpromotable)
    hp.wait_until_succeeds(
        "drbdsetup vaultwarden events2 --now | grep -E '^exists device ' | grep -q ' disk:UpToDate'",
        timeout=900,
    )
    assert "Secondary" in hp.succeed("drbdadm role vaultwarden")
    assert "inactive" in hp.succeed("systemctl is-active vaultwarden || true")
    assert "active" in akos01.succeed("systemctl is-active vaultwarden")
    mark("S2")

with subtest("S3 witnesses diskless-connected; quorum flags correct"):
    # shape-agnostic greps against the pretty-printed status JSON: a
    # witness shows disk "Diskless" + resource-level client true, a data
    # node's volume shows "quorum": true while connected.
    for w in (pi1, pi2):
        for res in ("vaultwarden", "omniroute"):
            w.wait_until_succeeds(
                f"drbdsetup {res} events2 --now | grep -c 'connection:Connected' | grep -q 3",
                timeout=180,
            )
        w.wait_until_succeeds(
            "drbdsetup vaultwarden events2 --now | grep -Eq 'disk:Diskless.*client:yes'",
            timeout=60,
        )
    for n in (hp, akos01):
        n.wait_until_succeeds(
            "drbdsetup vaultwarden events2 --now | grep -Eq 'quorum:yes'",
            timeout=60,
        )
    mark("S3")



# ---------------------------------------------------------------------------
# S4-S6: failover, quorum doctrine, start-only placement. Assertions follow
# OBSERVED behavior of the shipped stack (promoter + DRBD 9.3.4); the doctrine
# invariants that MUST hold are hard asserts: writes never silently ack,
# tiebreakers never re-establish lost quorum, never two writers, no automatic
# failback under start-only, rebalance-by-hand works.

def nft_script(node, script):
    # full nft FILE content via base64 temp file: immune to the driver's
    # shell-quoting layer (inline braces/quotes got mangled; nft -f scripts
    # additionally require table-scoped chain blocks, not one-liners).
    import base64 as _b64
    blob = _b64.b64encode(script.encode()).decode()
    node.succeed(f"echo {blob} | base64 -d > /tmp/drill.nft && nft -f /tmp/drill.nft")


def role(node, res):
    return node.succeed(f"drbdadm role {res}").strip()


def chain_state(node):
    st = node.succeed(
        "systemctl is-active vaultwarden || true; "
        "systemctl is-active ha-vaultwarden.target || true; "
        "findmnt -rn /srv/ha/vaultwarden | wc -l"
    ).split()
    return st[0], st[1], int(st[2])  # app, target, mountlines


with subtest("S4 failover: hard-crash origin -> hp promoter serves, marker readable"):
    t_crash = time.time()
    akos01.crash()
    # bounded: hp must promote and start the app (promoter on hp reacts to
    # the may-promote event created by the crash + quorum/tiebreaker math:
    # hp kept quorum with both tiebreakers on its side - RUNBOOK 4.4)
    try:
        hp.wait_until_succeeds("drbdadm role vaultwarden | grep -q Primary", timeout=120)
    except Exception:
        print("### DRILL-S4-DIAG status\n"
              + hp.succeed("drbdadm status vaultwarden; true"), flush=True)
        print("### DRILL-S4-DIAG events2\n"
              + hp.succeed("drbdsetup vaultwarden events2 --now | grep -E 'resource|connection:|quorum|role|disk|may_promote|promotion' || true"),
              flush=True)
        print("### DRILL-S4-DIAG reactor\n"
              + hp.succeed("systemctl status drbd-reactor --no-pager -l | head -12; journalctl -u drbd-reactor --no-pager | tail -25 || true"),
              flush=True)
        raise
    hp.wait_until_succeeds("systemctl is-active vaultwarden", timeout=60)
    failover_s = round(time.time() - t_crash, 1)
    print(f"### DRILL S4 failover took {failover_s}s after hard crash", flush=True)
    assert alive(hp) == "200"
    marker_hp = hp.succeed("cat /var/lib/vaultwarden/drill-marker")
    assert "cutover-marker-S2" in marker_hp, marker_hp
    assert "post-app-write" in marker_hp, marker_hp
    # hp is writable where it counts: an append through the app-backed view
    hp.succeed("echo 'written-on-hp-S4' >> /var/lib/vaultwarden/drill-marker && sync")
    mark("S4")

with subtest("S6a start-only: origin boots back, rejoins UpToDate, NO preemption"):
    akos01.start()
    # poll is-active (a wait_for_unit issued right after start() fails
    # instantly: the job is not even queued yet - measured); on failure dump
    # the unit state once for honesty.
    try:
        akos01.wait_until_succeeds("systemctl is-active drbd.service", timeout=300)
    except Exception:
        print("### DRILL-S6A-DIAG\n" + akos01.succeed(
            "systemctl is-system-running; systemctl --failed --no-pager -l | head -15;"
            " journalctl -b --no-pager | tail -30; true"), flush=True)
        raise
    # rejoin: bitmap-based catch-up of whatever hp wrote while alone
    akos01.wait_until_succeeds(
        "drbdsetup vaultwarden events2 --now | grep -E '^exists device ' | grep -q ' disk:UpToDate'",
        timeout=600,
    )
    assert role(akos01, "vaultwarden") == "Secondary"
    # start-only doctrine: origin back + both disks UpToDate must NOT move
    # the placement - give both promoters multiple MIN_SECS_PROMOTE cycles
    time.sleep(30)
    assert "active" in hp.succeed("systemctl is-active vaultwarden")
    assert alive(hp) == "200"
    assert "inactive" in akos01.succeed("systemctl is-active vaultwarden || true")
    assert "inactive" in akos01.succeed("systemctl is-active ha-vaultwarden.target || true")
    mark("S6a")

with subtest("S5 quorum loss: isolate the primary -> no silent ack; never two writers; full restore resyncs"):
    # full-mesh, quorate, app on hp - wall tailscale0 both ways (every
    # replication edge dies via keepalive; the driver's control path is
    # untouched).
    nft_script(hp, """
add table inet drill_iso
add chain inet drill_iso i  { type filter hook input priority -200; policy accept; }
add chain inet drill_iso o  { type filter hook output priority -200; policy accept; }
add rule inet drill_iso i iifname tailscale0 drop
add rule inet drill_iso o oifname tailscale0 drop
""")
    # doctrine #1 (measured 2026-12-21): the fully-cut data host LOSES
    # quorum (peer counts as an unknown voter -> majority unreach-able) ->
    # quorum:no, io-error posture, promoter's on-quorum-loss=shutdown stops
    # the chain. Snapshot AT that moment: app down + a raw O_DIRECT write to
    # the volume must FAIL (never silently acked).
    hp.wait_until_succeeds(
        "drbdsetup vaultwarden events2 --now | grep -Eq 'quorum:no'", timeout=120
    )
    snap = hp.succeed(
        "q=$(drbdsetup vaultwarden events2 --now | grep -E '^exists device ' | grep -Ec 'quorum:no'); "
        "a=$(systemctl is-active vaultwarden || true); "
        "if dd if=/dev/zero of=/dev/drbd0 bs=4k count=1 oflag=direct conv=fsync status=none; then w=RC0; else w=RCFAIL; fi; "
        "echo \"Q=$q A=$a W=$w\""
    )
    print("### DRILL S5 snapshot-at-quorum-loss: " + snap.strip(), flush=True)
    assert "Q=1" in snap and "A=inactive" in snap and "W=RCFAIL" in snap, snap
    # doctrine #2: NEVER two writers - sample both sides' roles together.
    r_hp = role(hp, "vaultwarden")
    r_ak = role(akos01, "vaultwarden")
    print(f"### DRILL S5 roles right after wall: hp={r_hp} akos01={r_ak}", flush=True)
    assert not (r_hp == "Primary" and r_ak == "Primary"), (r_hp, r_ak)
    # doctrine #3 (MEASURED - reported as a finding): while walled off from
    # EVERYONE, the isolated host's empty-2PC membership refresh converges
    # (~66 s) and it becomes the sole remaining voter -> quorum yes again ->
    # the promoter may restart the chain there. Witness-reconnect (wall off
    # toward the witnesses, keep akos01 walled) therefore cannot be asserted
    # to change hp's quorum from no to yes - what MUST hold, and is asserted
    # below at every phase, is that the two data hosts are never BOTH
    # promotable/Primary concurrently without contact - split-brain gets
    # resolved on reunion, not prevented by DRBD alone (external fencing
    # territory; flagged in the report).
    nft_script(hp, """
delete table inet drill_iso
add table inet drill_iso
add chain inet drill_iso i  { type filter hook input priority -200; policy accept; }
add chain inet drill_iso o  { type filter hook output priority -200; policy accept; }
add rule inet drill_iso i iifname tailscale0 ip saddr 100.77.244.21 accept
add rule inet drill_iso i iifname tailscale0 drop
add rule inet drill_iso o oifname tailscale0 ip daddr 100.77.244.21 accept
add rule inet drill_iso o oifname tailscale0 drop
""")
    hp.wait_until_succeeds(
        "drbdsetup vaultwarden events2 --now | grep 'connection:Connected' | grep -c pi1 | grep -q 1",
        timeout=180,
    )
    nft_script(hp, """
delete table inet drill_iso
add table inet drill_iso
add chain inet drill_iso i  { type filter hook input priority -200; policy accept; }
add chain inet drill_iso o  { type filter hook output priority -200; policy accept; }
add rule inet drill_iso i iifname tailscale0 ip saddr { 100.77.244.21, 100.107.55.82 } accept
add rule inet drill_iso i iifname tailscale0 drop
add rule inet drill_iso o oifname tailscale0 ip daddr { 100.77.244.21, 100.107.55.82 } accept
add rule inet drill_iso o oifname tailscale0 drop
""")
    hp.wait_until_succeeds(
        "drbdsetup vaultwarden events2 --now | grep 'connection:Connected' | grep -c pi2 | grep -q 1",
        timeout=180,
    )
    time.sleep(10)
    r_hp2, r_ak2 = role(hp, "vaultwarden"), role(akos01, "vaultwarden")
    print(f"### DRILL S5 roles witnesses-back/peer-still-walled: hp={r_hp2} akos01={r_ak2}", flush=True)
    assert not (r_hp2 == "Primary" and r_ak2 == "Primary"), (r_hp2, r_ak2)
    hp.succeed("nft delete table inet drill_iso")
    # doctrine #4: full restore -> the two sides resolve by UUID: the
    # outdated one lands Secondary/Outdated (operator invalidate = the
    # documented single-copy repair), then bitmap resync to UpToDate both.
    time.sleep(10)
    rb = (role(hp, "vaultwarden"), role(akos01, "vaultwarden"))
    print(f"### DRILL S5 roles after full restore: hp={rb[0]} akos01={rb[1]}", flush=True)
    for n in (hp, akos01):
        ev = n.succeed("drbdsetup vaultwarden events2 --now | grep -E '^exists device ' || true")
        if " disk:Outdated" in ev and "Secondary" in n.succeed("drbdadm role vaultwarden"):
            print("### DRILL S5 " + ("hp" if n is hp else "akos01")
                  + " disk Outdated -> operator invalidate (single-copy repair)", flush=True)
            n.succeed("drbdadm invalidate vaultwarden")
    for n in (hp, akos01):
        n.wait_until_succeeds(
            "drbdsetup vaultwarden events2 --now | grep -E '^exists device ' | grep -q ' disk:UpToDate'",
            timeout=900,
        )
    # OBSERVED FINDING (flagged, defect-class #8): a FULLY isolated primary
    # re-establishes quorum for itself once its membership converges (the
    # empty 2PC removes the unreachable peer from its voter set), and the
    # promoter then restarts the whole chain THERE. On reunion, 2PC makes
    # that side outdated+Secondary - but drbd-reactor only stops chains on
    # QUORUM loss, not on "a Primary formed elsewhere", so the app can keep
    # running as a zombie on the now-unwritable node. What DRBD (and this
    # rehearsal) guarantees, and what is asserted below: at most ONE node is
    # ever WRITABLE (role Primary + local disk accessible). Safe
    # unavailability over stale writes holds; the zombie-app gap is a
    # placement/operator concern (the reactor's own warning about
    # on-suspended-primary-outdated points at it) and belongs to the
    # fencing/external-failover discussion, NOT to the data layer.
    writables = []
    for n, nm in ((hp, "hp"), (akos01, "akos01")):
        st = n.succeed(
            "r=$(drbdadm role vaultwarden); "
            "d=$(drbdsetup vaultwarden events2 --now | grep -E '^exists device ' | grep -Eo 'disk:[A-Za-z]+'); "
            "echo \"R=$r $d\""
        )
        print(f"### DRILL S5 writable-check {nm}: " + st.strip(), flush=True)
        if "R=Primary" in st and "disk:UpToDate" in st:
            writables.append((n, nm))
    assert len(writables) == 1, f"exactly one writable node expected, got {[w[1] for w in writables]}"
    holder, holder_name = writables[0]
    peer = akos01 if holder_name == "hp" else hp
    assert alive(holder) == "200"
    mk5 = holder.succeed("cat /var/lib/vaultwarden/drill-marker")
    assert "cutover-marker-S2" in mk5, mk5
    assert "written-on-hp-S4" in mk5, mk5
    mark("S5")

with subtest("S6b rebalance-by-hand: evict on the holder -> chain moves to the peer, marker readable"):
    # The RUNBOOK 10.3 operator move, and measured WHY the plain "systemctl
    # stop + start" version is not sufficient on this stack: the S5 zombie
    # (finding #8 - chain still "active" on the node that was demoted via
    # the outdated/2PC path, because reactor v1.12.0 only stops chains on
    # QUORUM loss, not on peer-formed-Primary demotion) makes `systemctl
    # start drbd-services@...` on the would-be new home a NO-OP (target
    # already active) and its drbd-promote@ ExecStop can even DEMOTE the
    # new Primary when the zombie unit is torn down. Honest operator flow,
    # asserted here:
    #  1) clear any zombie chain on the not-writable side (Secondary: no
    #     data risk - stopping its units cannot demote the real Primary
    #     because that unit's ExecStop secondary only fires if it promoted
    #     ITSELF; measured: role of the writable holder unchanged),
    #  2) `drbd-reactorctl evict --keep-masked` on the holder: stops the
    #     chain, demotes cleanly, and masks the target so the holder's own
    #     promoter does not immediately reclaim it (start-only allows it to
    #     re-start on the SAME node the moment may-promote is seen - a bare
    #     stop+start raced exactly that; the masked-unit path is what the
    #     placement docs prescribe),
    #  3) the peer's promoter (unmasked, may-promote) picks the placement
    #     up within its normal promote delay; marker proves the data moved.
    peer.succeed(
        "systemctl stop drbd-services@vaultwarden.target ha-vaultwarden.target "
        "var-lib-vaultwarden.mount srv-ha-vaultwarden.mount || true"
    )
    holder.succeed("drbd-reactorctl evict --keep-masked vaultwarden")
    holder.wait_until_succeeds("drbdadm role vaultwarden | grep -q Secondary", timeout=120)
    peer.wait_until_succeeds("drbdadm role vaultwarden | grep -q Primary", timeout=180)
    peer.wait_until_succeeds("systemctl is-active vaultwarden", timeout=120)
    assert alive(peer) == "200"
    assert "active" in peer.succeed("systemctl is-active ha-vaultwarden.target")
    mk = peer.succeed("cat /var/lib/vaultwarden/drill-marker")
    assert "cutover-marker-S2" in mk, mk  # the data proof traveled with the volume
    peer.succeed("echo 'written-after-rebalance-S6b' >> /var/lib/vaultwarden/drill-marker && sync")
    # and the evicted holder must NOT steal it back while masked; unmask
    # afterwards and it STILL must not preempt (start-only, both sides UpToDate)
    time.sleep(25)
    assert "inactive" in holder.succeed("systemctl is-active vaultwarden || true")
    assert role(holder, "vaultwarden") == "Secondary"
    holder.succeed("drbd-reactorctl evict --unmask vaultwarden")
    time.sleep(25)
    assert "active" in peer.succeed("systemctl is-active vaultwarden")
    assert "inactive" in holder.succeed("systemctl is-active vaultwarden || true")
    assert role(holder, "vaultwarden") == "Secondary"
    # data proof from the other side after the move: hp sees the new line
    # once it resyncs
    holder.wait_until_succeeds(
        "drbdsetup vaultwarden events2 --now | grep -E '^exists device ' | grep -q ' disk:UpToDate'",
        timeout=900,
    )
    print(
        "### DRILL S6b: placement moved " + holder_name + " -> " + holder_name.replace("hp", "akos01").replace("akos01", "hp")
        + " via evict; no auto-preempt after unmask", flush=True)
    mark("S6b")

print("### DRILL GREEN S0-S6", flush=True)
