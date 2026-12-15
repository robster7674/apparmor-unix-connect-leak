# Watching the leak on a live host

The dashboard and data here are what showed the leak on the CI host where it was found. They show a trend; the
reproducers in the repository root show the cause.

![Kernel memory dashboard on the CI host, 2026-11-15 to 2026-12-15](dashboard-2026-12-15.webp)

The screenshot is of the dashboard in use, which also draws the busy-runner line that this copy leaves out (see below).

## Files

| File | What it is |
|---|---|
| `kernel-memory.json` | The Grafana dashboard, in Grafana's import format (Dashboards → New → Import; pick your Prometheus data source). Variables: Job, Host, and the watch line in GiB (default 3). |
| `slab-metrics.sh` | Splits SUnreclaim into slab caches and the rest for node_exporter's textfile collector. The comment at its top explains the split. Run as root, every 5 minutes. |
| `install-slab-metrics.sh` | Installs it as `/usr/local/sbin/dt-slab-metrics` with a systemd timer (every 5 minutes). |
| `kernel-memory-hourly.csv` | Hourly history of the CI host from 2026-10-15 and of the second host from 2026-10-27, to 2026-12-15, exported from their Prometheus. |
| `export-history.py` | The script that wrote that CSV; run it against your own Prometheus. |
| `history.py` | Reads the CSV and prints the growth per host and boot, the table below. |

The two shell scripts are copies of the ones that ran on the hosts: `slab-metrics.sh` is byte for byte the installed
file, and the installer's usage comment was rewritten for this directory. Their comments name issues and hosts in the
project's own tracker, which is not public. The dashboard is a portable copy of the one in use (same panels and
queries; its alert lines are one variable here). The original also drew a busy-runner line; it counted only two
runner services, not the Incus sandboxes that leak, so this copy leaves it out.

## Setting it up

