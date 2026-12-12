#!/usr/bin/env bash
set -euo pipefail

# The script is bash: its word-splitting loops decide what counts as prepared. build.sh
# invoked it through zsh, where an unquoted string does not split, so every bundle read
# as missing on a machine that held all of them, and a prepared tree still hit the
# network on every build -- which is how a flaky CDN turned into a failed build. The
# shebang says bash; honour that even when a caller picks another shell.
if [[ -z "${BASH_VERSION:-}" ]]; then
  exec bash "$0" "$@"
fi

# Download binary frameworks required for building Moonlight.
# These are gitignored due to size and must be fetched before building.
#
# This script is the single source of truth for dependency preparation: both a
# developer machine and CI run exactly these steps. CI used to duplicate the
# download inline, which silently drifted and left Packages/OpenSSL.xcframework
# and libs/openssl absent, so every pipeline run failed before compiling.
# The layout checks at the bottom turn that class of failure into a clear error.

# "${0:A:h}" is a zsh modifier for the script directory, and it reads as an
# unbound variable under bash. Resolving the directory from BASH_SOURCE works on
# both the macOS developer machine and the ubuntu audit runner, so the same
# script is genuinely the single entry point for both.
SCRIPT_PATH="${BASH_SOURCE[0]:-$0}"
SCRIPT_DIR="$(cd -- "$(dirname -- "$SCRIPT_PATH")" && pwd)"
PROJECT_DIR="$(dirname -- "$SCRIPT_DIR")"

XCFRAMEWORKS_DIR="${PROJECT_DIR}/xcframeworks"
OPENSSL_DIR="${PROJECT_DIR}/Packages/OpenSSL.xcframework"
LIBS_DIR="${PROJECT_DIR}/libs"

XCFRAMEWORKS_URL="https://github.com/coofdy/moonlight-mobile-deps/releases/download/latest/moonlight-apple-xcframeworks.zip"
OPENSSL_VERSION="3.5.10"
OPENSSL_URL="https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL_VERSION}/openssl-${OPENSSL_VERSION}.tar.gz"
OPENSSL_MIRROR="https://mirrors.nju.edu.cn/slackware/slackware-current/source/n/openssl/openssl-${OPENSSL_VERSION}.tar.gz"
OPENSSL_SHA256="809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03"

TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/moonlight-deps.XXXXXX")
OPENSSL_WORK_DIR=""
OPENSSL_INSTALL_LOCK=""

cleanup() {
  if [[ -n "$OPENSSL_WORK_DIR" ]]; then
    if [[ ( -e "$OPENSSL_WORK_DIR/previous" || -L "$OPENSSL_WORK_DIR/previous" ) && ! -e "$OPENSSL_DIR" && ! -L "$OPENSSL_DIR" ]]; then
      mv "$OPENSSL_WORK_DIR/previous" "$OPENSSL_DIR" || return 1
    fi
    rm -rf "$OPENSSL_WORK_DIR"
  fi
  if [[ -n "$OPENSSL_INSTALL_LOCK" ]]; then
    rmdir "$OPENSSL_INSTALL_LOCK"
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

fail() {
  echo "error: $*" >&2
  exit 1
}

# A completed download and an archive that arrived whole are two different claims,
# and the pipeline used to make only the first one. unzip -o on a zip whose tail is
# missing can still leave a directory tree behind, and the layout checks downstream
# then blamed the archive for a truncated transfer. Testing the archive is the cheap
# way to keep those two messages apart.
verify_archive() {
  local path="$1" expected="${2:-}" actual
  [[ -s "$path" ]] || return 1
  if [[ -n "$expected" ]]; then
    actual=$(shasum -a 256 "$path") || return 1
    [[ "${actual%% *}" == "$expected" ]] || return 1
  fi
  case "$path" in
    *.tar.gz) tar -tzf "$path" >/dev/null 2>&1 ;;
    *) unzip -t -qq "$path" >/dev/null 2>&1 ;;
  esac
}

