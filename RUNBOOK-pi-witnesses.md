# Pi Witness Runbook (pi1, pi2, pi3)

Build, seal, flash, enroll, acceptance for the three DRBD witness nodes
(Raspberry Pi 3 — **mixed fleet, not all 3B+**: flashed cards include a plain
Pi 3B; identify per §4.1 before assuming 5 GHz). Nothing here authorizes
failover or data-server deployment. Base images carry no Wi-Fi or Tailscale
credentials; keep base and sealed cards separate (label each: piN, date,
sealing date).

## 1. Build (off-device; the Pis never build)

On legion5 (x86_64, qemu-aarch64 binfmt + substitutes); witnesses are in
`nixosConfigurations`, deploy-rs never iterates them:

```sh
for n in 1 2 3; do
  nix build ".#nixosConfigurations.pi${n}.config.system.build.sdImage" \
    -o "result-pi${n}"
done
```

## 2. Verify, decompress, flash

One command does every step in order — integrity check first, write
last:

```sh
nix run .#flash-pi -- pi1 /dev/sdb     # cards pi1..pi3; whole-disk device
```

Order is the contract: SHA-256 check against `SHA256SUMS` in
`$PI_DELIVERY` (default `$HOME/Projects/pi-delivery`; images never in
the store), FULL zstd decode BEFORE any write, capacity check (smaller
disk refused up front), target guard, typed confirmation, `sudo dd`
write with progress, flush, full readback: the first `len(img)` bytes
of the disk are streamed through SHA-256 and compared against the
SHA-256 of a fresh full decode of the image.

Guard: WHOLE removable/SD disk only (`/dev/sdb`, `/dev/mmcblk0` —
never a partition), refuse anything mounted (incl. swap) or held by
raid/dm — **unmount yourself first; the script never unmounts for
you** — refuse internal disks. No `--force`. The compare covers every
written byte, not the unused tail beyond the image: write integrity,
not capacity. Re-check model/serial/size at the prompt; the wrong
target destroys that disk.

## 3. Sealing Wi-Fi + Tailscale: `scripts/pi-wifi-inject.sh`

Credentials are added ONLY by the offline injector over the built
images; its usage header is the full contract. From the worktree, right
after `nix build -o result-piN`:

```sh
scripts/pi-wifi-inject.sh --ts-check   # preflight, no writes
PI_WIFI_BASE="$PWD" scripts/pi-wifi-inject.sh --tailscale OUT_DIR PROFILE1 PROFILE2
```

Every sealed card gets a per-card unique age identity and exactly two
age-encrypted Wi-Fi slots under `/var/lib/pi-wifi/` (both SSIDs
autoconnect, no priority promised); no plaintext credential/keyfile
ever touches disk, argv, logs, or git. With `--tailscale` each card
also gets `/var/lib/pi-wifi/ts-authkey.age`: one **single-use,
non-ephemeral, 14-day** tagged auth key, minted via the tailnet API
with an operator token read from sops **on the build host only, at run
time** — never during `nix build`. Minting requires `tag:server` +
`tag:ha-witness` defined in the reviewed policy FIRST; until that is
actually done `--ts-check` reports the gap and key sealing must not
proceed. WITHOUT `--tailscale`: a **Wi-Fi-only image**, no enrollment
key — those cards keep the §4.3 interactive fallback.

At boot `pi-wifi-decrypt.service` decrypts profiles into
`/run/NetworkManager/system-connections/` (tmpfs, 0600, gone on power
loss; no swap); missing/corrupt blobs exit 0 — wired never waits on
Wi-Fi. Check: `journalctl -u pi-wifi-decrypt -b`, `nmcli device wifi`.
**Physical risk:** blobs and identity share the card and network keys
are shared bearer credentials — losing ANY card means rotating BOTH
networks' Wi-Fi passwords and re-sealing every card.

## 4. Initial access and Tailscale enrollment

