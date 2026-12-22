#!/bin/bash
# Downloads the official Arch Linux ARM aarch64 rootfs tarball + detached OpenPGP signature,
# verifies the signature fail-closed with `gpgv --status-fd 1` against the committed
# packaging/linux/archlinuxarm-builder.asc keyring (pinned primary fingerprint
# 68B3537F39A313B3E574D06777193F152BDBE6A6, strong SHA-256/384/512 digest only), and pipes
# the verified tarball directly into `docker import` without ever extracting on the host (F-ARM-01).
#
# Usage: bash packaging/linux/archarm-import.sh <image-tag>
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
KEYRING_ASC="$HERE/archlinuxarm-builder.asc"
EXPECTED_FPR="68B3537F39A313B3E574D06777193F152BDBE6A6"
export LC_ALL=C.UTF-8

fail() { echo "error: $*" >&2; exit 1; }

tag="${1:-}"
[ -n "$tag" ] || fail "usage: $0 <image-tag>"
[[ "$tag" =~ ^[a-z0-9][a-z0-9._/-]*:[a-z0-9._-]+$ ]] || fail "invalid docker image tag '$tag'"

[ -f "$KEYRING_ASC" ] && [ ! -L "$KEYRING_ASC" ] || fail "missing regular keyring file $KEYRING_ASC"

tmp="$(mktemp -d)"
gnupg_home="$tmp/gnupg"
mkdir -p "$gnupg_home"
chmod 0700 "$gnupg_home"
cleanup() {
  GNUPGHOME="$gnupg_home" gpgconf --kill gpg-agent >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT

# Verify committed public keyring structure & primary fingerprint before dearmoring.
key_colons="$(GNUPGHOME="$gnupg_home" gpg --batch --no-tty --show-keys --with-colons --with-fingerprint "$KEYRING_ASC")"
awk -F: -v want="$EXPECTED_FPR" '
  $1 == "sec" || $1 == "ssb" { print "error: secret key record in committed keyring" > "/dev/stderr"; exit 1 }
  $1 == "pub" { pubs++; in_pub = 1; next }
  $1 == "sub" { in_pub = 0; next }
  $1 == "fpr" && in_pub && pub_fpr == "" { pub_fpr = $10; next }
  END {
    if (pubs != 1) { print "error: expected exactly 1 primary key in keyring, got " pubs > "/dev/stderr"; exit 1 }
    if (pub_fpr != want) { print "error: keyring primary FPR " pub_fpr " != " want > "/dev/stderr"; exit 1 }
  }
' <<< "$key_colons"

keyring_gpg="$tmp/archlinuxarm-builder.gpg"
GNUPGHOME="$gnupg_home" gpg --batch --no-tty --dearmor --output "$keyring_gpg" "$KEYRING_ASC"

tarball="$tmp/ArchLinuxARM-aarch64-latest.tar.gz"
sig="$tmp/ArchLinuxARM-aarch64-latest.tar.gz.sig"

# Official HTTPS-only Arch Linux ARM mirrors (no plaintext HTTP fallback/downgrade).
# Both tarball and .sig are always fetched as a pair from the same mirror over TLS 1.2+,
# and cryptographic verification below is fail-closed.
HTTPS_MIRRORS=(
  "https://fl.us.mirror.archlinuxarm.org/os"
  "https://nj.us.mirror.archlinuxarm.org/os"
  "https://ca.us.mirror.archlinuxarm.org/os"
  "https://eu.mirror.archlinuxarm.org/os"
  "https://de3.mirror.archlinuxarm.org/os"
  "https://sg.mirror.archlinuxarm.org/os"
)

verified=0
for base in "${HTTPS_MIRRORS[@]}"; do
  rm -f "$tarball" "$sig"
  echo "Fetching ArchLinuxARM-aarch64-latest from $base ..."
  if ! curl --proto '=https' --tlsv1.2 --proto-redir '=https' -fsSL \
       --connect-timeout 20 --max-time 600 --retry 2 --retry-delay 5 \
       -o "$sig" "$base/ArchLinuxARM-aarch64-latest.tar.gz.sig" \
     || ! curl --proto '=https' --tlsv1.2 --proto-redir '=https' -fsSL \
       --connect-timeout 20 --max-time 600 --retry 2 --retry-delay 5 \
       -o "$tarball" "$base/ArchLinuxARM-aarch64-latest.tar.gz"; then
    rm -f "$tarball" "$sig"
    echo "warning: mirror $base download failed, trying next..." >&2
    continue
  fi
  if [ ! -s "$tarball" ] || [ ! -s "$sig" ]; then
    rm -f "$tarball" "$sig"
    echo "warning: mirror $base returned empty tarball or signature, trying next..." >&2
    continue
  fi

  # Fail-closed OpenPGP verification via gpgv --status-fd 1 inside the mirror loop so a
  # mid-sync mirror with mismatched .tar.gz/.sig cleanly rolls over to the next HTTPS mirror.
  if ! status_out="$(gpgv --status-fd 1 --keyring "$keyring_gpg" "$sig" "$tarball")"; then
    rm -f "$tarball" "$sig"
    echo "warning: mirror $base failed gpgv verification, trying next..." >&2
    continue
  fi
  if ! awk -v want="$EXPECTED_FPR" '
    $1 != "[GNUPG:]" { next }
    $2 ~ /^(BADSIG|ERRSIG|EXPSIG|EXPKEYSIG|REVKEYSIG)$/ {
      print "error: gpgv reported failure status " $2 > "/dev/stderr"; exit 1
    }
    $2 == "GOODSIG" { goodsig++; next }
    $2 == "VALIDSIG" {
      validsig++
      sig_fpr = $3
      hash_algo = $10
      sig_class = $11
      prim_fpr = (NF >= 12 && $12 != "" ? $12 : $3)
      if (prim_fpr != want) {
        print "error: VALIDSIG primary FPR " prim_fpr " != expected " want > "/dev/stderr"; exit 1
      }
      if (hash_algo != "8" && hash_algo != "9" && hash_algo != "10") {
        print "error: weak/unsupported OpenPGP hash algorithm " hash_algo " (require SHA-256/384/512: 8/9/10)" > "/dev/stderr"; exit 1
      }
      if (sig_class != "00") {
        print "error: unexpected signature class " sig_class " (expected 00 binary document)" > "/dev/stderr"; exit 1
      }
      print "gpgv ok: VALIDSIG primary=" prim_fpr " sig=" sig_fpr " hash_algo=" hash_algo
    }
    END {
      if (goodsig != 1 || validsig != 1) {
        print "error: expected exactly 1 GOODSIG and 1 VALIDSIG (got goodsig=" goodsig ", validsig=" validsig ")" > "/dev/stderr"
        exit 1
      }
    }
  ' <<< "$status_out"; then
    rm -f "$tarball" "$sig"
    echo "warning: mirror $base failed VALIDSIG policy check, trying next..." >&2
    continue
  fi

  verified=1
  break
done
[ "$verified" -eq 1 ] || fail "failed to download and gpgv-verify ArchLinuxARM-aarch64-latest.tar.gz from all HTTPS mirrors"
[ -s "$tarball" ] && [ -s "$sig" ] || fail "verified ArchLinuxARM tarball or signature is missing"

# Stream verified tarball directly into docker import (never extracted on host).
docker import \
  --change 'ENV PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin' \
  --change 'CMD ["/bin/bash"]' \
  - "$tag" < "$tarball"
echo "Imported verified Arch Linux ARM rootfs as $tag"