# One runner that could not connect to github.com for nine seconds turned both macOS
# builds red, and nothing about the failure was reproducible: curl had no retry and no
# stall limit, so the whole build ended on a single connect attempt and a human had to
# push again. Downloads retry connection failures, give up on a connection that never
# opens rather than one that merely paused, abandon a transfer that has stalled, and
# re-fetch an archive that arrives incomplete.
fetch_archive() {
  local url="$1" out="$2" expected="${3:-}" mirror="${4:-}" attempt
  [[ -z "$mirror" || "$expected" =~ ^[a-f0-9]{64}$ ]] || return 1
  for attempt in 1 2 3; do
    # Use the same digest and retry budget even if the release CDN stalls.
    if [[ "$attempt" -gt 1 && -n "$mirror" ]]; then
      url="$mirror"
    fi
    if curl -L --fail --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 180 \
         --speed-limit 1024 --speed-time 60 \
         --retry 0 -o "$out" "$url" && verify_archive "$out" "$expected"; then
      return 0
    fi
    echo "warning: ${url} did not arrive whole (attempt ${attempt})" >&2
    rm -f "$out"
  done
  return 1
}

# An .xcframework is only valid when its own directory holds Info.plist.
# Unzipping with the wrong -d target leaves one extra level
# (OpenSSL.xcframework/OpenSSL.xcframework), which Xcode can still stumble
# through locally while Package.swift points at the outer shell. Flatten it so
# the resolved bundle is the one the manifest names.
# The xcframeworks archive is only needed when the bundles it provides are
# absent. The old probe asked whether xcframeworks/ was non-empty, and the
# repository commits xcframeworks/.gitignore on purpose so the directory exists
# in a clean checkout, so on every clean checkout the answer was "already
# prepared" and nothing was ever downloaded. Readiness now means the bundles the
# build links against are present with their own Info.plist.
REQUIRED_BUNDLES="FFmpeg.xcframework Opus.xcframework SDL2.xcframework"

missing_bundles() {
  local dir="$1" bundle missing=""
  for bundle in $REQUIRED_BUNDLES; do
    if [[ ! -f "${dir}/${bundle}/Info.plist" ]]; then
      missing="${missing:+${missing} }${bundle}"
    fi
  done
  printf '%s' "$missing"
}

# Searching two roots with one find call fails the whole pipeline whenever one
# root is absent, and head -1 closes the pipe early, which also fails it. Under
# set -euo pipefail both killed the script before its own error message could
# print, so a missing dependency looked like an unexplained exit 1.
first_openssl_headers() {
  local root hit
  for root in "$@"; do
    [[ -d "$root" ]] || continue
    hit=$(find "$root" -type d -path '*macos*arm64_x86_64/OpenSSL.framework/Versions/A/Headers' 2>/dev/null | head -n 1 || true)
    if [[ -n "$hit" ]]; then
      printf '%s' "$hit"
      return 0
    fi
  done
  return 1
}

openssl_headers_match() {
  local header="$1/opensslv.h" expected="$2"
  [[ -f "$header" ]] && awk -v expected="\"$expected\"" '
    $1 == "#" && $2 == "define" && $3 == "OPENSSL_VERSION_STR" && $4 == expected { found = 1 }
    END { exit !found }
  ' "$header"
}

# A same-version cache can predate the umbrella fix. Clang needs the headers
# included directly by the app and moonlight-common to belong to the module.
OPENSSL_PUBLIC_HEADERS=(evp pem pkcs12 rand rsa sha x509 x509v3)
openssl_umbrella_ready() {
  local dir="$1" name
  [[ -f "$dir/OpenSSL.h" ]] || return 1
  for name in "${OPENSSL_PUBLIC_HEADERS[@]}"; do
    [[ -f "$dir/$name.h" ]] || return 1
    grep -Fxq "#include <OpenSSL/$name.h>" "$dir/OpenSSL.h" || return 1
  done
}

