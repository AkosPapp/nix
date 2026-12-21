#!/usr/bin/env bash
# flash-pi.sh - verify a sealed Pi image and flash it onto a whole disk.
# Order is the contract: SHA-256 vs SHA256SUMS -> FULL zstd decode before
# any write (validates the stream end-to-end and measures the exact image
# size - streamed builds record no size in the frame) -> target guard
# (whole /dev disk, removable or SD-slot mmc, writable, nothing mounted -
# incl. swap - no holder at any depth, never unmounting anything for you)
# -> typed confirmation, sudo, re-check -> pv | zstd | dd conv=fsync ->
# blockdev --flushbufs -> readback sha256 of every written byte against
# the preflight image hash. Images live in $PI_DELIVERY (default
# $HOME/Projects/pi-delivery), never in the Nix store; no plaintext image
# touches a temp file. There is no --force: every refusal is final.
set -Eeuo pipefail

if [[ -t 2 ]]; then B=$'\e[1m'; DIM=$'\e[2m'; RED=$'\e[31m'; GRN=$'\e[32m'; YEL=$'\e[33m'; RST=$'\e[0m'
else B=; DIM=; RED=; GRN=; YEL=; RST=; fi
info() { printf '%s..%s %s\n' "$DIM" "$RST" "$*"; }
ok()   { printf '%s ok%s  %s\n' "$GRN" "$RST" "$*"; }
warn() { printf '%s !!%s %s\n' "$YEL" "$RST" "$*" >&2; }
die()  { printf '%sFAIL%s %s\n' "${RED}$B" "$RST" "$*" >&2; exit 1; }
human() { numfmt --to=iec --suffix=B -- "$1"; }

usage() { cat <<'EOF'
flash-pi - verify + flash a Raspberry Pi witness image with full readback.

usage: nix run .#flash-pi -- piN /dev/sdX
       N in {1,2,3}; /dev/sdX is the WHOLE disk (USB SD reader, or a
       removable /dev/mmcblkN SD slot) - never a partition.

Images are read from $PI_DELIVERY (default $HOME/Projects/pi-delivery):
SHA-256 verified against SHA256SUMS and fully decoded BEFORE any write;
the target is guarded, confirmed by typing its name, re-checked, written
with progress, flushed, and every byte read back and compared. Nothing
outside the target disk is modified; nothing is ever unmounted for you.
EOF
}