1. Card in, power at site: Ethernet DHCP and Wi-Fi both live with zero
   interaction (RFKILL unblocked before NetworkManager; firmware baked).
   - **Wi-Fi hardware is mixed (verified live 2026-12-20):** pi1 = Pi 3B+
     (Broadcom BCM43455, 2.4 + 5 GHz); pi2 = plain Pi 3B (BCM43430,
     **2.4 GHz only**). Identify any card before judging Wi-Fi:
     `cat /sys/firmware/devicetree/base/model` and the boot line
     `brcmfmac: brcmf_fw_alloc_request: using brcm/brcmfmacNNNN`
     (43430 = 2.4-only, 43455 = dual-band).
   - **Regulatory domain (Austria):** the site AP's 2.4 GHz radio is on
     channel 12 (2467 MHz), outside cfg80211's default world domain (1–11),
     so it is invisible to Pi scans until the kernel regdom is set.
     `pi-wifi-regdom.service` runs `iw reg set AT` before NetworkManager
     starts (this pinned nixpkgs has no NixOS regdom option). Without it a
     BCM43430 card (3B, 2.4-only) has no visible target AP; a disconnected
     `wlan0` at a world-domain site is this, not a sealing failure.
2. Root password locked, no console login; only door is key SSH from
   `users/akos-laptop.pub`: `ssh root@<DHCP-IP>` (lease from the router).
3. Enrollment:
   - *Key-sealed card:* nothing to run — `pi-tailscale-enroll.service`
     decrypts the key to tmpfs and enrolls (tags from the key, hostname
     `piN` from the unit). Check `journalctl -u pi-tailscale-enroll -b`,
     `tailscale status`. The spent key is deleted on success, so a
     personalized image can never re-enroll: seal each card exactly
     once. Exactly one key submission per run; a failed run keeps the
     blob and systemd retries after 60 s (delayed network, reboot);
     `Stopped` is reported, never reset. After spend or the 14-day
     expiry: mint a fresh key, re-seal a FRESH card.
   - *Wi-Fi-only / base card (fallback):* admin defines
     `tag:server` + `tag:ha-witness` in the reviewed policy FIRST,
     then on the Pi `tailscale up --advertise-tags=tag:server,tag:ha-witness`
     — interactive login URL, approve device piN; an undefined tag
     fails and names it. No auth key exists in any base image.
4. Record each assigned 100.x address in the cluster inventory
   `hosts/ha-inventory.nix` (`members.piN.ip`) **as it enrolls** — only real
   enrolled addresses, never invented placeholders (pi1 = 100.77.244.21 and
   pi2 = 100.107.55.82 recorded enrolled 2026-12-20; pi3 = 100.108.178.69
   recorded enrolled + activated 2026-12-21, §11). The per-card
   `WITNESS.witnessIPs` option (`hosts/witnesses/pi.nix`) is now only an
   optional per-card override; the inventory feeds the single DRBD renderer
   plus its fail-closed gate.

   **Active quorum set: two diskful voters (hp, akos01) + three diskless
   tiebreakers (pi1, pi2, pi3 — since 2026-12-21, §11).** Quorum semantics
   with these roles are not "N equal voters":
   - Both data hosts connected → quorate; no tiebreaker vote is needed.
   - On loss of one diskful peer, the surviving data host **retains**
     quorum only with the MAJORITY of tiebreakers connected on its side
     (2 of 3). One tiebreaker alone is not enough; with three in the pool
     the survivor tolerates losing exactly one.
   - A side that has lost quorum cannot regain it by reconnecting
     witnesses alone — regaining needs the diskful peer back (or a
     separately authorized failover). Tiebreaker votes retain quorum
     across a membership change; they never re-establish it.
   So a witness dropout is not a tolerated steady state: it forfeits the
   tie-break and freezes failover — an incident to repair, not a mode to
   run in. Never remove a member from the inventory to "fix" a tie.

   Enrolling a witness (or any card) changes nothing in DRBD by itself —
   membership follows the inventory, and changing the active set is an
   explicit, coordinated update (edit `hosts/ha-inventory.nix`, rebuild
   every member from byte-identical rendered config — the full-rollout
   order that kept every live connection through the pi3 addition is
   §11). Add/remove never happens implicitly.
   `WITNESS.enableDrbd` (≡ `MODULES.system.serviceHa.enable`) ships false on
   a base card and is flipped true only at its GO (pi1/pi2/pi3 all true
   since 2026-12-21); the module's fail-closed assertions block enablement
   until the inventory's member addresses are recorded, distinct, and
   inside 100.64.0.0/10.

