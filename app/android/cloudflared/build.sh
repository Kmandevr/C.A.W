#!/usr/bin/env bash
# Builds cloudflared for the APK (the AI connector's opt-in public tunnel): the pinned release's source, checked by
# SHA-256 and by the commit git archive recorded in it, compiled for GOOS=android with cgo through the NDK (so names
# resolve through bionic, not Go's resolver, which needs the /etc/resolv.conf Android lacks), and written as
# jniLibs/arm64-v8a/libcloudflared.so, because Android 10+ executes only files the APK installs in nativeLibraryDir.
# Usage: build.sh <android ndk dir> <output dir>
# Env: CLOUDFLARED_VERSION, CLOUDFLARED_COMMIT, CLOUDFLARED_SRC_SHA256, GO_VERSION, GO_SHA256 (app.yml pins them).
set -euo pipefail
ndk="$1" out="$2"
: "${CLOUDFLARED_VERSION:?}" "${CLOUDFLARED_COMMIT:?}" "${CLOUDFLARED_SRC_SHA256:?}" "${GO_VERSION:?}" "${GO_SHA256:?}"
work=$(mktemp -d)
trap 'chmod -R u+w "$work" 2>/dev/null; rm -rf "$work"' EXIT # Go's module cache is read-only

# Go, exactly the version cloudflared's go.mod names (its Makefile builds with that toolchain), from go.dev by hash.
curl --fail --location --retry 3 --silent --show-error "https://go.dev/dl/go${GO_VERSION}.linux-amd64.tar.gz" \
  --output "$work/go.tar.gz"
echo "${GO_SHA256}  $work/go.tar.gz" | sha256sum --check --quiet
tar -xzf "$work/go.tar.gz" -C "$work"
export PATH="$work/go/bin:$PATH" GOTOOLCHAIN=local GOPATH="$work/gopath" GOCACHE="$work/gocache"

# The source: GitHub's tag archive, which git archive stamps with the commit it was made from.
curl --fail --location --retry 3 --silent --show-error \
  "https://github.com/cloudflare/cloudflared/archive/refs/tags/${CLOUDFLARED_VERSION}.tar.gz" --output "$work/src.tar.gz"
echo "${CLOUDFLARED_SRC_SHA256}  $work/src.tar.gz" | sha256sum --check --quiet
gzip -dc "$work/src.tar.gz" > "$work/src.tar"
commit=$(git get-tar-commit-id < "$work/src.tar")
if [[ "$commit" != "$CLOUDFLARED_COMMIT" ]]; then
  echo "::error::cloudflared ${CLOUDFLARED_VERSION} archive is commit $commit, expected $CLOUDFLARED_COMMIT" >&2
  exit 1
fi
tar -xf "$work/src.tar" -C "$work"
src="$work/cloudflared-${CLOUDFLARED_VERSION}"
want_go=$(sed -n 's/^go \([0-9.]*\)$/\1/p' "$src/go.mod")
if [[ "$want_go" != "$GO_VERSION" ]]; then
  echo "::error::cloudflared ${CLOUDFLARED_VERSION} wants Go $want_go; GO_VERSION is $GO_VERSION" >&2
  exit 1
fi

# Its Makefile's `cloudflared` target, for Android: the same package, -mod=readonly, GOFIPS140=off and version stamp;
# plus -trimpath, -s -w (no symbol tables) and an explicit PIE (Android runs only position-independent executables).
cc=$(echo "$ndk"/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android26-clang)
[[ -x "$cc" ]] || { echo "::error::no NDK clang at $cc" >&2; exit 1; }
build_time=$(date -u -d "@$(stat -c %Y "$src/RELEASE_NOTES")" '+%Y-%m-%d-%H:%M UTC')
mkdir -p "$out/jniLibs/arm64-v8a"
(cd "$src" && GOOS=android GOARCH=arm64 CGO_ENABLED=1 CC="$cc" GOFIPS140=off \
  go build -mod=readonly -trimpath -buildmode=pie \
    -ldflags="-s -w -X main.Version=${CLOUDFLARED_VERSION} -X 'main.BuildTime=${build_time}'" \
    -o "$out/jniLibs/arm64-v8a/libcloudflared.so" ./cmd/cloudflared)

# Its licences: notices.sh fails on a module with a GNU licence or none, and every module in this binary must be in the
# notices the app ships (app/assets/legal/CLOUDFLARED-THIRD-PARTY.txt; regenerate it with notices.sh when this fails).
here=$(cd "$(dirname "$0")" && pwd)
"$here/notices.sh" "$work/go" "$out/jniLibs/arm64-v8a/libcloudflared.so" > "$work/notices.txt"
headers() { grep '^Module: ' "$1" | LC_ALL=C sort -u; }
missing=$(LC_ALL=C comm -23 <(headers "$work/notices.txt") <(headers "$here/../../assets/legal/CLOUDFLARED-THIRD-PARTY.txt"))
if [[ -n "$missing" ]]; then
  echo "::error::cloudflared links modules the app's notices don't list: $(echo "$missing" | tr '\n' ';')" >&2
  exit 1
fi
file "$out/jniLibs/arm64-v8a/libcloudflared.so" 2>/dev/null || true
ls -l "$out/jniLibs/arm64-v8a"