if [[ $# -eq 1 && ( $1 == -h || $1 == --help || $1 == help ) ]]; then usage; exit 0; fi
if [[ $# -ne 2 ]]; then usage >&2; die "expected 2 arguments, got $#"; fi
case $1 in pi1|pi2|pi3) CARD=$1 ;; *) die "card must be pi1, pi2 or pi3 (got '$1')" ;; esac
DEV=$2
[[ $DEV =~ ^/dev/(sd[a-z]+|mmcblk[0-9]+)$ ]] \
  || die "target must be a whole-disk path like /dev/sdb or /dev/mmcblk0, never a partition (got '$DEV')"
[[ -b $DEV ]] || die "$DEV is not a block device node"

DELIVERY=${PI_DELIVERY:-$HOME/Projects/pi-delivery}
NAME="$CARD.img.zst"; IMG="$DELIVERY/$NAME"; SUMS="$DELIVERY/SHA256SUMS"
for t in sha256sum cksum zstd pv dd awk lsblk jq blockdev numfmt stat date sudo; do
  command -v "$t" >/dev/null || die "required tool '$t' not on PATH"
done
[[ -f $IMG  ]] || die "image not found: $IMG (set PI_DELIVERY?)"
[[ -f $SUMS ]] || die "checksum file not found: $SUMS"

printf '%s==%s %sflash %s%s -> %s%s%s\n' "$B" "$RST" "$B" "$CARD" "$RST" "$DIM" "$DEV" "$RST"

# 1. checksum: exactly one entry for this file, hash matches the bytes
if ! h=$(awk -v w="$NAME" '$2 == w && $1 ~ /^[0-9a-fA-F]{64}$/ {print $1; n++} END {if (n != 1) exit 1}' "$SUMS"); then
  die "SHA256SUMS must contain exactly one entry for $NAME"
fi
info "sha256 of $NAME"
printf '%s  %s\n' "$h" "$IMG" | sha256sum --status --check -- \
  || die "checksum MISMATCH for $IMG - refusing (corrupt or tampered image)"
ok "$NAME matches its SHA256SUMS entry"
# inode + fingerprint of exactly the file verified from here on
PIN=$(stat -Lc '%d:%i:%s:%Y:%Z' "$IMG")

# 2. two full decodes BEFORE anything destructive, each pipefail-checked:
# one measures the exact size (streamed builds record none in the frame),
# one computes the image's sha256 for the readback to be compared against
# - so the write pass is the only remaining decode.
info "full decode: validate the stream, measure the image"
if ! BYTES=$(pv -pterb -s "$(stat -c %s "$IMG")" "$IMG" | zstd -dc | wc -c); then
  die "zstd decode of $IMG failed - refusing, nothing written"
fi
BYTES=${BYTES//[!0-9]/}
(( BYTES > 0 )) || die "decode measured 0 bytes - refusing"
ok "stream decodes cleanly; $CARD.img is $(human "$BYTES") ($BYTES bytes)"
info "hashing the decoded image (for the readback comparison)"
if ! DEC_SHA=$(zstd -dc "$IMG" | cksum -a sha256 --untagged | cut -d' ' -f1); then
  die "hashing the decode of $IMG failed - refusing, nothing written"
fi
[[ ${#DEC_SHA} == 64 ]] || die "decode produced no sha256 - refusing"
ok "decoded image is sha256 $DEC_SHA"

# 3. target guard (lsblk JSON, real shapes: ro/rm are booleans)
declare -A F=()
gather() {
  local j line
  j=$(lsblk --json --bytes -o NAME,TYPE,SIZE,RO,RM,MODEL,SERIAL,TRAN,MAJ:MIN,MOUNTPOINTS -- "$DEV") \
    || die "$DEV is not a block device"
  F=()
  while IFS= read -r line; do F["${line%%=*}"]="${line#*=}"; done < <(jq -er '
    .blockdevices | if length == 1 then .[0] else error("ambiguous lsblk output") end |
    { name, type, size,
      ro: (if .ro == true then 1 else 0 end),
      rm: (if .rm == true then 1 else 0 end),
      model: (.model // ""), serial: (.serial // ""), tran: (.tran // ""),
      mm: (.["maj:min"] // ""),
      mounts: ([.. | objects | .mountpoints[]? // empty] | join(", ")),
      held:   ([.. | objects | select(.type? != null and .type != "part" and .type != "disk")
               | .name] | join(", ")) } |
    to_entries[] | "\(.key)=\(.value)"' <<<"$j")
}
guard() {
  [[ ${F[type]} == disk ]] || die "$DEV is a '${F[type]}', not a whole disk"
  [[ ${F[ro]} == 0 ]] || die "$DEV is read-only"
  if [[ ${F[rm]} != 1 && ${F[name]} != mmcblk* ]]; then
    die "${F[name]} is neither removable nor an SD-slot device - looks like an internal disk, refusing"
  fi
  [[ -z ${F[mounts]} ]] \
    || die "$DEV has mounted filesystems or active swap (${F[mounts]}) - unmount them yourself; this script never does"
  [[ -z ${F[held]} ]] || die "$DEV has active holders at any depth (${F[held]}) - tear them down first"
  if [[ ${F[name]} == mmcblk* ]]; then
    st=$(read -r s < "/sys/block/${F[name]}/device/type" 2>/dev/null; printf '%s' "${s:-unknown}")
    [[ $st == SD ]] || die "$DEV is not a removable SD card (device type: $st)"
  fi
}
gather; guard
(( F[size] >= BYTES )) \
  || die "image needs $(human "${BYTES}") but ${F[name]} is only $(human "${F[size]}") - too small"
printf '   model   %s\n   serial  %s\n   size    %s (%s bytes)\n   transport %s   %s\n' \
  "${F[model]:-?}" "${F[serial]:-?}" "$(human "${F[size]}")" "${F[size]}" "${F[tran]:-?}" "${F[mm]}"
warn "EVERYTHING on $DEV ($(human "${F[size]}")${F[model]:+, ${F[model]}}) will be replaced by $CARD.img"
[[ -e /dev/tty ]] || die "no terminal to confirm on"
printf 'to continue, type the device name (%s): ' "${F[name]}" >/dev/tty
IFS= read -r typed </dev/tty || die "no confirmation - nothing written"
[[ $typed == "${F[name]}" ]] || die "confirmation was '$typed' - refusing, nothing written"

sudo -v || die "root is required to write $DEV"
IDENT0="${F[mm]} ${F[size]} ${F[model]} ${F[serial]}"
gather; guard
[[ "${F[mm]} ${F[size]} ${F[model]} ${F[serial]}" == "$IDENT0" ]] \
  || die "target changed while confirming ($IDENT0 -> ${F[mm]} ${F[size]} ${F[model]} ${F[serial]}) - refusing"
(( F[size] >= BYTES )) || die "$DEV no longer fits the image - refusing"
ok "target confirmed: $DEV $(human "${F[size]}")${F[model]:+, ${F[model]}}"
[[ $(stat -Lc '%d:%i:%s:%Y:%Z' "$IMG") == "$PIN" ]] \
  || die "image file changed while confirming - refusing, nothing written"

# 4. write: no plaintext temp; pv shows the decompressed stream
info "writing $(human "$BYTES") to $DEV"
zstd -dc "$IMG" | pv -pterb -s "$BYTES" \
  | sudo dd of="$DEV" bs=4M conv=fsync,nocreat,notrunc status=none \
  || die "write to $DEV FAILED part-way - the card is unusable, reflash or discard it"
ok "wrote $BYTES bytes (dd conv=fsync completed)"

# 5. flush device buffers, then compare every written byte
info "flushing device buffers"
sudo blockdev --flushbufs "$DEV" || die "blockdev --flushbufs on $DEV failed - cannot trust the write"
info "readback: hashing the first $(human "$BYTES") of $DEV and comparing to the preflight image hash"
if ! CARD_SHA=$(sudo dd if="$DEV" bs=4M iflag=count_bytes,fullblock count="$BYTES" status=none \
                  | pv -pterb -s "$BYTES" | cksum -a sha256 --untagged | cut -d' ' -f1); then
  die "readback stream of $DEV failed (short read?) - cannot verify, do NOT boot this card"
fi
if [[ $CARD_SHA != "$DEC_SHA" ]]; then
  die "READBACK MISMATCH - $DEV does NOT match $CARD.img. Do NOT boot this card; reflash or discard it."
fi
ok "all $(human "$BYTES") read back with sha256 $CARD_SHA = the verified image (unused card tail beyond the image ignored)"
printf '%s%s%s is ready.%s flashed %s onto %s at %s\n' \
  "${GRN}$B" "$CARD" "$RST" "" "$(human "$BYTES")" "$DEV" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
