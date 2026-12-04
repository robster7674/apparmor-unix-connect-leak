#!/bin/bash
# The other leak (fixed upstream in 33ed50716251, "apparmor: fix refcount leak in aa_get_newest_profile()"):
# labels_profile() evaluated its argument twice, so every aa_get_newest_profile() call leaked one profile reference.
# A task that enters a policy namespace looks up the namespace's unconfined profile through that function, so the
# namespace is never freed. Runs as root on the kernel under test; prints one RESULT line per case.
#
# E2 (needs only bpftrace and aa-exec): make a namespace with mkdir under
#     /sys/kernel/security/apparmor/policy/namespaces, run `aa-exec -p :ns:unconfined -- true` N times (N = 0, 1, 5),
#     remove it with rmdir, count aa_free_ns() calls for it over WAIT seconds. Fixed: freed for every N.
#     With the bug: N = 0 is freed (the control), N >= 1 is not.
# E1 (only when Incus is installed, or with E1=1): the same through Incus, which gives each container its own namespace.
#     Launch a container, `incus exec` N times, delete it, count aa_free_ns() for its namespace. Fixed: freed for every
#     N. With the bug nothing is freed, N = 0 included: starting the container already enters the namespace by the
#     same lookup. The image has no init system (init is `sleep`), so the container makes no AF_UNIX stream connects,
#     which would pin the namespace through the connect leak (guest-test.sh) instead.
#     IMG names a local Incus image; if it does not exist it is built with debootstrap from the Ubuntu archive (MIRROR).
#
# Read E1 with care: on every kernel tried so far (Ubuntu 6.8 and 7.0, stable 7.3.5 with and without fix.patch) the
# Incus namespace was never freed, so E1 only tells a kernel apart by the refs it leaves (see the README). E2 is the
# test of this leak. On Ubuntu 7.0.0-44 E2 reads NOT_FREED even for N = 0: there rmdir never evicts the namespace's
# apparmorfs inodes, which keep five references (also in the README).
set -u
WAIT=${WAIT:-30}
uname -r
NSDIR=/sys/kernel/security/apparmor/policy/namespaces
D=$(mktemp -d /tmp/aae.XXXX)

# watch_start PREFIX SECONDS OUT: count aa_free_ns() calls for namespaces whose name starts with PREFIX.
watch_start() {
  bpftrace -q -e "BEGIN { printf(\"READY\n\"); } fentry:aa_free_ns /strncmp(str(args->ns->base.name), \"$1\", ${#1}) == 0/ { @n++; }
    interval:s:$2 { exit(); } END { printf(\"FREES %d\n\", @n); clear(@n); }" > "$3" 2>&1 &
  WPID=$!
  for _ in $(seq 600); do grep -q READY "$3" && return 0; kill -0 $WPID 2>/dev/null || break; sleep 0.5; done
  echo "bpftrace did not attach:"; cat "$3"; return 1
}
verdict() { [ "${1:-0}" -ge 1 ] && echo FREED || echo NOT_FREED; }

# E2
for n in 0 1 5; do
  ns=aae2n$n-$$
  mkdir "$NSDIR/$ns" || exit 1
  for _ in $(seq "$n"); do aa-exec -p ":$ns:unconfined" -- true || exit 1; done
  watch_start "$ns" "$WAIT" "$D/e2.$n" || exit 1
  rmdir "$NSDIR/$ns"
  wait "$WPID"; f=$(awk '/^FREES/{print $2}' "$D/e2.$n")
  echo "RESULT E2 n=$n frees=$f $(verdict "$f")"
done

# E1
if [ -n "${E1:-}" ] || command -v incus >/dev/null; then
  IMG=${IMG:-aa-exec-test}; MIRROR=${MIRROR:-http://archive.ubuntu.com/ubuntu}
  incus version | head -1
  if ! incus image info "$IMG" >/dev/null 2>&1; then
    B=$(mktemp -d /tmp/aaimg.XXXX)
    debootstrap --variant=minbase --include=python3-minimal noble "$B/rootfs" "$MIRROR" > "$B/debootstrap.log" 2>&1 \
      || { tail -20 "$B/debootstrap.log"; exit 1; }
    printf '#!/bin/sh\nexec sleep infinity\n' > "$B/rootfs/sbin/init.aa"; chmod 755 "$B/rootfs/sbin/init.aa"
    ln -sf init.aa "$B/rootfs/sbin/init"
    printf 'architecture: x86_64\ncreation_date: %s\nproperties:\n  description: aa exec test (minbase noble, no init)\n' \
      "$(date +%s)" > "$B/metadata.yaml"
    tar -C "$B" -czf "$B/img.tar.gz" metadata.yaml rootfs
    incus image import "$B/img.tar.gz" --alias "$IMG" >/dev/null || exit 1
    rm -rf "$B"
  fi
  for n in 0 1 5; do
    c=aae1n$n-$$
    incus launch -q "$IMG" "$c" || exit 1
    for _ in $(seq 30); do [ "$(incus list -f csv -c s "$c")" = RUNNING ] && break; sleep 1; done
    ns=$(ls "$NSDIR" | grep -m1 "^incus-${c}_")
    [ -n "$ns" ] || { echo "no AppArmor namespace for $c under $NSDIR:"; ls "$NSDIR"; exit 1; }
    for _ in $(seq "$n"); do incus exec "$c" -- /bin/true; done
    watch_start "incus-${c}_" "$WAIT" "$D/e1.$n" || exit 1
    incus delete -f "$c"
    wait "$WPID"; f=$(awk '/^FREES/{print $2}' "$D/e1.$n")
    echo "RESULT E1 n=$n ns=$ns frees=$f $(verdict "$f")"
  done
fi
rm -rf "$D"