openssl_bundle_ready() {
  local path="$1" headers binary arch
  [[ -f "$path/Info.plist" ]] || return 1
  headers=$(first_openssl_headers "$path") || return 1
  openssl_headers_match "$headers" "$OPENSSL_VERSION" || return 1
  openssl_umbrella_ready "$headers" || return 1
  binary="${headers%/Headers}/OpenSSL"
  [[ -f "$binary" ]] || return 1
  # Some Xcode lipo versions treat a second architecture as a second input.
  for arch in x86_64 arm64; do
    xcrun lipo "$binary" -verify_arch "$arch" || return 1
    strings -arch "$arch" -a "$binary" | awk -v expected="$OPENSSL_VERSION" '
      $1 == "OpenSSL" && $2 == expected { found = 1 }
      END { exit !found }
    ' || return 1
  done
}

# moonlight-common includes <openssl/*.h> while the vendored umbrella headers
# include <OpenSSL/*.h>, and libs/ is gitignored by design, so both spellings are
# exposed as links to one Headers directory.
link_openssl_headers() {
  local headers="$1" libs_dir="$2" spelling
  [[ -d "$headers" ]] || fail "no such headers directory: ${headers}"
  mkdir -p "$libs_dir"
  for spelling in openssl OpenSSL; do
    # On a case-insensitive volume the second spelling already resolves.
    if [[ -L "${libs_dir}/${spelling}" && ! "${libs_dir}/${spelling}" -ef "$headers" ]]; then
      ln -sfn "$headers" "${libs_dir}/${spelling}"
    elif [[ ! -e "${libs_dir}/${spelling}" ]]; then
      ln -s "$headers" "${libs_dir}/${spelling}"
      echo "${libs_dir}/${spelling} -> ${headers}"
    elif [[ ! "${libs_dir}/${spelling}" -ef "$headers" ]]; then
      fail "${libs_dir}/${spelling} must resolve to the selected framework headers"
    else
      echo "${libs_dir}/${spelling} already present"
    fi
  done
}

flatten_if_nested() {
  local target="$1"
  local name
  name=$(basename "$target")
  [[ -f "${target}/Info.plist" ]] && return 0
  if [[ ! -f "${target}/${name}/Info.plist" ]]; then
    return 1
  fi
  if [[ $(ls -A "$target" | wc -l | tr -d ' ') -ne 1 ]]; then
    fail "${target} is not an .xcframework (no Info.plist) and holds more than one entry, so the nested bundle cannot be flattened automatically"
  fi
  echo "flattening nested bundle: ${target}/${name} -> ${target}"
  mv "$target" "${TMP_DIR}/unflattened"
  mv "${TMP_DIR}/unflattened/${name}" "$target"
}