## 5. Placement and acceptance

Each Pi needs its own power and network drop. Witnesses hold no data; they
only carry the diskless tiebreaker votes of §4.4. Current fact: hp and
akos01 sit in the same building; the plan's site-resilience step is to
**relocate hp to a second site** (not done). The 24 h soak (MemAvailable
≥ 128 MiB at 1-min resolution, swap never used, no OOM kills —
`journalctl -k -b -g 'Out of memory|Killed process'` empty) is **optional
and does not block enablement** — recommended health evidence only. If run,
it should carry **representative exit traffic, not only idle**: the witness
advertises a Tailscale exit node for IPv4 and IPv6, which peers can use
only after an administrator **approves the exit node in the Tailscale admin
console**. Approval changes no device credentials — the sealed single-use
key stays spent (no re-enrollment, no re-seal). Run the window with a test
peer routed through the witness (`tailscale set --exit-node=<piN>`) so the
RAM, swap and SD-write evidence reflects real exit load.

## 6. Still blocked

Failover stays blocked until, under separate authorization, hp and
akos01 run as DRBD 9 data servers and quorum plus failover pass the
ACTIVE-mesh test - the full five nodes are live since 2026-12-21 (hp,
akos01, pi1, pi2, pi3; pi3 onboarded per §11). Never force
promotion by elapsed time.

## 7. SD wear: steady-state logging (pi.nix "SD-card wear" block)

Routine logs stay in RAM. The following limits are allocated on demand:
journald `Storage=volatile` + `RuntimeMaxUse=32M` (`/run/log/journal`);
`/var/log` itself is a tmpfs capped 8M, so any other file logger lands
there too; `/tmp` tmpfs capped 64M; coredumps discarded
(`Storage=none` + `ProcessSizeMax=0`); logrotate/fstrim timers off;
tailscaled's on-disk filch ring skipped via `disableUpstreamLogging`
— **no vendor support logs**. No swap/zram. `noatime` on `/` removes
atime-metadata writes on reads (the reads themselves are unchanged).
Logs do NOT survive reboot or power loss: run every §3–§5 check over
SSH (`journalctl -u X -b`) BEFORE cycling power — previous-boot logs are
unavailable after reboot. This is not zero-write: first boot still writes
(the expand-root-partition resize, store registration, host keys,
machine-id, random-seed), and persistent state keeps writing on change
(`/var/lib/tailscale` node state + one-time `tailscaled.log.conf`,
`/var/lib/pi-wifi` sealed identity + one-shot key deletion, NM
profiles, SSH host keys). Worst-case RAM of the volatile sinks: ~104 MiB.

## 8. ZFS staging (future external USB HDD/SSD)

The compact witness image (shared by 3B and 3B+ cards) keeps the ext4 SD
root — ZFS is not used for root. ZFS modules/userspace are staged for a FUTURE pool on
an external USB HDD/SSD. No backup pool is configured and the DRBD
witness stores no data: with no ZFS `fileSystems` entries and no
`extraPools` there are no import units, so nothing scans or imports a
pool until an operator declares one and imports it explicitly (unique
per-card hostId). ARC is capped at 128 MiB (`zfs_arc_max`) — that bounds
the ARC only, not total memory use.

Warnings before any pool lands:
- No physical Pi has been memory-tested yet: run the §5 1 GiB RAM
  acceptance (MemAvailable ≥ 128 MiB, swap never used, no OOM kills)
  first WITHOUT a pool, then again with representative backup traffic,
  before combining backup/pool load with witness quorum duty.
- Use a self-powered or externally powered USB enclosure; bus-powered
  disks can brown out the Pi and take the witness down with them.
- Attaching a disk to a witness is NEVER a backup substitute — keep
  independent backups (separate hardware, separate site). A disk here
  is an additional copy, not the safety net.

