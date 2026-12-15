#!/bin/bash
# The two Launchpad test cases on stock Ubuntu kernels, in a fresh cloud-image guest booted from its own disk (KVM).
# Usage: distro.sh noble|resolute <results dir>   (as root; needs qemu-system-x86, cloud-image-utils)
# noble: newest 6.8 (linux-virtual), then linux-hwe-7.0's 7.0.0-44. resolute: newest 7.0 in resolute-updates.
set -euo pipefail
SER=$1; OUT=$2; HERE=$(cd "$(dirname "$0")/.." && pwd); V=/mnt/vm-$SER; mkdir -p "$V" "$OUT"
case $SER in
  noble)    R=https://cloud-images.ubuntu.com/releases/noble/release-20261017; F=ubuntu-24.04-server-cloudimg-amd64.img
            S=04e8f2461a16a44e78a370284471f29616cdd9baf1893df25807b71f985b6c94
            PHASES="linux-virtual linux-image-7.0.0-44-generic" ;;
  resolute) R=https://cloud-images.ubuntu.com/releases/resolute/release-20261212; F=ubuntu-26.04-server-cloudimg-amd64.img
            S=3deac6366b7ab3a2f0c60e96292362ec707ea245c8a5d3cbdff02f5afaa6f1c0
            PHASES="linux-virtual" ;;
esac
curl -sfL -o "$V/$F" "$R/$F"; (cd "$V" && echo "$S  $F" | sha256sum -c -)
qemu-img create -q -f qcow2 -F qcow2 -b "$V/$F" "$V/disk.qcow2" 20G
ssh-keygen -q -t ed25519 -N '' -f "$V/key"
cat > "$V/user-data" <<UD
#cloud-config
disable_root: false
users: [{name: root, ssh_authorized_keys: ["$(cat "$V/key.pub")"]}]
package_update: true
packages: [bpftrace, python3, apparmor-utils]
runcmd: [[touch, /root/cloud-init-done]]
UD
printf 'instance-id: %s-%s\nlocal-hostname: %s\n' "$SER" "$(date +%s)" "lp-$SER" > "$V/meta-data"
cloud-localds "$V/seed.img" "$V/user-data" "$V/meta-data"
SSH="ssh -q -i $V/key -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 root@127.0.0.1"
qemu-system-x86_64 -machine q35 -cpu host -accel kvm -smp 4 -m 6G \
  -drive file="$V/disk.qcow2",if=virtio,format=qcow2 -drive file="$V/seed.img",if=virtio,format=raw \
  -netdev user,id=n0,hostfwd=tcp:127.0.0.1:2222-:22 -device virtio-net-pci,netdev=n0 \
  -display none -serial file:"$V/console.log" -daemonize -pidfile "$V/qemu.pid"
waitssh() { for _ in $(seq 120); do $SSH true 2>/dev/null && return 0; sleep 5; done; echo "guest not reachable"; tail -40 "$V/console.log"; exit 1; }
waitssh; for _ in $(seq 180); do $SSH test -e /root/cloud-init-done && break; sleep 10; done
for t in guest-test.sh exec-test.sh; do $SSH "cat > /root/$t" < "$HERE/$t"; done
# The test case of lp-finding-a.txt, as written there, with the trace output kept in a file.
$SSH 'cat > /root/lp-a.sh' <<'LP'
bpftrace -e 'fentry:aa_free_ns { printf("freed %s\n", str(args->ns->base.name)); }' > /root/lp-a.out 2>&1 &
BP=$!
sleep 20
mkdir /sys/kernel/security/apparmor/policy/namespaces/lptest
rmdir /sys/kernel/security/apparmor/policy/namespaces/lptest
sleep 30
kill $BP; wait 2>/dev/null
cat /root/lp-a.out
echo "RESULT LP-A $(grep -c '^freed lptest' /root/lp-a.out) line(s) 'freed lptest'"
LP
for pkg in $PHASES; do
  echo "##### install $pkg"
  $SSH "apt-cache policy $pkg linux-image-7.0.0-45-generic | grep -E '^linux|Candidate'" || true
  $SSH "DEBIAN_FRONTEND=noninteractive apt-get install -y -q $pkg" > "$OUT/apt-$pkg.log" 2>&1 || { tail -20 "$OUT/apt-$pkg.log"; exit 1; }
  $SSH 'systemctl reboot' || true; sleep 20; waitssh
  K=$($SSH uname -r); L="$OUT/test-$SER-$K.txt"
  { $SSH 'uname -a; cat /proc/version_signature 2>/dev/null; cat /sys/kernel/security/lsm; echo; bpftrace --version'
    echo "== lp-finding-a test case";  $SSH 'bash /root/lp-a.sh' < /dev/null
    echo "== exec-test.sh";            $SSH 'bash /root/exec-test.sh' < /dev/null
    echo "== guest-test.sh";           $SSH 'bash /root/guest-test.sh' < /dev/null
  } 2>&1 | tee "$L"
done
$SSH poweroff || true; sleep 15; kill "$(cat "$V/qemu.pid")" 2>/dev/null || true
cp "$V/console.log" "$OUT/console-$SER.log"