1. node_exporter with the meminfo, uname and boot time collectors (on by default) and a textfile directory
   (`--collector.textfile.directory`, `/var/lib/prometheus/node-exporter` in Ubuntu's `prometheus-node-exporter`).
2. `sudo ./install-slab-metrics.sh` from this directory (set `TEXTFILE_DIR` if your textfile directory differs; without
   one it installs nothing). `slab-metrics.sh` needs `/sys/kernel/slab`, which SLUB kernels have.
3. Import `kernel-memory.json` and pick the job and host. It was checked by importing it into Grafana 13.2.3 and
   running every panel's query against the CI host's Prometheus.

The series are `node_memory_SUnreclaim_bytes`, `node_memory_SReclaimable_bytes`, `node_memory_Slab_bytes`,
`node_memory_MemTotal_bytes`, `node_memory_MemAvailable_bytes`, `node_boot_time_seconds`, `node_uname_info`, and
from `slab-metrics.sh` `dt_slab_unreclaimable_caches_bytes`, `dt_sunreclaim_outside_caches_bytes` and
`dt_slab_lsm_inode_cache_bytes`.

## Reading it

- **SUnreclaim** counts unreclaimable slab caches and large kmalloc allocations (over 8 KiB) alike. The AppArmor leak
  lives mostly in the second part: each leaked profile keeps its raw policy data and DFA tables, which are large
  allocations. `dt_sunreclaim_outside_caches_bytes` is that part on its own.
- **A drop is not a fix.** Under memory pressure the kernel evicts inodes, and the per-inode LSM blobs
  (`lsm_inode_cache`, an unreclaimable cache) go with them, so SUnreclaim falls together with SReclaimable. Only a
  reboot gives the leaked part back.
- **Growth per day** has one bar a day; steady positive bars on a host that runs jobs are the leak.

## The data

`python3 history.py` on the CSV gives (slope by least squares over each boot, first day after boot skipped; the output does not
depend on the reader's timezone):

| host | kernel | booted | window | days | SUnreclaim MiB | MiB/day | outside caches MiB/day |
|---|---|---|---|---|---|---|---|
| ci-host | 6.8.0-147-generic | 2026-10-13T17:54Z | 2026-10-15 to 2026-10-18 | 3.2 | 507 to 1236 | 219.7 |  |
| ci-host | 6.8.0-147-generic | 2026-10-18T13:49Z | 2026-10-22 to 2026-11-03 | 12.3 | 1448 to 12073 | 803.0 |  |
| ci-host | 6.8.0-147-generic | 2026-11-03T18:53Z | 2026-11-04 to 2026-11-08 | 4.0 | 1634 to 1723 | 28.6 |  |
| ci-host | 7.0.0-42-generic | 2026-11-08T18:55Z | 2026-11-09 to 2026-12-15 | 35.5 | 653 to 1972 | 31.2 | 15.5 |
| second-host | 6.8.0-147-generic | 2026-10-27T09:46Z | 2026-10-28 to 2026-11-09 | 11.8 | 104 to 129 | 2.8 |  |
| second-host | 7.0.0-42-generic | 2026-11-09T06:20Z | (too few rows) | | | | |
| second-host | 7.0.0-42-generic | 2026-11-10T02:27Z | 2026-11-11 to 2026-11-20 | 9.8 | 123 to 167 | 3.3 |  |
| second-host | 7.0.0-43-generic | 2026-11-20T23:01Z | 2026-11-22 to 2026-11-27 | 5.3 | 146 to 144 | 1.8 |  |
| second-host | 7.0.0-44-generic | 2026-11-27T08:35Z | 2026-11-28 to 2026-12-11 | 13.0 | 126 to 142 | 1.6 | -0.0 |
| second-host | 7.0.0-44-generic | 2026-12-11T08:27Z | 2026-12-12 to 2026-12-15 | 3.0 | 119 to 119 | 0.2 | -0.0 |

- **ci-host** (24 GB, Ubuntu 24.04) runs CI jobs, each in its own Incus container with its own AppArmor namespace and
  profile. **second-host** runs Ubuntu 6.8 and 7.0 kernels too, and no CI jobs.
- **6.8.0-147, until 2026-11-03:** about 800 MiB a day, 11.8 GiB after 16 days, when CI jobs were OOM-killed. Traced
  on 2026-11-04: 99% of the large allocations still unfreed at the end of a 30-minute window were AppArmor policy
  unpacking (`compute_fperms`, `compress_zstd` for the raw data, `aa_compat_map_policy`, `aa_dfa_unpack`), and
  `/sys/kernel/security/apparmor/policy/raw_data` held the policy of 226 containers that no longer existed.
- **From 2026-11-04** the CI sandbox worked around it: four profiles inside the container image disabled, and the host
  profile removed before each container is deleted. The rate fell to 29 MiB a day.
- **7.0.0-42, from 2026-11-08:** 31 MiB a day with the same workaround, still growing. The part outside slab caches
  (measured from 2026-11-27) went from 677 to 984 MiB and never fell: its largest hourly drop is 0.3 MiB. Growth
  followed the jobs and stopped overnight. This is what the leaks in this repository add up to with the workaround
  in place: the controlled per-job figures are in the main
  README ("Per-job cost").
- **The fall on 2026-11-24** (1638 to 1410 MiB) came with SReclaimable falling from 5.0 to 1.5 GiB. At minute
  resolution it is one minute, 18:58 to 18:59 UTC, in which the page cache fell from 5.0 to 1.3 GiB and the kernel's
  OOM-kill counter (`node_vmstat_oom_kill`, not in the CSV) went from 0 to 1: memory pressure that evicted inodes,
  not a fix. It shows in the screenshot.
- **second-host** grew 0 to 3 MiB a day on every kernel.

SUnreclaim also holds other per-container kernel state (dying memory cgroups, for example), so these rates are an upper
bound for what AppArmor keeps. Gaps: ci-host has no rows from 2026-10-18T14:00Z to 2026-10-22T10:00Z (the monitoring
moved); both hosts miss 2026-12-09T10:00Z, and second-host misses seven single hours between 2026-10-30 and
2026-11-01.
