#!/bin/bash
# Follow the wrap-up checklist on a clean machine, for one base (mainline at a pinned commit, or apparmor-next):
# clone, check both bugs are present, commit each patch with its draft changelog, format-patch, checkpatch, W=1 build,
# get_maintainer, git am and a send-email dry run. Then build three kernels (base, patch 1, patches 1+2) with lockdep,
# the AppArmor debug asserts and kmemleak, for the guest tests. A placeholder identity signs the test commits.
# Usage: drafts.sh mainline|apparmor-next <results dir>     (run as a normal user; the tree goes in $W)
set -euo pipefail
BASE=$1; OUT=$2; HERE=$(cd "$(dirname "$0")/.." && pwd); W=${W:-/mnt/k/linux}; P=$HOME/patches
MAINLINE=741be8d29b7ed4f9410ff8e70589e93b816f150a   # read on 2026-12-15
NEXT=6628e7d4c6b25c8d18f1345e3a20d21829aae7e4       # apparmor-next on 2026-12-15
mkdir -p "$OUT" "$P"
step() { echo; echo "##### $*"; }
git config --global user.name "Draft Tester"; git config --global user.email "draft-tester@example.org"

step "t4 clone"
git clone -q --filter=blob:none https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git "$W"
cd "$W"
git remote add apparmor https://git.kernel.org/pub/scm/linux/kernel/git/jj/linux-apparmor.git
git fetch -q apparmor apparmor-next
echo "master now: $(git rev-parse origin/master)  apparmor-next now: $(git rev-parse apparmor/apparmor-next) (expected $NEXT)"
case $BASE in mainline) B=$MAINLINE ;; apparmor-next) B=$(git rev-parse apparmor/apparmor-next) ;; esac
git switch -q -c apparmor-leaks "$B"; git log -1 --format='base: %H %cs %s'
make -s kernelversion

step "t4 both bugs present"
grep -n -B4 -A3 'rcu_assign_pointer(new_ctx->label' security/apparmor/lsm.c
echo "labelset lines in destroy_ns: $(grep -n -A22 '^static void destroy_ns' security/apparmor/policy_ns.c | grep -c labelset || true)"
git show -s --format='%h %s' 88fec3526e84 f3c0675bb9e0
FX=$(git log -1 --pretty='format:Fixes: %h ("%s")' 88fec3526e84); echo "$FX"
grep -Fxq "$FX" "$HERE/drafts/patch1-changelog.txt" && echo "CHECK fixes-line-matches OK" || echo "CHECK fixes-line-matches FAIL"

notes() { # patch file, notes file: insert the notes under the first --- line
  awk -v n="$2" '{print} /^---$/ && !d {while ((getline l < n) > 0) print l; print ""; d=1}' "$1" > "$1.n" && mv "$1.n" "$1"
}
RCPT=(--to='John Johansen <john.johansen@canonical.com>' --to='Georgia Garcia <georgia.garcia@canonical.com>'
  --cc='Paul Moore <paul@paul-moore.com>' --cc='James Morris <jmorris@namei.org>' --cc='Serge E. Hallyn <serge@hallyn.com>'
  --cc=apparmor@lists.ubuntu.com --cc=linux-security-module@vger.kernel.org --cc=linux-kernel@vger.kernel.org)
check() { # label, patch file, object
  local l=$1 f=$2 o=$3 rc
  step "$l checkpatch --strict -g HEAD"; rc=0; ./scripts/checkpatch.pl --strict -g HEAD || rc=$?; echo "CHECK $l-checkpatch-commit rc=$rc"
  step "$l checkpatch --strict on the file with notes"; rc=0; ./scripts/checkpatch.pl --strict "$f" || rc=$?; echo "CHECK $l-checkpatch-file rc=$rc"
  step "$l W=1 build of $o"; rm -f "$o"; make W=1 -j"$(nproc)" "$o" 2>&1 | tee "$OUT/$l-w1.log" | tail -5
  echo "CHECK $l-w1-warnings $(grep -c -E 'warning:|error:' "$OUT/$l-w1.log" || true)"
  step "$l get_maintainer"; ./scripts/get_maintainer.pl "$f" | tee "$OUT/$l-maintainers.txt"
  step "$l git am on a clean base"; git switch -q -c "am-$l" "$B"; git am -q "$f"; git log -1 --format='%an <%ae>%n%s%n%n%b'
  git diff --quiet "am-$l" "$4" && echo "CHECK $l-am-tree-identical OK" || echo "CHECK $l-am-tree-identical FAIL"
  git switch -q "$4"
  step "$l send-email dry run"
  # The runner's git comes from a PPA that git-email does not install against, so the dry run uses a clean Ubuntu 24.04
  # container with the distribution's git and git-email.
  docker run --rm -v "$P:$P:ro" -e GIT_AUTHOR_NAME="Draft Tester" -e GIT_AUTHOR_EMAIL=draft-tester@example.org \
    -e GIT_COMMITTER_NAME="Draft Tester" -e GIT_COMMITTER_EMAIL=draft-tester@example.org ubuntu:24.04 bash -c \
    'apt-get -qq update >/dev/null && DEBIAN_FRONTEND=noninteractive apt-get -qq install -y git-email >/dev/null 2>&1; git --version; exec git send-email "$@"' \
    _ --dry-run --confirm=never --suppress-cc=bodycc "${RCPT[@]}" "$f" 2>&1 | tee "$OUT/$l-dryrun.txt"
  echo "CHECK $l-stable-not-a-recipient $(grep -E '^(To|Cc):|RCPT|^\(mbox\)|Adding' "$OUT/$l-dryrun.txt" | grep -c 'stable@' || true) (want 0)"
  grep -m1 '^Subject:' "$OUT/$l-dryrun.txt"
  cp "$f" "$OUT/"
}