# The flattening rule above is the only thing standing between a mistargeted
# unzip and a manifest that points at an empty directory, so it is exercised here
# on three layouts before anything is downloaded. No network, no arguments needed.
if [[ "${1:-}" == "--self-test" ]]; then
  case_dir="$TMP_DIR/self-test"

  mkdir -p "$case_dir/good/OpenSSL.xcframework"
  touch "$case_dir/good/OpenSSL.xcframework/Info.plist"
  flatten_if_nested "$case_dir/good/OpenSSL.xcframework" || {
    echo "self-test: rejected a valid bundle" >&2; exit 1; }
  [[ -f "$case_dir/good/OpenSSL.xcframework/Info.plist" ]] || {
    echo "self-test: moved a valid bundle" >&2; exit 1; }

  mkdir -p "$case_dir/nested/OpenSSL.xcframework/OpenSSL.xcframework"
  touch "$case_dir/nested/OpenSSL.xcframework/OpenSSL.xcframework/Info.plist"
  flatten_if_nested "$case_dir/nested/OpenSSL.xcframework" || {
    echo "self-test: refused to flatten a nested bundle" >&2; exit 1; }
  [[ -f "$case_dir/nested/OpenSSL.xcframework/Info.plist" ]] || {
    echo "self-test: flattening left the manifest target empty" >&2; exit 1; }

  mkdir -p "$case_dir/broken/OpenSSL.xcframework"
  if flatten_if_nested "$case_dir/broken/OpenSSL.xcframework" 2>/dev/null; then
    echo "self-test: accepted a directory that is not an .xcframework" >&2; exit 1;
  fi

  # Readiness has to be judged by the bundles, not by the directory existing:
  # the placeholder .gitignore the repository commits makes an unprepared
  # directory look prepared to any emptiness test.
  mkdir -p "$case_dir/placeholder/xcframeworks"
  : > "$case_dir/placeholder/xcframeworks/.gitignore"
  missing=$(missing_bundles "$case_dir/placeholder/xcframeworks")
  [[ "$missing" == "FFmpeg.xcframework Opus.xcframework SDL2.xcframework" ]] || {
    echo "self-test: a directory holding only .gitignore counted as prepared (missing: ${missing:-none})" >&2; exit 1; }

  for bundle in $REQUIRED_BUNDLES; do
    mkdir -p "$case_dir/complete/xcframeworks/${bundle}"
    touch "$case_dir/complete/xcframeworks/${bundle}/Info.plist"
  done
  [[ -z "$(missing_bundles "$case_dir/complete/xcframeworks")" ]] || {
    echo "self-test: a complete tree reported $(missing_bundles "$case_dir/complete/xcframeworks") as missing" >&2; exit 1; }

  mv "$case_dir/complete/xcframeworks/Opus.xcframework/Info.plist" "$TMP_DIR/parked-Info.plist"
  [[ "$(missing_bundles "$case_dir/complete/xcframeworks")" == "Opus.xcframework" ]] || {
    echo "self-test: a bundle without Info.plist did not count as missing" >&2; exit 1; }

  # The header search has to survive an absent root and a truncated result, the
  # two shapes that used to abort the script in silence.
  mkdir -p "$case_dir/headers/Packages/OpenSSL.xcframework/macos-arm64_x86_64/OpenSSL.framework/Versions/A/Headers"
  mkdir -p "$case_dir/headers/Packages/OpenSSL.xcframework/macos-arm64_x86_64-simulator/OpenSSL.framework/Versions/A/Headers"
  found=$(first_openssl_headers \
    "$case_dir/headers/xcframeworks/OpenSSL.xcframework" \
    "$case_dir/headers/Packages/OpenSSL.xcframework" | head -1) || {
    echo "self-test: an absent first root aborted the header search" >&2; exit 1; }
  [[ -d "$found" && "$found" == *"/macos-arm64_x86_64/OpenSSL.framework/Versions/A/Headers" ]] || {
    echo "self-test: header search returned ${found:-nothing}" >&2; exit 1; }

  printf '# define OPENSSL_VERSION_STR "3.6.0"\n' > "$found/opensslv.h"
  if openssl_headers_match "$found" "$OPENSSL_VERSION"; then
    fail "self-test: accepted a stale OpenSSL cache"
  fi
  printf '# define OPENSSL_VERSION_STR "%s"\n' "$OPENSSL_VERSION" > "$found/opensslv.h"
  openssl_headers_match "$found" "$OPENSSL_VERSION" || fail "self-test: rejected pinned OpenSSL headers"

  for name in "${OPENSSL_PUBLIC_HEADERS[@]}"; do
    touch "$found/$name.h"
    if [[ "$name" != rand ]]; then
      printf '#include <OpenSSL/%s.h>\n' "$name" >> "$found/OpenSSL.h"
    fi
  done
  if openssl_umbrella_ready "$found"; then
    fail "self-test: accepted a cached umbrella missing the rand module"
  fi
  printf '#include <OpenSSL/rand.h>\n' >> "$found/OpenSSL.h"
  openssl_umbrella_ready "$found" || fail "self-test: rejected a complete OpenSSL umbrella"
  mv "$found/rand.h" "$case_dir/saved-rand.h"
  if openssl_umbrella_ready "$found"; then
    fail "self-test: accepted an umbrella referencing an absent header"
  fi
  mv "$case_dir/saved-rand.h" "$found/rand.h"

  link_openssl_headers "$found" "$case_dir/headers/libs"
  [[ -e "$case_dir/headers/libs/openssl" && -e "$case_dir/headers/libs/OpenSSL" ]] || {
    echo "self-test: the header links do not resolve under both spellings" >&2; exit 1; }

  if first_openssl_headers "$case_dir/headers/nowhere" "$case_dir/headers/also-nowhere"; then
    echo "self-test: the header search reported success with nothing to find" >&2; exit 1;
  fi

  # A truncated transfer has to be refused by the fetch, not by the layout check
  # three steps later, so the accept/reject pair is exercised on real archives.
  mkdir -p "$case_dir/payload/inner"
  head -c 4096 /dev/urandom > "$case_dir/payload/inner/blob"
  (cd "$case_dir/payload" && zip -qr "$case_dir/good.zip" inner) || {
    echo "self-test: could not build an archive to test" >&2; exit 1; }
  verify_archive "$case_dir/good.zip" || {
    echo "self-test: rejected a complete archive" >&2; exit 1; }
  local_size=$(wc -c < "$case_dir/good.zip" | tr -d ' ')
  head -c "$(( local_size - 200 ))" "$case_dir/good.zip" > "$case_dir/short.zip"
  if verify_archive "$case_dir/short.zip" 2>/dev/null; then
    echo "self-test: accepted an archive with its tail missing" >&2; exit 1;
  fi
  : > "$case_dir/empty.zip"
  if verify_archive "$case_dir/empty.zip" 2>/dev/null; then
    echo "self-test: accepted an empty file as a download" >&2; exit 1;
  fi

  tar -czf "$case_dir/source.tar.gz" -C "$case_dir/payload" inner
  verified_sha=$(shasum -a 256 "$case_dir/source.tar.gz")
  verify_archive "$case_dir/source.tar.gz" "${verified_sha%% *}" || fail "self-test: rejected verified source"
  (
    # Offline fixture. A bad first response must never bypass verification.
    curl() {
      case "${!#}" in
        https://primary.invalid/*) cat "$case_dir/good.zip" > "$out" ;;
        https://mirror.invalid/*) cat "$case_dir/source.tar.gz" > "$out" ;;
        *) return 1 ;;
      esac
    }
    fetched="$case_dir/fetched.tar.gz"
    fetch_archive https://primary.invalid/src "$fetched" "" https://mirror.invalid/src && \
      fail "self-test: allowed an unpinned mirror"
    fetch_archive https://primary.invalid/src "$fetched" "${verified_sha%% *}" https://mirror.invalid/src || \
      fail "self-test: rejected verified mirror after a corrupt first response"
    cmp "$fetched" "$case_dir/source.tar.gz" || fail "self-test: incorrect fallback archive"
  ) || fail "self-test: mirror verification failed"
  if verify_archive "$case_dir/source.tar.gz" invalid-checksum; then
    fail "self-test: accepted source with a mismatched checksum"
  fi

  echo "dependency layout self-test passed"
  exit 0