## 9. Data-host enable -> reboot: expected transient drbd failures (2026-12-21)

`modprobe` resolves modules through `/lib/modules`, which points at the
**booted** generation's kernel-modules tree — never the freshly-switched
one. The stock 6.18 kernel still carries a legacy in-tree DRBD **8.4.11**
module, so on a data host the switch order is:

1. switch into the enable closure: `drbd.service` starts, modprobe loads
   the booted tree's 8.4.11, and `drbdadm` 9.34.0 rejects it
   (`new-resource: unrecognized option '--quorum=majority'`; `create-md`
   hits the same parse wall). **This failure is expected and harmless**:
   no `/dev/drbd*`, no listeners on 7790/7791, module idles at refcount 0,
   apps untouched (measured on akos01 2026-12-21: only drbd.service
   failed, every app PID identical across the switch).
2. planned-window **reboot** into the enable generation:
   `/lib/modules -> /run/booted-system/kernel-modules` now contains
   `updates/drbd.ko` 9.3.4, `/proc/drbd` reports `version: 9.3.4`, and
   `drbd.service` reaches `active`. If its zvols are still blank it then
   fails on the NEXT expected transient — `drbdadm up` without metadata
   ("No valid DRBD metadata found"); that is fixed by the authorized
   `drbdadm create-md <resource>` on both data hosts (never before), not
   by config.
3. only after BOTH data hosts are rebooted + create-md'd, resources
   connect and initial sync starts.

A failed `drbd.service` between step 1 and the reboot window is therefore
NOT a rollback trigger — check it is *only* drbd.service that failed
(`systemctl --failed`) and leave it failed until the window. The witness
Pi cards never hit step 1: their shipped images already boot with
`updates/drbd.ko` 9.3.4 (verified on pi1/pi2 2026-12-21).

### 9.0 Witness quorum math (window GO 2026-12-21; pool 2 then, 3 since §11)

DRBD counts diskful voters and diskless tiebreakers SEPARATELY
(`quorum majority` in the rendered mesh): two diskful peers up = quorate on
their own; with ONE diskful peer down, the survivor keeps quorum only while
it holds the MAJORITY of tiebreakers. History of the exposure: earlier on
2026-12-21 the pool was only pi1+pi2, and MAJORITY OF TWO IS TWO - a single
witness offline cost a lone surviving data host its quorum -> `on-no-quorum
io-error` froze its app writes (deliberate: never ack into a dead mesh)
until the window's `on-suspended-primary-outdated force-secondary` handed
authority over; any single witness reboot was an availability event for the
degraded pair. That ended with pi3's onboarding (same day, §11): the pool
is now 3 -> majority 2 -> the survivor tolerates losing exactly ONE
witness. Standing rule: check `drbdadm status <res>` shows at least TWO of
pi1/pi2/pi3 Connected/Diskless BEFORE relying on failover, and never
schedule a Pi card's reboot without two more verified up.

### 9.1 Witness nftables backend switch: post-switch checklist (2026-12-21)

Enabling DRBD on a witness flips `networking.nftables.enable`, which moves
the WHOLE NixOS firewall to the nftables backend. The witness gate block
sets `flushRuleset = false` on purpose (raw `ruleset` would otherwise
default it TRUE, and `nft flush ruleset` would silently wipe the
`ha_exit_guard` LAN-pivot drops and tailscaled's `ts-*`/`nat` tables on
every reload). After a witness switch OR first enable, verify:

```
nft list ruleset | grep -c 'table inet ha_exit_guard'   # = 1  (LAN-pivot drops alive)
nft list ruleset | grep -c 'table inet ha_witness'      # = 1  (peer gate installed)
nft list ruleset | grep 'chain input' | grep -c 'policy drop'  # >= 1 (default-deny kept)
nft list ruleset | grep -cE 'table (ip|ip6|inet) ts-'   # >= 2 (tailscaled tables survived)
systemctl is-active nftables pi-exit-guard              # active active
```

