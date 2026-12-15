# AppArmor: every AF_UNIX stream `connect()` leaks a label reference

`apparmor_unix_stream_connect()` in `security/apparmor/lsm.c` overwrites the label that `apparmor_sk_alloc_security()`
already stored in the new server-side socket, without putting it. Every successful AF_UNIX stream connect therefore
leaks one reference to the connecting task's label. A label that is never released keeps its profiles and their policy
namespace allocated after the profile is removed or replaced.

This repository holds the one-line fix ([`fix.patch`](fix.patch)), the reproducer and test scripts, and the workflows
that run them on real kernels. Everything below can be re-run from here. It also documents three namespace leaks found
while tracing it, all in the section [The other leak](#the-other-leak-aa_get_newest_profile-exec-testsh): the
`aa_get_newest_profile()` leak (fixed upstream in 33ed50716251), **finding A** (apparmorfs dentries on 6.19 to 7.0.y,
patch [`fix-a-7.0.14.patch`](fix-a-7.0.14.patch)) and **finding B** (a label cycle in `destroy_ns()`, patch
[`fix-b.patch`](fix-b.patch)).

**Status:** on 2026-11-20 it was unfixed in mainline, `apparmor-next` and `apparmor-next-next`, with no other report
on lore.kernel.org or in the apparmor-kernel GitLab; mainline still leaks as of 2026-11-21 (see the results). The patch is going to the AppArmor list as an ordinary public patch.
This section is updated with the lore link once it is sent.

## Which kernels

| Kernel | Has the bug? |
|---|---|
| mainline, `apparmor-next` | yes |
| v7.3 stable, v6.18 longterm | yes (checked in the source of 7.3.5 and 6.18.64; built and run, see the [results](#results)) |
| v6.17 | yes by the source (first release with 88fec3526e84; not run) |
| v6.16 and older mainline | no (the commit is not in v6.16) |
| longterm 6.12, 6.6, 6.1, 5.15, 5.10 | no (no `apparmor_unix_stream_connect()` in the latest of each) |
| Ubuntu 7.0.0-42, 7.0.0-44 | yes (reproduced; 7.0.0-44 on fresh GCE VMs on 2026-12-04, see [below](#independent-repeat-on-fresh-gce-vms-2026-12-04)) |
| Ubuntu 6.8 (noble) | no (its out-of-tree af_unix code, SAUCE commit `938de00f4fc1`, leaves the label NULL at alloc and guards the connect hook; see [below](#why-ubuntu-68-is-not-affected)) |

## The bug

Since 88fec3526e84 ("apparmor: make sure unix socket labeling is correctly updated.", v6.17):

1. `unix_stream_connect()` allocates the server-side socket `newsk` with `unix_create1()`, which calls
   `security_sk_alloc()`. `apparmor_sk_alloc_security()` stores `aa_get_label(<current label>)` in `newsk`'s context.
   This holds for any task, the namespace's `unconfined` label included (read from the source, not tested separately).
2. `unix_stream_connect()` then calls `security_unix_stream_connect()`. `apparmor_unix_stream_connect()` does
   `rcu_assign_pointer(new_ctx->label, aa_get_label(peer_ctx->label))`. It never puts the label from step 1.

Before that commit nothing labeled the socket at alloc, and the hook asserted the label was still NULL with
`AA_BUG(new_ctx->label)` (from c05e705812d1, "apparmor: add fine grained af_unix mediation", also v6.17).
f3c0675bb9e0 ("apparmor: fix test error: WARNING in apparmor_unix_stream_connect") later removed that `AA_BUG()`
instead of putting the label, which left the reference.
The sibling hooks `apparmor_socket_post_create()`, `apparmor_socket_socketpair()` and `apparmor_sk_clone_security()` all
put the old label before overwriting it. Only the connect hook does not.

### Why Ubuntu 6.8 is not affected

Fine-grained af_unix mediation reached mainline only in v6.17. Ubuntu's 6.8 kernel (noble) carries the out-of-tree
version from John Johansen's tree as a SAUCE patch:
`938de00f4fc19da963a67bfca3526f493c6460e4` "UBUNTU: SAUCE: apparmor4.0.0 [47/90]: af_unix mediation"
(LP: #2028253, cherry-picked from gitlab.com/jjohansen/apparmor-kernel). In it, `security/apparmor/lsm.c` has no
`apparmor_sk_alloc_security()`, so the label starts NULL, and the connect hook assigns it only
`if (!new_ctx->label)` (line 1354 at tag `Ubuntu-6.8.0-151.151`, 521cce96c1d5). Nothing is overwritten, so nothing
leaks. The upstream version changed this in three v6.17 commits: c05e705812d1 has an `AA_BUG()` where the out-of-tree code has the guard,
88fec3526e84 added the reference at alloc, and f3c0675bb9e0 dropped the `AA_BUG()`. Checked 2026-11-28 in the noble
git tree (`git.launchpad.net/~ubuntu-kernel/ubuntu/+source/linux/+git/noble`).

## The fix

```c
	/* newsk doesn't go through post_create, but does go through
	 * security_sk_alloc()
	 */
+	aa_put_label(rcu_dereference_protected(new_ctx->label, true));
	rcu_assign_pointer(new_ctx->label,
```

The full patch with changelog is [`fix.patch`](fix.patch). It applies, with an offset, to v6.18.64 and v7.3.5.

## How it was found

A CI host running Ubuntu's 7.0 kernel (with Incus containers, each job in its own AppArmor namespace and profile) showed
steadily growing unreclaimable slab. Two AppArmor leaks were behind it:

1. `aa_get_newest_profile()` in a `labels_profile()` macro that evaluates its argument twice. Fixed upstream in
   33ed50716251 (in stable 6.18.63 and 7.3.4), not yet in Ubuntu 7.0.0-42 or -43.
2. This bug. It was found because the first one did not explain everything: the profile of a finished job was still
   never freed.

For the second leak a hardware watchpoint (bpftrace `watchpoint`) on one job's stacked label counted every refcount
write by call site, 568,224 of them. The container made 52 AF_UNIX stream connects; each one is an increment at
`apparmor_unix_stream_connect+226` with no matching put anywhere, and the label kept exactly 52 references for three
minutes after the container was gone. Every other object kind balanced within the window. In a survey of 13 such jobs,
none of the stacked labels was ever freed, each holding 51 or 52 references.

## On the original host

[`monitoring/`](monitoring/) has the Grafana dashboard that watched the CI host, the script behind its slab split, and
hourly data from that host (two months) and a second one without CI jobs (seven weeks), with a script that turns the data into the
growth table. On Ubuntu 6.8.0-147 the host gained about 800 MiB of unreclaimable kernel memory a day; with a workaround
in the CI sandbox and then Ubuntu 7.0.0-42 it still gains about 31 MiB a day, and the second host stays flat.

## The reproducer

[`guest-test.sh`](guest-test.sh) runs inside a guest that boots the kernel under test. A bpftrace
`fentry:aa_free_profile` probe, attached before each action, counts frees of the profile under test. All profiles are
in complain mode and the client runs under `aa-exec`.

| Test | What it does | Expected |
|---|---|---|
| T1 | Load a profile, make N AF_UNIX stream connects (N = 0, 1, 20) from a client confined by it, remove the profile. | Profile freed. N = 0 is the control. |
| T2 | `SO_PEERSEC` on both ends of a connection. | Server sees the client's label, client sees the peer's: the fix must not change labeling. |
| T3 | 2000 connects with 50 sockets held open across `apparmor_parser -r`, then close them and remove the profile. | 2 frees: the original and the replacement. |
| T4 | Kernel log, cleared at the start. | No `refcount_t`, KASAN, `BUG:`, `Oops` or `WARNING:` lines. |

Unpatched, N = 0 frees the profile, but N = 1 and N = 20 do not (the test waits 30 s) and T3 frees 1 of 2. A leak of one reference per
connect is why one connect is enough.

## Results

### Mainline 4405c18c95d2 (v7.4-rc3+, 2026-11-18), three architectures

Defconfig plus AppArmor as the default LSM, `SECURITY_APPARMOR_DEBUG_ASSERTS`, BTF and ftrace for bpftrace, and
kmemleak. KASAN was not enabled, so "clean" in T4 means no refcount, `BUG:` or `WARNING:` lines, not a KASAN pass. The same tree was built unpatched and with `fix.patch`. Guests: Ubuntu 24.04 cloud image release-20261017
(pinned by SHA256), booted with `-kernel` under QEMU TCG (no KVM). x86-b is an independent repeat on a fresh disk.

| | x86-a | x86-b | arm64 | riscv64 |
|---|---|---|---|---|
| **unpatched** T1 n=0 (control) | freed | freed | freed | freed |
| **unpatched** T1 n=1 / n=20 | **not freed** | **not freed** | **not freed** | **not freed** |
| **unpatched** T3 frees | **1 of 2** | **1 of 2** | **1 of 2** | **1 of 2** |
| **fix** T1 n=0 / 1 / 20 | freed | freed | freed | freed |
| **fix** T3 frees | 2 of 2 | 2 of 2 | 2 of 2 | 2 of 2 |
| T2 peer labels, unpatched = fix | yes | yes | yes | yes |
| T4 kernel log | clean | clean | clean | clean |

The riscv64 column is QEMU emulation on an x86 host. `riscv.yml` builds natively on a riscv64 runner, but RISC-V
runners available to me lack the hypervisor extension, so the guest still runs under TCG there: it exercises the same
emulated CPU, and the leak is architecture-independent refcount logic.

Ubuntu 7.0.0-42 (distribution kernel, bpftrace on the live host): n=1 and n=20 not freed, T3 1 of 2.

Patch checks: `checkpatch.pl` reports no code findings (it complains about the missing Signed-off-by and about
unknown commit ids in a shallow tree); `W=1` on `security/apparmor/lsm.o` is empty with and without the fix on all three
architectures. Peer labels read the same on both kernels: `SERVER_SAW=t1n20 (complain)`, `CLIENT_SAW=unconfined`.

### Latest longterm, stable and mainline (x86_64)

The newest longterm, newest stable and the head of mainline on 2026-11-21, built unpatched and with `fix.patch` by
[`x86.yml`](.github/workflows/x86.yml) (run [44920931145](https://github.com/robster7674/apparmor-unix-connect-leak/actions/runs/44920931145)).
Same config and test as above; the guest ran under KVM on a GitHub-hosted runner. Ubuntu 24.04 cloud image
release-20261017, as before.

| | longterm 6.18.64 | stable 7.3.5 | mainline head (7.4.0-rc3+) |
|---|---|---|---|
| commit | `fd7cfd39c885` | `988117cc1bb1` | `c44104f3642d` |
| **unpatched** T1 n=0 (control) | freed | freed | freed |
| **unpatched** T1 n=1 / n=20 | **not freed** | **not freed** | **not freed** |
| **unpatched** T3 frees | **1 of 2** | **1 of 2** | **1 of 2** |
| **fix** T1 n=0 / 1 / 20 | freed | freed | freed |
| **fix** T3 frees | 2 of 2 | 2 of 2 | 2 of 2 |
| T2 peer labels, unpatched = fix | yes | yes | yes |
| T4 kernel log, unpatched and fix | clean | clean | clean |

The longterm 6.18.64 kernel already contains 33ed50716251 (the `labels_profile()` fix mentioned above), so this leak is
independent of it. Full commit ids: `fd7cfd39c88596fec816639ad83cbf3e9d316372`,
`988117cc1bb17338c586a4e21ade88b5397eac33`, `c44104f3642da720164042623e4832836aefdd8e`. The unpatched mainline head
still leaks, three days after 4405c18c95d2.

### Independent repeat on fresh GCE VMs (2026-12-04)

Throwaway Ubuntu 24.04 VMs (`ubuntu-2404-noble-amd64-v20261130`, e2-standard-8 and e2-standard-2, europe-west1-b),
`guest-test.sh` at a51550b80944, run as root with the kernel log cleared. The self-built kernels use Ubuntu's
`config-7.0.0-44-generic` reduced with `localmodconfig`, BTF on, packaged with `bindeb-pkg`.

| kernel | T1 n=0 / 1 / 20 | T3 frees | T4 |
|---|---|---|---|
| Ubuntu `6.8.0-151-generic` (GA) | freed / freed / freed | 2 of 2 | clean |
| Ubuntu `7.0.0-44-generic` (HWE, newest in noble-updates), two VMs | freed / **not freed** / **not freed** | **1 of 2** | clean |
| Ubuntu 7.0.0-44 source, self-built | freed / **not freed** / **not freed** | **1 of 2** | clean |
| the same + 33ed50716251 (backported) | freed / **not freed** / **not freed** | **1 of 2** | clean |
| the same + 33ed50716251 + `fix.patch` | freed / freed / freed | 2 of 2 | clean |
| stable `v7.3.5` (988117cc1bb1) | freed / **not freed** / **not freed** | **1 of 2** | clean |
| stable `v7.3.5` + `fix.patch` | freed / freed / freed | 2 of 2 | clean |

## The other leak: `aa_get_newest_profile()` (`exec-test.sh`)

The first leak in [How it was found](#how-it-was-found) (fixed upstream in 33ed50716251) makes every
`aa_get_newest_profile()` call keep one profile reference. A task that enters a policy namespace looks up the
namespace's `unconfined` profile that way, so the namespace is never freed. [`exec-test.sh`](exec-test.sh) tests it
two ways, counting `aa_free_ns()` with bpftrace:

| Test | What it does | Fixed kernel | With the bug |
|---|---|---|---|
| E2 | `mkdir` a namespace under `/sys/kernel/security/apparmor/policy/namespaces`, run `aa-exec -p :ns:unconfined -- true` N times (0, 1, 5), `rmdir` it. Needs only bpftrace and `aa-exec`. | freed for every N | N = 0 freed, N >= 1 not |
| E1 | The same through Incus (6.0.0, from noble): launch a container (no init system, so no AF_UNIX connects), `incus exec` N times, delete it. | see below | see below |

Results on the same VMs and kernels as above (2026-12-04):

| kernel | E2 n=0 / 1 / 5 | E1 n=0 / 1 / 5 |
|---|---|---|
| Ubuntu `6.8.0-151-generic` | freed / **not freed** / **not freed** | not freed (all) |
| Ubuntu `7.0.0-44-generic` and the self-built 7.0.0-44, with or without `fix.patch` and 33ed50716251 | **not freed** (all; finding A, below) | not freed (all) |
| stable `v7.3.5`, with or without `fix.patch` | freed / freed / freed | not freed (all) |

On 7.0.0-44 E2 fails for another reason as well: even with `fix.patch` and 33ed50716251 the namespace stays allocated
there, because of finding A (below).

What this shows:

- **The `aa_get_newest_profile()` leak is in Ubuntu 6.8 and 7.0.0-44 and fixed in v7.3.5.** 6.8 shows the textbook
  pattern in E2. Ubuntu fixed it in `7.0.0-45.45~24.04.1` (changelog "apparmor: fix refcount leak in
  aa_get_newest_profile()"); 7.0.0-44, the newest in noble-updates on 2026-12-04, does not have it.
- **Finding A: on Ubuntu 7.0.0-44 no namespace removed with `rmdir` is ever freed**, not even with no exec at all. This is an
  upstream bug in 6.19 to 7.0.y, not an Ubuntu patch (finding A, root cause verified on GCE 2026-12-06). A hardware
  watchpoint on the namespace's `unconfined` label refcount shows it: on 6.8, `rmdir` drops 7 references, 5 of them
  from `aafs_evict()` as the namespace's apparmorfs files are unlinked, and the namespace is freed. On 7.0.0-44 and on
  unmodified v7.0.14 the 5 `aafs_evict()` puts never happen (7 -> 5), so 5 references stay. They belong to the five
  namespace files whose `i_private` is `&ns->unconfined->label.count`: `revision`, `.load`, `.replace`, `.remove` and
  `namespaces`. Backporting 33ed50716251 does not change this.
  - **Cause.** `aafs_create()` leaves every apparmorfs dentry with 2 references (`lookup_noperm()` gives one,
    `__aafs_setup_d_inode()` adds a `dget()`, nothing drops either). Commit 7bb1eb45e43c ("VFS: introduce
    start_removing_dentry()", v6.19-rc1) rewrote `aafs_remove()` so that it takes a third reference and drops two, so
    the counts go 2 -> 3 -> 2 and `d_delete()` sees 2. It then only unhashes the dentry and skips
    `dentry_unlink_inode()`; the inode is never `iput()` and `aafs_evict()` never runs. On 6.8 `d_delete()` sees 1.
    `aafs_remove()` is the same in 7.0.0-44 and v7.3.5; the difference is in `aafs_create()`.
  - **Fix.** Upstream 5c6c7ae93236 ("Apparmor: Use simple_start_creating() / simple_done_creating()", NeilBrown,
    v7.1-rc1): `simple_done_creating()` drops the lookup reference, so a created dentry holds 1. Its message calls it a
    cleanup and it has no `Fixes:` tag, so it was not backported to 6.19.y or 7.0.y. [`fix-a-7.0.14.patch`](fix-a-7.0.14.patch)
    is a backport to v7.0.14 (the first hunk applied by hand, because 7.0.14's `aafs_create()` has extra lines). It
    differs from upstream in one place: v7.0.14's `simple_done_creating()` has no `IS_ERR()` check (v7.3.5's goes through
    `end_dirop()`, which has one), so `aa_mk_null_file()` skips it when `simple_start_creating()` failed. The kernels in
    the table below ran the patch without that two-line guard; it only matters on the error path, which none of the tests
    reach. The patch with the guard applies with `git am` to `security/apparmor/apparmorfs.c` of v7.0.14; the version
    without it also applied to Ubuntu 7.0.0-44 unchanged, and the guarded one was not tried on the Ubuntu tree. Not sent
    to stable or Ubuntu.
  - **Affected:** v7.0 to v7.0.14 (newest tag; v7.0.14 run), Ubuntu HWE 7.0.0-44 and the stock GCE `7.0.0-1021-gcp`
    (both run), and, by source only (not built or run, and `fix-a-7.0.14.patch` was not tried on them), v6.19 to v6.19.14
    and Ubuntu 7.0.0-45 (`Ubuntu-hwe-7.0-7.0.0-45.45_24.04.2`; `aafs_create()` and `aafs_remove()` are unchanged). **Not affected:** 6.18 and older (6.8 run) and v7.1-rc1 and later (v7.3.5 run).
  - **Measured** on GCE, kernels built from Ubuntu's `config-7.0.0-44-generic` with localmodconfig and BTF, `exec-test.sh`
    E2 at fa734290f02f, watchpoint on the namespace's `unconfined` label count during `rmdir`:

    | kernel | E2 n=0 / 1 / 5 | watchpoint during rmdir | `aafs_evict` puts |
    |---|---|---|---|
    | `7.0.0-1021-gcp` (stock GCE image) | not freed (all) | 7 -> 5 | 0 |
    | stable `v7.0.14`, unmodified | not freed (all) | 7 -> 5 | 0 |
    | `v7.0.14` + `fix-a-7.0.14.patch` | **freed** / not freed / not freed | 7 -> 0, freed | 5 |
    | `v7.0.14` + `fix-a-7.0.14.patch` + 33ed50716251 | freed / freed / freed | 7 -> 0 | 5 |
    | Ubuntu `7.0.0-44` + `fix-a-7.0.14.patch` (2 runs) | **freed** / not freed / not freed | 7 -> 0 | 5 |

    With the fix, `aafs_evict()` is reached through `d_delete()` -> `dentry_unlink_inode()` -> `iput()` -> `evict()`, the
    same path as on 6.8. N >= 1 still fails with the fix alone: that is the `aa_get_newest_profile()` leak
    (33ed50716251, in neither v7.0.14 nor 7.0.0-44). With both fixes every case is freed. E2 n=0 already detects finding
    A, so it needs no test of its own.
  - **Profile replace leaks too.** Without the fix, every profile replace or removal also leaves its apparmorfs
    dentries and inodes behind. Load a profile, run 50 x `apparmor_parser -r` with a different rule each time, then `-R`
    (51 loads in all): `7.0.0-1021-gcp` unpatched, 0 `aafs_evict()` calls; Ubuntu 7.0.0-44 + `fix-a-7.0.14.patch`, 315.
    Profiles and proxies were freed on both kernels (50 or 51 of 51). The policy blob (`aa_loaddata`) was freed on
    neither, with the patch either: something else holds it. That was not investigated, and 6.8 and v7.3.5 were not measured.
- **Incus namespaces were not freed on any kernel tried.** Reading the refcount 30 s after the container is deleted
  ([`ns-refs.sh`](ns-refs.sh)) separates the causes:

  | kernel | refs after launch | after 5 execs | left after delete, 0 execs / 5 execs |
  |---|---|---|---|
  | Ubuntu `7.0.0-44-generic` | 9 | 14 | 7 / 12 |
  | Ubuntu 7.0.0-44 + 33ed50716251 + `fix.patch` | 8 | 8 | 6 / 6 |
  | stable `v7.3.5` | 8 | 8 | 1 / 1 |
  | `v7.3.5` + `fix.patch` + [`fix-b.patch`](fix-b.patch) (2026-12-06) | 8 | 8 | freed / freed |

  On 7.0.0-44 starting the container leaks one reference and every `incus exec` one more (the `aa_get_newest_profile()`
  leak: the lookup is `aa_fqlookupn_profile(":incus-<name>_<var-lib-incus>:")` at start and of `unconfined` at each
  exec). On v7.3.5 neither happens, but one reference stays. A watchpoint on the container's stacked label
  (`incus-<name>_</var/lib/incus>//&:incus-<name>_<var-lib-incus>:unconfined`) on v7.3.5 + `fix.patch` ends at one
  reference as well; restarting incusd does not release it.
- **Finding B: that last reference is a cycle in AppArmor, and Incus is not needed to hit it** (2026-12-06, v7.3.5). A stack
  `p//&:ns:unconfined` is a compound label in the child namespace's labelset; it holds the namespace's `unconfined`,
  and its own proxy holds a reference on it (`aa_alloc_proxy()`) until the label is replaced. `destroy_ns()` takes the
  namespace off its parent's list but never updates or destroys its labelset (only `aa_free_ns()` does), and later
  profile removals walk only namespaces still on the list. So nothing replaces the stack, the proxy keeps it, it keeps
  the namespace, and `aa_free_ns()` never runs. Incus removes the namespace before the instance profile; the other
  order leaks too. [`stack-test.sh`](stack-test.sh) shows it with `aa-exec` alone; [`fix-b.patch`](fix-b.patch) updates
  the namespace's stale labels in `destroy_ns()` (a running task keeps `p`, now stacked with the parent's
  `unconfined`). Mainline at d14d00a5 (2026-12-05) has the same `destroy_ns()`. Not sent upstream.

  | stack-test.sh case | v7.3.5 | v7.3.5 + `fix.patch` | + `fix-b.patch` |
  |---|---|---|---|
  | S0 `aa-exec -p :ns:unconfined`, rmdir (control) | FREED | FREED | FREED |
  | S1 load p, `aa-exec -p 'p//&:ns:unconfined'`, rmdir ns, remove p (Incus's order) | NOT_FREED | NOT_FREED | FREED |
  | S2 the same, remove p before the rmdir | NOT_FREED | NOT_FREED | FREED |

  Run in the defconfig QEMU guest of `build-arch.sh` under KVM, and S0-S2 again on the host with Ubuntu's config,
  where `ns-refs.sh` gave the last row of the table above. `guest-test.sh` T1-T4 give the same results with
  `fix-b.patch` as with `fix.patch` alone. A task inside the stack whose profile denies a read is still denied after
  the rmdir, with and without `fix-b.patch`.

Per-job cost, 100 synthetic CI jobs (launch, one exec making 50 AF_UNIX stream connects inside the container, four
more execs, delete; 10 warm-up jobs first; `drop_caches` and 15 s before each reading):

| kernel | VM | SUnreclaim per job | namespaces freed |
|---|---|---|---|
| Ubuntu `7.0.0-44-generic` | e2-standard-8 | 402 kB | 0 of 100 |
| Ubuntu 7.0.0-44 self-built | e2-standard-8 | 405 kB | 0 of 100 |
| the same + 33ed50716251 | e2-standard-8 | 403 kB | 0 of 100 |
| the same + 33ed50716251 + `fix.patch` | e2-standard-8 | 405 kB | 0 of 100 |
| Ubuntu `6.8.0-151-generic` | e2-standard-2 | 304 kB | 0 of 100 |
| stable `v7.3.5` | e2-standard-2 | 285 kB | 0 of 100 |
| stable `v7.3.5` + `fix.patch` | e2-standard-2 | 289 kB | 0 of 100 |

Neither fix changes the per-job growth measurably in this job, because the container's namespace (and what it holds)
is kept on every kernel for the other reasons above. SUnreclaim also counts slab pages that are only partly used and
other per-container kernel state (23 more dying memory cgroups after 100 jobs on 7.0.0-44), so the per-job figure is an
upper bound for what AppArmor keeps, not a measurement of it. The figures differ between the two VM sizes, so compare
rows only within one VM.

## Run it yourself

- **Actions:** `x86_64 kernel matrix` (`x86.yml`) resolves the newest longterm, stable and mainline head from
  kernel.org, builds each unpatched and fixed, runs T1 to T4 in a QEMU guest and uploads the logs and configs. Start it
  from the Actions tab (optionally with `only` = `longterm`, `stable` or `mainline`). `aa3833 riscv64 kernel test`
  (`riscv.yml`) does the same natively on a riscv64 runner, for one pinned commit.
- **By hand:** `SHA=<sha> build-arch.sh x86|arm64|riscv` builds the two kernels from a pinned commit (it applies
  `fix.patch` with `git am`); `vm.sh <arch> <name> prep` then `vm.sh <arch> <name> run <kernel> <label>` boots one in a
  guest and runs `guest-test.sh`. The scripts assume `/root` as the working directory and a Debian or Ubuntu host with
  QEMU. They are test scaffolding, not polished tools.
- **On a live host:** `KEEP_DMESG=1 bash guest-test.sh` as root runs the same tests without clearing the kernel log. It
  needs `bpftrace`, `apparmor_parser`, `aa-exec` and python3, and it loads and removes profiles named `t1n*` and `t3`.
- **The other leak:** `bash exec-test.sh` as root runs E2, and E1 when Incus is installed (it builds a minimal noble
  image with debootstrap the first time). `ns-refs.sh` prints the references an Incus namespace keeps, and
  `stack-test.sh` tests the namespace cycle with `aa-exec` and `apparmor_parser` only. None of the
  three is in the workflows yet (their defconfig guest kernels are not set up for Incus; `stack-test.sh` does run in
  them by hand).

## Side finding

`AA_BUG(!addr)` in `map_addr()` (`security/apparmor/af_inet.c:100`) fires on `read()` from INET sockets through
`aa_inet_msg_perm()` with a NULL `msg_name`; `map_sock_addr()` also passes NULL explicitly. It only exists with
`CONFIG_SECURITY_APPARMOR_DEBUG_ASSERTS`, which distribution kernels leave off, so it is harmless in practice. The test
counts these lines separately in T4.

## About this work

The bug was found, and the patch, its changelog and these scripts were written, with an AI coding assistant (Claude
Code) while tracing the slab growth. A human reviews the patch and sends it upstream; the assistant sends nothing and adds
no `Signed-off-by:`, following the kernel's `Documentation/process/coding-assistants.rst`. The
logs of every run are in the workflow artifacts.