fi

echo "=== Downloading xcframeworks (FFmpeg, Opus, SDL2, OpenSSL) ==="
xcframeworks_missing=$(missing_bundles "$XCFRAMEWORKS_DIR")
if [[ -z "$xcframeworks_missing" ]]; then
  echo "xcframeworks/ holds ${REQUIRED_BUNDLES}, skipping download"
else
  fetch_archive "$XCFRAMEWORKS_URL" "$TMP_DIR/xcframeworks.zip" || \
    fail "could not download ${XCFRAMEWORKS_URL}: the host refused or the transfer never completed"
  mkdir -p "$XCFRAMEWORKS_DIR"
  unzip -o "$TMP_DIR/xcframeworks.zip" -d "$XCFRAMEWORKS_DIR"
  echo "xcframeworks downloaded to $XCFRAMEWORKS_DIR"
  xcframeworks_missing=$(missing_bundles "$XCFRAMEWORKS_DIR")
  [[ -z "$xcframeworks_missing" ]] || \
    fail "the archive did not provide ${xcframeworks_missing}; xcframeworks/ holds $(ls -A "$XCFRAMEWORKS_DIR" | tr '\n' ' ')"
fi

echo "=== Preparing OpenSSL $OPENSSL_VERSION ==="
if openssl_bundle_ready "$OPENSSL_DIR"; then
  echo "The cached macOS OpenSSL framework matches the pinned release"
