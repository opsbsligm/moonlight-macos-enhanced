#!/usr/bin/env bash
set -euo pipefail

# One command answers "are the images about to be published the images that were
# built", and both the rehearsal in the aggregate job and the release job run
# exactly this line. Writing it twice is how a release gets published through a
# check nobody exercised: the release job only runs on a tag, so the second copy
# would have gone months without running once, and a typo in it would have been
# discovered on the one day it mattered.
SCRIPT_PATH="${BASH_SOURCE[0]:-$0}"
SCRIPT_DIR="$(cd -- "$(dirname -- "$SCRIPT_PATH")" && pwd)"
PROJECT_DIR="$(dirname -- "$SCRIPT_DIR")"

CHECKSUM_DIR="${1:-checksums}"
IMAGES_DIR="${2:-dist}"

if [[ ! -d "$CHECKSUM_DIR" ]]; then
  echo "error: no checksum directory at $CHECKSUM_DIR, so nothing could be verified" >&2
  exit 1
fi
if [[ ! -d "$IMAGES_DIR" ]]; then
  echo "error: no image directory at $IMAGES_DIR, so there is nothing to verify against" >&2
  exit 1
fi

shopt -s nullglob dotglob
variants=(arm64 x86_64 universal)
images=("$IMAGES_DIR"/*)
sidecars=("$CHECKSUM_DIR"/*)
if (( ${#images[@]} != ${#variants[@]} || ${#sidecars[@]} != ${#variants[@]} )); then
  echo "error: expected exactly three release images and three matching checksums" >&2
  exit 1
fi
for variant in "${variants[@]}"; do
  name="Moonlight-macOS-Enhanced-$variant.dmg"
  for asset in "$IMAGES_DIR/$name" "$CHECKSUM_DIR/$name.sha256"; do
    if [[ ! -f "$asset" || ! -s "$asset" || -L "$asset" ]]; then
      echo "error: expected a nonempty regular file at $asset" >&2
      exit 1
    fi
  done
done

python3 "$PROJECT_DIR/scripts/dmg-audit.py" --verify-checksums "${sidecars[@]}" --search "$IMAGES_DIR"
cp "${sidecars[@]}" "$IMAGES_DIR"/
