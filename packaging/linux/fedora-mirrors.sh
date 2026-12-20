# Sourced by build.sh (phase 1) and install-test.sh in Fedora containers, and prepended by repo-verify.sh to its Fedora
# install script, before the first dnf call (docs/spec/linux.md §9).
# The stock repos pick a mirror through the metalink; a mirror picked that way once stalled until the job's time limit.
# This points the fedora and updates repos at one mirror, mirror.twds.com.tw (registered with Fedora), and drops the
# metalink. One mirror, not a list: dnf reads repomd.xml from one baseurl and may fetch the files it names from another,
# and mirrors sync at different times, so a list of several fails with 404s whenever one of them lags (measured on
# 2026-12-18: two of four listed mirrors were one and six days behind, and every Fedora cell stopped on 404s and
# timeouts). It also turns the Cisco openh264 repo off (nothing here needs it, and it is the only other metalink), and
# makes dnf give up on a transfer slower than minrate bytes per second for timeout seconds (dnf5.conf(5)), so a stall
# fails the step at once instead of running into the job's time limit.
# The override goes through /etc/dnf/repos.override.d (dnf5.conf(5), "Drop-in repo directories"), which applies by repo ID
# wherever the repo file lives: the Fedora 44 image keeps it in /etc/yum.repos.d, the Fedora 45 image in /usr/share/dnf5/repos.d.
fedora_mirrors() {
  local p
  mkdir -p /etc/dnf/repos.override.d
  {
    printf '[fedora]\nmetalink=\nbaseurl=%s\n\n' 'https://mirror.twds.com.tw/fedora/fedora/linux/releases/$releasever/Everything/$basearch/os/'
    printf '[updates]\nmetalink=\nbaseurl=%s\n\n' 'https://mirror.twds.com.tw/fedora/fedora/linux/updates/$releasever/Everything/$basearch/'
    printf '[fedora-cisco-openh264]\nenabled=0\n'
  } > /etc/dnf/repos.override.d/50-bopomola-ci-mirrors.repo
  printf '%s\n' timeout=20 minrate=65536 >> /etc/dnf/dnf.conf   # dnf.conf holds only [main]
  # Fail closed: the configuration dnf will use must name the pinned mirror and no metalink, or the job stops here.
  p="$(dnf --dump-repo-config=fedora,updates)" || { echo "fedora_mirrors: dnf --dump-repo-config failed" >&2; return 1; }
  if ! grep -q 'mirror\.twds\.com\.tw' <<<"$p" || grep -q 'mirrors\.fedoraproject\.org/metalink' <<<"$p"; then
    echo "fedora_mirrors: the override did not take; dnf would still use the metalink:" >&2
    printf '%s\n' "$p" | grep -E '^=+ "|baseurl|metalink' >&2
    return 1
  fi
  printf '%s\n' "$p" | grep -E '^=+ "|^(baseurl|metalink) ' || true   # dnf5 heads each repo with ======== "<id>" repository configuration
}