step "t6 config for the object builds"
make -s defconfig; ./scripts/config -e SECURITY -e SECURITY_NETWORK -e SECURITY_APPARMOR; make -s olddefconfig

step "t5 patch 1"
git apply "$HERE/fix.patch"; git diff --stat
git commit -q -a -s -F "$HERE/drafts/patch1-changelog.txt"; P1=$(git rev-parse HEAD)
git format-patch -q -1 -o "$P"; F1=$(ls "$P"/0001-apparmor-fix-label-refcount-leak-*.patch); notes "$F1" "$HERE/drafts/patch1-notes.txt"
check p1 "$F1" security/apparmor/lsm.o apparmor-leaks

step "t8 patch 2 (RFC)"
git switch -q -c apparmor-destroy-ns "$B"
curl -fsSLO https://raw.githubusercontent.com/robster7674/apparmor-unix-connect-leak/b319d5be12e713999ce572fdc79b04908ffc72af/fix-b.patch
git apply fix-b.patch && rm fix-b.patch; git diff --stat
git commit -q -a -s -F "$HERE/drafts/patch2-changelog.txt"; P2=$(git rev-parse HEAD)
git format-patch -q --rfc -1 -o "$P"; F2=$(ls "$P"/0001-apparmor-fix-namespace-leak-*.patch); notes "$F2" "$HERE/drafts/patch2-notes.txt"
check p2 "$F2" security/apparmor/policy_ns.o apparmor-destroy-ns

step "kernels: base, p1, p1+p2 (build-arch.sh's config plus lockdep)"
git switch -q --detach "$B"
make -s defconfig
./scripts/config -e SECURITY -e SECURITY_NETWORK -e SECURITYFS -e AUDIT \
   -e SECURITY_APPARMOR -e SECURITY_APPARMOR_DEBUG -e SECURITY_APPARMOR_DEBUG_ASSERTS -d DEFAULT_SECURITY_DAC -e DEFAULT_SECURITY_APPARMOR \
   --set-str LSM "landlock,lockdown,yama,apparmor,bpf" \
   -d DEBUG_INFO_NONE -e DEBUG_INFO_DWARF5 -d DEBUG_INFO_REDUCED -e DEBUG_INFO_BTF \
   -e BPF_SYSCALL -e BPF_JIT -e BPF_EVENTS -e KPROBES -e KPROBE_EVENTS -e FTRACE -e FUNCTION_TRACER \
   -e DYNAMIC_FTRACE -e PERF_EVENTS \
   -e UNIX -e EXT4_FS -e VIRTIO -e VIRTIO_PCI -e VIRTIO_MMIO -e VIRTIO_BLK -e VIRTIO_NET -e VIRTIO_CONSOLE \
   -e ISO9660_FS -e JOLIET -e DEBUG_KMEMLEAK -d DEBUG_KMEMLEAK_DEFAULT_OFF \
   -e PROVE_LOCKING -e DEBUG_ATOMIC_SLEEP -e IKCONFIG -e IKCONFIG_PROC \
   --set-str LOCALVERSION "-aaverify" -d LOCALVERSION_AUTO
make -s olddefconfig
for o in SECURITY_APPARMOR DEFAULT_SECURITY_APPARMOR DEBUG_INFO_BTF SECURITY_APPARMOR_DEBUG_ASSERTS PROVE_LOCKING LOCKDEP DEBUG_KMEMLEAK IKCONFIG_PROC; do
  grep -q "^CONFIG_$o=y" .config || { echo "config $o missing"; exit 1; }
done
cp .config "$OUT/config"
bld() { make -j"$(nproc)" bzImage > "$OUT/build-$1.log" 2>&1 || { tail -30 "$OUT/build-$1.log"; exit 1; }; cp arch/x86/boot/bzImage "$OUT/bzImage-$1"; echo "BUILD-OK $1 $(git log -1 --format=%h)"; }
bld base
git cherry-pick -n "$P1" && git -c core.hooksPath=/dev/null commit -q -m p1; bld p1
git cherry-pick -n "$P2" && git -c core.hooksPath=/dev/null commit -q -m p1p2; bld p1p2