If `ha_exit_guard` is missing, the flush default crept back in — that is a
repo bug to fix, not something to paper over by re-running the unit.

## 10. Workload takeover cutover (plan step 3; manage.<res>=true)

Prerequisites: both data hosts switched to the enable closure AND rebooted
(§9), both witnesses switched, `drbdadm status` shows both data nodes
Connected + UpToDate on both resources, witnesses diskless Connected.
The cutover flips `MODULES.system.serviceHa.manage.<res> = true` on BOTH
hp and akos01 simultaneously (manage=false on one and true on the other is
assertion-free but pointless - the promoter's placement math wants the
full pair). One resource at a time, vaultwarden first (smaller blast
radius - akos01-local app), then omniroute.

### 10.1 vaultwarden (origin = akos01, preferred first per ha-placement)

```
# ---- akos01 (origin, current data holder) ----
systemctl stop vaultwarden.service              # quiet the DB first
drbdadm down vaultwarden                        # local detach; hp's resource was
                                                #   never up, nothing to do there
drbdadm create-md vaultwarden                   # fresh md on akos01's zvol only
drbdadm up vaultwarden
drbdadm primary --force vaultwarden             # THE ONE DELIBERATE FORCE (bootstrap
                                                #   with no peer yet; documented)
mkfs.ext4 -L ha-vaultwarden /dev/drbd0          # ONE-TIME filesystem creation
mkdir -p /srv/ha/vaultwarden                    # tmpfiles also makes this
mount /srv/ha/vaultwarden                       # or: systemctl start srv-ha-vaultwarden.mount
rsync -aHAX /var/lib/vaultwarden/ /srv/ha/vaultwarden/             # seed live data
                                                #   (source == the bind target's
                                                #   current content, see 10.1a)
# ---- cutover switch on BOTH hosts (same closure generation you evaluated) ----
# repo: manage.vaultwarden = true on hp AND akos01 → deploy switch on both.
# After switch, akos01 ONLY:
umount /srv/ha/vaultwarden                      # release the manual mount
systemctl daemon-reload                         # pick up the new unit files
systemctl start ha-vaultwarden.target           # promoter's exact chain:
                                                #   srv-ha-vaultwarden.mount ->
                                                #   var-lib-vaultwarden.mount ->
                                                #   vaultwarden.service (Requires+After)
systemctl is-active vaultwarden                 # active == takeover complete
drbdadm status vaultwarden                      # akos01 Primary, hp Secondary UpToDate
# hp: do NOTHING - the promoter sees replication catch-up by itself; with
# start-only policy it will not move the volume back to hp.

# 10.1a: vaultwarden's live data dir. nixpkgs services.vaultwarden uses
# /var/lib/vaultwarden BY CONTRACT. The bind mount overlays it, so the
# live data MUST be copied off before var-lib-vaultwarden.mount ever
# starts. Procedure above does that while nothing holds the dir open
# (service stopped). Verify first with:
#   ls /var/lib/vaultwarden     # expect: data.db + config + logos/, NOT empty
# If it is empty the app was never really used here - skip rsync.
```

Rollback per step:
- before `systemctl start ha-vaultwarden.target`: un-manage in repo + switch akos01
  → vaultwarden.service returns to multi-user.target, no mounts exist, zero effect.
- after target started and app running on DRBD: `systemctl stop ha-vaultwarden.target`
  (stops app + unmounts both), then un-manage + switch: app starts again on the
  original /var/lib/vaultwarden tree (rsync copy = still there, now stale - copy
  back `rsync -aHAX /srv/ha/vaultwarden/ /var/lib/vaultwarden/` BEFORE the switch if
  the DB took writes). The DRBD volume + mkfs are inert leftovers; `drbdadm down
  vaultwarden` cleans the runtime, the zvol data is harmless until re-planned.
- `mkfs.ext4` and `--force primary` are the irreversible-feeling steps: they only
  touch the ha zvols (reserved, previously empty - verified in plan step 1), never
  the apps' original trees.

### 10.2 omniroute (origin = hp) — same shape, minor 1

