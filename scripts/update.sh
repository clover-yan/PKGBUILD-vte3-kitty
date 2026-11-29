#!/usr/bin/env bash
# Update the vte3-kitty / vte4-kitty packages to the latest Arch Linux VTE release.
#
# The Arch packaging tag feed is the intended notification source:
#   https://gitlab.archlinux.org/archlinux/packaging/packages/vte3/-/tags?format=atom
#
# Usage:
#   scripts/update.sh                 # check the feed, update and build if needed
#   scripts/update.sh --tag TAG       # use a specific Arch packaging tag
#   scripts/update.sh --no-build      # update PKGBUILD/README, skip makepkg
#   scripts/update.sh --verify        # only test that the patch applies to the current version
#
# Exit status: 0 on success (including "already up to date"), 1 on error.

set -euo pipefail

FEED_URL=${FEED_URL:-https://gitlab.archlinux.org/archlinux/packaging/packages/vte3/-/tags?format=atom}
UPSTREAM=${UPSTREAM:-https://gitlab.gnome.org/GNOME/vte.git}
ARCH_PKG_RAW=${ARCH_PKG_RAW:-https://gitlab.archlinux.org/archlinux/packaging/packages/vte3/-/raw}
PATCH=0001-kitty-keyboard-protocol.patch

repo=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
cd "$repo"

BUILD=1
VERIFY=0
TAG=

usage() {
  awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

log() {
  printf '==> %s\n' "$*"
}

while (($#)); do
  case $1 in
    --tag)
      [[ $# -ge 2 ]] || die "--tag requires an argument"
      TAG=$2
      shift 2
      ;;
    --no-build)
      BUILD=0
      shift
      ;;
    --verify)
      VERIFY=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1 (try --help)"
      ;;
  esac
done

for cmd in curl python3 git patch b2sum vercmp; do
  command -v "$cmd" >/dev/null 2>&1 || die "$cmd is required"
done
[[ -f $PATCH ]] || die "$PATCH not found in $repo"

local_ver=$(sed -n 's/^pkgver=//p' PKGBUILD | head -n1)
local_rel=$(sed -n 's/^pkgrel=//p' PKGBUILD | head -n1)
[[ -n $local_ver && -n $local_rel ]] || die "cannot parse pkgver/pkgrel from PKGBUILD"
local_tag="$local_ver-$local_rel"

if [[ $VERIFY == 1 ]]; then
  tag=${TAG:-$local_tag}
  [[ $tag =~ ^[^-]+-[0-9]+(\.[0-9]+)?$ ]] || die "unexpected tag format: $tag"
  new_ver=${tag%-*}
else
  if [[ -z $TAG ]]; then
    log "checking latest Arch packaging tag"
    TAG=$(python3 - "$FEED_URL" <<'PY'
import sys
import urllib.request
import xml.etree.ElementTree as ET

url = sys.argv[1]
with urllib.request.urlopen(url, timeout=30) as response:
    data = response.read()

root = ET.fromstring(data)
ns = {'a': 'http://www.w3.org/2005/Atom'}
entry = root.find('a:entry', ns)
if entry is None:
    sys.exit('no entries in feed')
title = entry.findtext('a:title', default='', namespaces=ns).strip()
if not title:
    sys.exit('empty entry title in feed')
print(title)
PY
    ) || die "failed to read $FEED_URL"
  fi

  tag=$TAG
  [[ $tag =~ ^[^-]+-[0-9]+(\.[0-9]+)?$ ]] || die "unexpected tag format: $tag"

  if (( $(vercmp "$tag" "$local_tag") <= 0 )); then
    log "up to date: $local_tag (latest Arch tag: $tag)"
    exit 0
  fi

  new_ver=${tag%-*}
  new_rel=${tag##*-}
fi

[[ $new_ver =~ ^[0-9][0-9.]*$ ]] || die "unexpected upstream version: $new_ver"

# Check that the patch still applies to the upstream tag, in a cached shallow clone.
cache_dir="${XDG_CACHE_HOME:-$HOME/.cache}/vte-kitty"
src_dir="$cache_dir/vte-$new_ver"
mkdir -p "$cache_dir"

if [[ -d $src_dir/.git ]] && \
   [[ $(git -C "$src_dir" describe --tags --exact-match 2>/dev/null || true) == "$new_ver" ]]; then
  log "using cached vte source $src_dir"
else
  rm -rf "$src_dir"
  log "cloning vte $new_ver (shallow)"
  git clone --quiet --depth 1 --branch "$new_ver" "$UPSTREAM" "$src_dir" \
    || die "upstream tag $new_ver not found in $UPSTREAM"
fi

log "testing $PATCH against vte $new_ver"
if (cd "$src_dir" && patch -Np1 --dry-run -i "$repo/$PATCH"); then
  log "patch applies cleanly"
else
  die "patch does not apply to vte $new_ver; rebase $PATCH against tag $new_ver and re-run"
fi

if [[ $VERIFY == 1 ]]; then
  log "verify only; nothing changed"
  exit 0
fi

log "new packaging release: $tag (current: $local_tag)"

arch_pkgbuild=$(curl -fsSL "$ARCH_PKG_RAW/$tag/PKGBUILD") \
  || die "cannot fetch the Arch PKGBUILD for tag $tag"
src_sum=$(printf '%s\n' "$arch_pkgbuild" \
  | sed -n "s/^b2sums=('\([0-9a-fA-F]\{64,\}\)'.*/\1/p" | head -n1)
if [[ -z $src_sum ]]; then
  src_sum=SKIP
  log "warning: no source checksum in the Arch PKGBUILD, using SKIP"
fi
patch_sum=$(b2sum "$PATCH" | awk '{print $1}')

log "updating PKGBUILD"
python3 - "$new_ver" "$new_rel" "$src_sum" "$patch_sum" "$local_ver" <<'PY'
import re
import sys

new_ver, new_rel, src_sum, patch_sum, old_ver = sys.argv[1:]

path = 'PKGBUILD'
text = open(path).read()
text = re.sub(r'^pkgver=.*$', f'pkgver={new_ver}', text, count=1, flags=re.M)
text = re.sub(r'^pkgrel=.*$', f'pkgrel={new_rel}', text, count=1, flags=re.M)
text = re.sub(r'b2sums=\([^)]*\)',
              f"b2sums=('{src_sum}'\n        '{patch_sum}')",
              text, count=1, flags=re.S)
open(path, 'w').write(text)

if old_ver != new_ver:
    readme = 'README.md'
    text = open(readme).read().replace(old_ver, new_ver)
    open(readme, 'w').write(text)
PY

if [[ $BUILD == 1 ]]; then
  log "building (makepkg -f -C -s)"
  if ! makepkg -f -C -s --noconfirm; then
    die "build failed; PKGBUILD/README have already been updated, inspect the log or 'git restore PKGBUILD README.md'"
  fi

  shopt -s nullglob
  arch=$(uname -m)
  pkgs=(vte3-kitty-"$new_ver"-"$new_rel"-"$arch".pkg.tar.zst
        vte4-kitty-"$new_ver"-"$new_rel"-"$arch".pkg.tar.zst)
  shopt -u nullglob
  ((${#pkgs[@]} == 2)) || die "expected package files not found after build"

  log "built:"
  printf '      %s\n' "${pkgs[@]}"
  printf '\nInstall with (answer the conflict prompts with yes):\n'
  printf '  yes | sudo pacman -U %s\n' "${pkgs[*]}"
else
  log "build skipped (--no-build)"
fi

printf '\nReview and commit:\n'
printf '  git diff\n'
printf '  git add -A && git commit -S -m "Update to %s"\n' "$tag"
