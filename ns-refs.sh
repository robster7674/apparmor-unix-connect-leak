#!/bin/bash
# ns-refs.sh: refs left on an Incus container's AppArmor namespace (its unconfined label) 30 s after the container is
# deleted, for N = 0 and 5 execs. 0 means freed (the value is then read from freed memory: treat as "freed").
# Runs as root with bpftrace and Incus, using the image exec-test.sh builds (aa-exec-test). Prints one RESULT RC line per N.
uname -r
T=$(mktemp -d /tmp/aarefs.XXXX); trap 'rm -rf "$T"' EXIT
for n in 0 5; do
  C=aarc${n}x$$
  bpftrace -q -e 'BEGIN { printf("READY\n"); } fexit:__aa_find_or_create_ns { printf("NS 0x%llx %s\n", (uint64)retval, str(retval->base.name)); }' > "$T/ri.out" 2>&1 &
  P=$!; until grep -q READY "$T/ri.out"; do kill -0 $P 2>/dev/null || { cat "$T/ri.out"; exit 1; }; sleep 0.3; done
  timeout 120 incus launch -q aa-exec-test $C </dev/null || { echo "launch $C failed"; exit 1; }; sleep 3; kill $P; wait $P 2>/dev/null
  A=$(awk -v c="incus-${C}_" '/^NS/ && index($3, c) == 1 {print $2; exit}' "$T/ri.out")
  [ -n "$A" ] || { echo "no ns for $C"; cat "$T/ri.out"; exit 1; }
  rd() { bpftrace -q -e "BEGIN { \$n = (struct aa_ns *)$A; printf(\"%d\n\", \$n->unconfined->label.count.count.refcount.refs.counter); exit(); }" 2>&1 | grep -E '^-?[0-9]+$'; }
  a=$(rd)
  for _ in $(seq $n); do incus exec $C -- /bin/true </dev/null; done
  b=$(rd)
  bpftrace -q -e 'BEGIN { printf("READY\n"); } fentry:aa_free_ns { printf("FREED %s\n", str(args->ns->base.name)); } interval:s:30 { exit(); }' > "$T/rf.out" 2>&1 &
  P=$!; until grep -q READY "$T/rf.out"; do kill -0 $P 2>/dev/null || { cat "$T/rf.out"; exit 1; }; sleep 0.3; done
  incus delete -f $C </dev/null; wait $P
  f=$(grep -c "FREED incus-${C}_" "$T/rf.out")
  [ "$f" -ge 1 ] && c=freed || c=$(rd)
  echo "RESULT RC n=$n after_launch=$a after_execs=$b after_delete_30s=$c ns_freed=$f"
done