```
systemctl stop omniroute.service                # the oci-container unit
drbdadm down omniroute && drbdadm create-md omniroute && drbdadm up omniroute
drbdadm primary --force omniroute
mkfs.ext4 -L ha-omniroute /dev/drbd1
mkdir -p /srv/ha/omniroute && mount /srv/ha/omniroute
rsync -aHAX /var/lib/omniroute/ /srv/ha/omniroute/   # keys/ + SQLite state - THE
                                                     # crown jewels: cp -a, verify
                                                     # count before/after:
                                                     # find /var/lib/omniroute|wc -l
# repo: manage.omniroute = true on hp AND akos01 → switch both
hp: umount /srv/ha/omniroute && systemctl daemon-reload && systemctl start ha-omniroute.target
systemctl is-active omniroute && docker ps --filter name=omniroute
```

omniroute specifics: the app is an oci-container unit; `stop` removes the
container, the bind-mounted /var/lib/omniroute then supplies docker's volume
sources - identical path contract, verified dataDir = "/var/lib/omniroute"
in modules/services/omniroute.nix. Its watchdog/timer units
(omniroute-watchdog etc.) keep their own wantedBy - they are stateless and
peer-safe (they operate through `docker`/paths that exist only when the
container exists; a stopped container makes them no-ops). The takeover
manages omniroute.service ONLY.

### 10.3 After both resources are managed (both hosts)

```
systemctl status drbd-reactor                   # active (notify), plugin loaded
journalctl -u drbd-reactor -b --no-pager | tail # no "unknown resource" warnings
nft list ruleset | grep -cE 'ha_witness|ha_exit_guard'  # witness-only, n/a here
```

Failover drill (do in a window, NOT at cutover): `systemctl stop
ha-vaultwarden.target` on akos01 → within seconds the promoter on hp sees
Primary-eligibility and starts the chain there (`journalctl -u
drbd-reactor` on hp shows it). Return: `preferred-nodes-policy =
"start-only"` keeps it put until evict:
`drbd-reactorctl evict --keep-masked vaultwarden` (from the placement docs
header) or an explicit `systemctl stop ha-vaultwarden.target` on hp during
a planned window, then start akos01's target - the promoter will not
preempt (start-only).

### 10.4 Live-drill procedure notes (omniroute drill 2026-12-21 18:39-19:05,
evidence /tmp/ha-failover-drill.txt; both points are MEASURED, not theory)

1. **A planned takeover is `drbd-reactorctl evict [--keep-masked] <res>` on
   the serving node — nothing else.** A plain `systemctl stop ha-<res>.target`
   on the PREFERRED node is NOT a takeover: the local promoter ("may promote
   after 0ms") re-grabs the chain ~13-25s later and wins the race against the
   standby's delayed promote (which then fails closed with "Multiple primaries
   not allowed" — correct fail-safe, but you have achieved a self-inflicted
   blip at home and zero failover; measured 18:40:02 attempt-1: ~24s hp blip,
   akos01 never took over). Use `--keep-masked` when you want the resource to
   STAY off the evicted node (failback then needs the explicit unmask below);
   without it the evicted node's promoter can immediately re-grab.
2. **The runtime mask `evict` leaves clears ONLY via
   `drbd-reactorctl evict --unmask <res>`.** A bare `systemctl unmask
   drbd-services@<res>.target` left the unit masked in practice (measured
   18:48:44: start failed "Unit ... is masked" even after unmask). The evict
   tool prints "Re-enabling <res>" + "Removed
   /run/systemd/system/drbd-services@<res>.target" and then a plain
   `systemctl start drbd-services@<res>.target` brings the chain home
   (~15-20s when you go straight to the right command; the 113s restore in
   the drill was mostly flailing at exactly this).
