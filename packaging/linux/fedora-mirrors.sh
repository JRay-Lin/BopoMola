# Sourced by build.sh (phase 1) and install-test.sh in Fedora containers, before the first dnf call (docs/spec/linux.md §9).
# The stock repo files pick a mirror through the metalink; a mirror picked that way once stalled on the updates metadata until
# the job's 30-minute limit. This replaces the metalink with four fixed mirrors, tried in order, and makes dnf give up on a mirror
# that sends less than minrate bytes per second for timeout seconds, so it moves to the next one.
fedora_mirrors() {
  local f
  for f in /etc/yum.repos.d/fedora.repo /etc/yum.repos.d/fedora-updates.repo; do
    [ -f "$f" ] || { echo "fedora_mirrors: $f is missing" >&2; return 1; }
    sed -i -E \
      -e 's|^metalink=|#metalink=|' \
      -e 's|^#baseurl=http://download\.example/pub/fedora/linux/(.*)$|baseurl=https://mirrors.kernel.org/fedora/\1 https://mirrors.mit.edu/fedora/linux/\1 https://mirror.math.princeton.edu/pub/fedora/linux/\1 https://dl.fedoraproject.org/pub/fedora/linux/\1|' \
      "$f"
    if grep -q '^metalink=' "$f" || ! grep -q '^baseurl=https://mirrors\.kernel\.org/' "$f"; then
      echo "fedora_mirrors: $f was not rewritten" >&2
      return 1
    fi
  done
  # dnf.conf holds only [main], so appended lines land there. dnf5.conf(5): a server at or below minrate bytes/s for timeout
  # seconds is dropped; with several baseurls the next one is tried.
  printf '%s\n' timeout=20 minrate=65536 >> /etc/dnf/dnf.conf
}
