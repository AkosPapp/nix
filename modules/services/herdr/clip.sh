#!/usr/bin/env bash
# herdr-clip: paste the LIVE laptop clipboard image into the focused Herdr pane,
# even when that pane runs on another machine (omp as datalab@hp and friends).
#
# Why not the app's own Ctrl+V (terminal.paste_image): its Wayland image read is
# served from a cache that goes stale (proven on 0.1.20, 2026-12-18 - repeated
# pastes delivered one old photo after the clipboard held fresh PNGs and even
# after it was cleared; md5-proven). Text paste in the same app stays live, so
# this script takes the live image itself with wl-paste, ships it with `hc put`
# beside the focused pane, and pastes the delivered path as text: omp's paste
# handler turns an image path into an attachment chip without submitting.
# The whole loop is documented in the installClipHelper option description in
# modules/services/herdr.nix.
#
# Usage: herdr-clip            paste the clipboard image (png/jpeg/webp/gif)
#        herdr-clip <file>     ship and paste <file> instead
set -euo pipefail

export PATH=@wl-clipboard@/bin:@jq@/bin:@coreutils@/bin:@gnugrep@/bin:$PATH
die() { printf 'herdr-clip: %s\n' "$1" >&2; exit 1; }

term=$(@herdr-app@/bin/herdr-app status 2>/dev/null | @jq@/bin/jq -r '.agent // empty') \
  || die "no running Herdr window to talk to"
[ -n "$term" ] || die "no terminal focused in the Herdr window - focus the target pane"

if [ "$#" -ge 1 ]; then
  src=$1
  [ -r "$src" ] || die "cannot read $src"
else
  mime=$(wl-paste --list-types 2>/dev/null | grep -m1 -E '^image/(png|jpeg|webp|gif)$') \
    || die "clipboard holds no image (png/jpeg/webp/gif)"
  src=$(mktemp "${TMPDIR:-/tmp}/herdr-clip-XXXXXX.png")
  trap 'rm -f "$src"' EXIT
  wl-paste -t "$mime" > "$src"
fi

# Land it on the pane's machine, in the pane's own files dir; hc prints that path.
dest=$(@hc@/bin/hc put "$term" "$src" | @jq@/bin/jq -r '.path') \
  || die "hc put to $term failed"

# Paste the path as text (live clipboard path), then restore the text clipboard.
restore=$(wl-paste -t text/plain --no-newline 2>/dev/null || true)
printf '%s' "$dest" | wl-copy
if ! @herdr-app@/bin/herdr-app do terminal.paste >/dev/null; then
  printf '%s' "$restore" | wl-copy
  die "paste into $term failed"
fi
sleep 0.4 # let the app pull the clipboard before it is restored
printf '%s' "$restore" | wl-copy 2>/dev/null || true
printf 'herdr-clip: %s -> %s\n' "$dest" "$term"