3. **Hazard (2026-12-22, measured): an `evict --keep-masked` on the HOME node
   MUST be closed with `drbd-reactorctl evict --unmask <res>` when the planned
   window ends — the mask outlives the window and is the failover inhibitor,
   not DRBD.** After drill-2 the masked drbd-services@omniroute.target sat
   unreleased ~8h (unmask left at 18:50 was overridden by the restore-evict
   sequence); during akos01's 03:30 GC-storm outage hp could NOT retake
   omniroute although it held quorum — journal 04:14:38/04:14:58/04:15:49:
   "Failed to start drbd-services@omniroute.target: Unit ... is masked" x4 —
   and the public URL 530'd until the manual unmask at 06:19. Rule: the window
   is not over until `systemctl is-masked drbd-services@<res>.target` says
   `no` on BOTH data hosts.

## 11. pi3 onboarding + five-node rollout record (2026-12-21)

Owner flashed and booted the third sealed card. Facts:

- **pi3 = Raspberry Pi 3 Model B Rev 1.2 (plain 3B, CYW43430, 2.4 GHz only)**
  — not a 3B+ as an older comment in `hosts/witnesses/pi.nix` assumed
  (verified at onboarding: devicetree model + boot line `brcmfmac43430`;
  comment fixed). Enrolled from its sealed single-use key
  (`pi-tailscale-enroll.service`, key spent and deleted); auto-approved by
  the tailnet policy carrying `tag:server,tag:ha-witness`.
  **Tailnet address 100.108.178.69** — recorded in `hosts/ha-inventory.nix`
  (`members.pi3.ip`, `active = true`, node id 4 per doctrine).
- Health at onboarding: `systemctl --failed` empty, MemAvailable ~600 MiB,
  load ~0.2, `pi-exit-guard` active; §9.1 firewall checklist green after
  its switch (ha_exit_guard=1, ha_witness=1, default-deny kept).

**Rollout order (additive: pi1+pi2 connections were never dropped, so
quorum was safe at every step):** the five-node mesh text differs from the
four-node text, so every member must run the new closure before its
`drbdadm adjust` accepts the new peer — drbdadm refuses peers whose
resource text mismatches. Order actually used:

1. Inventory edit (`pi3.active=true` + ip) + `WITNESS.enableDrbd = true` in
   `hosts/witnesses/pi3.nix`; closures rebuilt from ONE tree (the eval gate
   `nix eval .#checks... || tests/service-ha-inventory.nix → all=true`
   proves all five render byte-identical mesh text).
2. **pi3 first** (`nix copy` + `switch-to-configuration switch`): brand-new
   node, zero established connections — switching it can only ADD. Its
   drbd.service starts diskless and sits `Connecting` to all four peers;
   three accept it as soon as THEY have the new text.
3. **pi1, then pi2** (same channel). Their switch RELOADS drbd.service
   (`reloadIfChanged` → `drbdadm adjust all`, never a stop — a restart
   would run `drbdadm down all` and refuse on connected resources); the
   established hp/akos01 links were untouched across it (measured: witness
   status shows every peer still Connected after the switch, NRestarts=0
   for tailscaled, apps nowhere near these units).
4. **akos01, then hp** (data hosts, last — both diskful voters keep their
   existing 2-witness pool until the switch lands, and pi3's own votes are
   live within one retry cycle after it). Same reload path; the omniroute
   resync-congestion flapping the 2026-12-21 window saw (dmesg rv=-15) does
   NOT apply to an `adjust` of an already-established resource: it only
   adds the new peer's connection. Verify after each:
   `drbdadm status` shows pi3 Diskless Connected on BOTH resources and
   `quorum:yes` (hp-side check: `drbdadm status <res> | grep quorum` —
   the field prints on the resource line when asked via `drbdsetup status
   --json`).

Acceptance (all five nodes): each data host shows pi1+pi2+pi3
Diskless/Connected on vaultwarden AND omniroute with `quorum: yes`; pi3
shows all four peers; the tiebreaker pool is 3, majority 2 (§9.0) — a
single witness reboot no longer freezes failover of the degraded pair.

Coordination note: hp was under another agent's switch lock
(`/tmp/ha-hp-switch.lock`) at pi3-switch time; its face-fix commits
(52dd309) were folded UNDER this onboarding's closure (rebuilt on top of
0e7e170), so exactly one hp switch carried both — dry-activate restart-set
recorded in /tmp/ha-pi3-onboard.txt before acting.
