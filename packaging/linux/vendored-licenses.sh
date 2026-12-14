#!/bin/bash
# Generates vendored-crates.txt for a Linux package (LINUX-C9a2 §3.2; docs/spec/linux.md §9):
#   1. Sorted index of external crates linked into the target (`<name> v<ver> ... <license>`)
#   2. Top-level LICENSE*/LICENCE*/COPYING*/NOTICE* texts from each crate's versioned directory under $PWD/vendor/
#
# Usage: bash packaging/linux/vendored-licenses.sh (--package <pkg> | --manifest-path <path>) <output-path>
set -euo pipefail

[ "$#" -eq 3 ] && [ -n "$2" ] && [ -n "$3" ] || {
  echo "usage: $0 (--package <pkg> | --manifest-path <path>) <output-path>" >&2
  exit 2
}

case "$1" in
  --package) tree_target=(-p "$2") ;;
  --manifest-path) tree_target=(--manifest-path "$2") ;;
  *)
    echo "usage: $0 (--package <pkg> | --manifest-path <path>) <output-path>" >&2
    exit 2
    ;;
esac
out="$3"

vendor_dir="$PWD/vendor"
[ -d "$vendor_dir" ] || { echo "error: vendor directory not found at $vendor_dir" >&2; exit 1; }

CARGO_CONFIG=(
  --config 'source.crates-io.replace-with="vendored-sources"'
  --config "source.vendored-sources.directory=\"$vendor_dir\""
)

# No local workspace/path crates (` (/...`), strip duplicate-node ` (*)` markers, sort deterministically.
index="$(cargo tree --locked --offline "${tree_target[@]}" -e normal,build --prefix none --format '{p} {l}' "${CARGO_CONFIG[@]}" \
  | sed 's/ (\*)$//' | sed '/ (\//d' | LC_ALL=C sort -u)"
[ -n "$index" ] || { echo "error: cargo tree produced no external crates for $1 $2" >&2; exit 1; }

mkdir -p "$(dirname "$out")"
tmp="$(mktemp "${out}.XXXXXX")"
trap 'rm -f "$tmp"' EXIT

{
  printf '%s\n' "$index"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    read -r name raw_ver _ <<< "$line"
    ver="${raw_ver#v}"
    dir="$vendor_dir/$name-$ver"
    if [ ! -d "$dir" ]; then
      echo "error: versioned vendored directory $dir not found" >&2
      exit 1
    fi
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      printf '\n=== %s %s (%s) ===\n' "$name" "$ver" "$(basename "$f")"
      cat "$f"
      if [ -s "$f" ] && [ -n "$(tail -c 1 "$f" | tr -d '\0')" ]; then printf '\n'; fi
    done < <(find "$dir" -maxdepth 1 -type f \( -iname 'LICENSE*' -o -iname 'LICENCE*' -o -iname 'COPYING*' -o -iname 'NOTICE*' \) -print | LC_ALL=C sort)
  done <<< "$index"
} > "$tmp"

mv "$tmp" "$out"
chmod 0644 "$out"
