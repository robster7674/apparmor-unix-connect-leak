#!/bin/bash
# stack-test.sh: finding B (#4553) without Incus. A task stacked as p//&:ns:unconfined creates a compound label in
# ns's labelset; its proxy holds a ref on it and it holds ns's unconfined profile. destroy_ns() never updates that
# labelset, so once ns is off its parent's list nothing drops the proxy's ref and ns is never freed.
# Runs as root on the kernel under test (bpftrace, aa-exec, apparmor_parser); one RESULT line per case.
#   S0  control: mkdir ns, aa-exec -p :ns:unconfined, rmdir ns                    expect FREED on v7.3.5
#   S1  Incus order: load p, mkdir ns, aa-exec -p 'p//&:ns:unconfined', rmdir ns, remove p   v7.3.5: NOT_FREED (B)
#   S2  reverse order: same, remove p, then rmdir ns                                 v7.3.5: NOT_FREED (B)
# With fix-b.patch all three read FREED.
set -u
WAIT=${WAIT:-30}
uname -r
NSDIR=/sys/kernel/security/apparmor/policy/namespaces
D=$(mktemp -d /tmp/aas.XXXX)
watch_start() {
  bpftrace -q -e "BEGIN { printf(\"READY\n\"); } fentry:aa_free_ns /strncmp(str(args->ns->base.name), \"$1\", ${#1}) == 0/ { @n++; }
    interval:s:$2 { exit(); } END { printf(\"FREES %d\n\", @n); clear(@n); }" > "$3" 2>&1 &
  WPID=$!
  for _ in $(seq 600); do grep -qs READY "$3" && return 0; kill -0 $WPID 2>/dev/null || break; sleep 0.5; done
  echo "bpftrace did not attach:"; cat "$3"; return 1
}
# No FREES line (bpftrace died) is an error, not NOT_FREED: only a clean run may read as finding B.
verdict() { [ -z "$1" ] && echo ERROR || { [ "$1" -ge 1 ] && echo FREED || echo NOT_FREED; }; }
unload_p() { apparmor_parser -q -R <(printf 'profile %s {\n}\n' "$1") || { echo "removing $1 failed"; exit 1; }; }
rmdir_ns() { rmdir "$NSDIR/$1" || { echo "rmdir $1 failed"; exit 1; }; }
load_p() { printf 'profile %s flags=(complain) {\n}\n' "$1" | apparmor_parser -q -a || exit 1; }

for c in S0 S1 S2; do
  ns=aas${c,,}-$$; p=aasp${c,,}-$$
  mkdir "$NSDIR/$ns" || exit 1
  if [ $c = S0 ]; then aa-exec -p ":$ns:unconfined" -- true || exit 1
  else load_p "$p"; aa-exec -p "$p//&:$ns:unconfined" -- cat /proc/self/attr/current || exit 1; fi
  watch_start "$ns" "$WAIT" "$D/$c" || exit 1
  case $c in
    S0) rmdir_ns "$ns" ;;
    S1) rmdir_ns "$ns"; unload_p "$p" ;;
    S2) unload_p "$p"; rmdir_ns "$ns" ;;
  esac
  wait "$WPID"; f=$(awk '/^FREES/{print $2}' "$D/$c")
  echo "RESULT $c frees=$f $(verdict "$f")"
done
dmesg | grep -E 'refcount_t|BUG:|WARNING:' | head -5
rm -rf "$D"
