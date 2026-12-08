#!/usr/bin/env bash
# Writes the third-party notices for cloudflared binaries (app/assets/legal/CLOUDFLARED-THIRD-PARTY.txt, made from the
# APK's and the Windows build's): every Go module `go version -m` says is linked into any of them, read from the module
# cache, with each licence, NOTICE and PATENTS file whole, plus the Go standard library's licence. Fails on a module
# with no licence file or one that names a GNU licence (C.A.W allows only permissive licences).
# Usage: notices.sh <go root> <cloudflared binary>...   (go on PATH; modules fetched through the usual GOPROXY)
set -euo pipefail
goroot="$1"; shift
work=$(mktemp -d)
trap 'chmod -R u+w "$work" 2>/dev/null; rm -rf "$work"' EXIT # Go's module cache is read-only
cd "$work"  # module downloads need no go.mod; this keeps them away from any project's
# "dep <path> <version> [sum]", then for a replaced module "=> <path> <version> <sum>": the code linked is the latter's.
for bin in "$@"; do go version -m "$bin"; done | awk -F'\t' '
  $2 == "dep" { if (p != "") print p, v, s; p = $3; v = $4; s = $3 "@" $4; next }
  $2 == "=>"  { s = $3 "@" $4; next }
  END { if (p != "") print p, v, s }' | LC_ALL=C sort -u > modules.txt
[[ -s modules.txt ]] || { echo "::error::no Go modules found in $*" >&2; exit 1; }
{
  echo "Third-party software in cloudflared, as bundled with C.A.W for the AI connector's public tunnel."
  echo "Each Go module linked into the Android or Windows build ($(wc -l < modules.txt | tr -d ' ') modules, from \`go version -m\`), with its licence texts."
  echo
  echo "================================================================================"
  echo "Module: Go standard library ($(go version -m "$1" | head -1 | awk '{print $2}'))"
  echo "================================================================================"
  cat "$goroot/LICENSE"
  while read -r path version source; do
    dir=$(go mod download -json "$source" | sed -n 's/^[[:space:]]*"Dir": "\(.*\)",$/\1/p')
    [[ -d "$dir" ]] || { echo "::error::could not fetch $source" >&2; exit 1; }
    mapfile -t files < <(find "$dir" -maxdepth 1 -type f \
      \( -iname 'licen[cs]e*' -o -iname 'copying*' -o -iname 'notice*' -o -iname 'patents*' \) | LC_ALL=C sort)
    [[ ${#files[@]} -gt 0 ]] || { echo "::error::$source has no licence file" >&2; exit 1; }
    if grep -qiE 'GNU (Lesser |Library |Affero )?General Public' "${files[@]}"; then
      echo "::error::$source names a GNU licence: ${files[*]##*/}" >&2; exit 1
    fi
    echo
    echo "================================================================================"
    if [[ "$source" == "$path@$version" ]]; then echo "Module: $path $version"; else echo "Module: $path $version (built from $source)"; fi
    echo "================================================================================"
    for f in "${files[@]}"; do
      echo "--- ${f##*/}"
      cat "$f"
      echo
    done
  done < modules.txt
}
