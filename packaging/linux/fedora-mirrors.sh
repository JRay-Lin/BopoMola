# Sourced by build.sh (phase 1) and install-test.sh in Fedora containers, and prepended by repo-verify.sh to its Fedora
# install script, before the first dnf call (docs/spec/linux.md §9).
# The stock repos pick a mirror through the metalink; a mirror picked that way once stalled until the job's time limit. This
# overrides the fedora and updates repos with four fixed mirrors registered with Fedora, tried in order, turns the Cisco
# openh264 repo off (nothing here needs it, and it is the only other metalink), and makes dnf drop a mirror that sends less
# than minrate bytes per second for timeout seconds (dnf5.conf(5)), so it moves to the next baseurl.
# The override goes through /etc/dnf/repos.override.d (dnf5.conf(5), "Drop-in repo directories"), which applies by repo ID
# wherever the repo file lives: the Fedora 44 image keeps it in /etc/yum.repos.d, the Fedora 45 image in /usr/share/dnf5/repos.d.
fedora_mirrors() {
  local p
  _fm_urls() {  # one baseurl value: the four mirrors with the same path
    printf 'https://mirrors.kernel.org/fedora/%s https://mirrors.mit.edu/fedora/linux/%s https://mirror.math.princeton.edu/pub/fedora/linux/%s https://dl.fedoraproject.org/pub/fedora/linux/%s' "$1" "$1" "$1" "$1"
  }
  mkdir -p /etc/dnf/repos.override.d
  {
    printf '[fedora]\nmetalink=\nbaseurl=%s\n\n' "$(_fm_urls 'releases/$releasever/Everything/$basearch/os/')"
    printf '[updates]\nmetalink=\nbaseurl=%s\n\n' "$(_fm_urls 'updates/$releasever/Everything/$basearch/')"
    printf '[fedora-cisco-openh264]\nenabled=0\n'
  } > /etc/dnf/repos.override.d/50-bopomola-ci-mirrors.repo
  printf '%s\n' timeout=20 minrate=65536 >> /etc/dnf/dnf.conf   # dnf.conf holds only [main]
  # Fail closed: the configuration dnf will use must name the pinned mirror and no metalink, or the job stops here.
  p="$(dnf --dump-repo-config=fedora,updates)" || { echo "fedora_mirrors: dnf --dump-repo-config failed" >&2; return 1; }
  if ! grep -q 'mirrors\.kernel\.org' <<<"$p" || grep -q 'mirrors\.fedoraproject\.org/metalink' <<<"$p"; then
    echo "fedora_mirrors: the override did not take; dnf would still use the metalink:" >&2
    printf '%s\n' "$p" | grep -E '^=+ "|baseurl|metalink' >&2
    return 1
  fi
  printf '%s\n' "$p" | grep -E '^=+ "|^(baseurl|metalink) ' || true   # dnf5 heads each repo with ======== "<id>" repository configuration
}