else
  mkdir -p "${OPENSSL_DIR%/*}"
  OPENSSL_WORK_DIR=$(mktemp -d "${OPENSSL_DIR%/*}/.openssl-build.XXXXXX")
  archive="$OPENSSL_WORK_DIR/openssl-source.tar.gz"
  fetch_archive "$OPENSSL_URL" "$archive" "$OPENSSL_SHA256" "$OPENSSL_MIRROR" || \
    fail "could not retrieve the verified OpenSSL $OPENSSL_VERSION source archive"
  bash "$SCRIPT_DIR/build-openssl-framework.sh" "$archive" "$OPENSSL_VERSION" "$OPENSSL_WORK_DIR"
  incoming="$OPENSSL_WORK_DIR/OpenSSL.xcframework"
  openssl_bundle_ready "$incoming" || fail "built OpenSSL framework failed its architecture or version check"
  lock="${OPENSSL_DIR%/*}/.openssl-install-lock"
  mkdir "$lock" || fail "another process is installing the OpenSSL framework"
  OPENSSL_INSTALL_LOCK="$lock"
  if ! openssl_bundle_ready "$OPENSSL_DIR"; then
    if [[ -e "$OPENSSL_DIR" || -L "$OPENSSL_DIR" ]]; then
      mv "$OPENSSL_DIR" "$OPENSSL_WORK_DIR/previous"
    fi
    mv "$incoming" "$OPENSSL_DIR"
  fi
fi

flatten_if_nested "$OPENSSL_DIR" || fail "${OPENSSL_DIR} is missing"
[[ -f "${OPENSSL_DIR}/Info.plist" ]] || \
  fail "${OPENSSL_DIR} has no Info.plist; Packages/OpenSSL-Package/Package.swift resolves its binary target to this exact directory"

# moonlight-common.xcodeproj resolves OpenSSL headers through HEADER_SEARCH_PATHS "../libs/**".
# common-c includes <openssl/*.h> while the vendored Umbrella headers include <OpenSSL/*.h>,
# so expose the framework Headers directory under both spellings. Without this step a fresh
# clone fails to compile moonlight-common because libs/ is gitignored by design.
echo "=== Linking OpenSSL headers into libs/ ==="
OPENSSL_HEADERS=$(first_openssl_headers "$OPENSSL_DIR") || OPENSSL_HEADERS=""

if [[ -z "$OPENSSL_HEADERS" ]]; then
  echo "error: no macOS OpenSSL headers found under ${OPENSSL_DIR}" >&2
  exit 1
fi

link_openssl_headers "$OPENSSL_HEADERS" "$LIBS_DIR"

# A dangling symlink reads as "present" to [[ -e ]] only when it resolves, but a
# symlink copied from a stale tree can point at a path that no longer exists.
# Verify the header actually opens, because a broken libs/openssl fails much
# later inside moonlight-common with a message that names neither of these steps.
for spelling in openssl OpenSSL; do
  [[ -f "${LIBS_DIR}/${spelling}/evp.h" ]] || \
    fail "libs/${spelling}/evp.h is not readable; the symlink is stale, remove libs/ and rerun"
done

echo "=== All frameworks ready ==="
