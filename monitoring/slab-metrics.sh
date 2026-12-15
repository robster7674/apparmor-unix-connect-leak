#!/usr/bin/env bash
# Splits the kernel's unreclaimable memory (SUnreclaim) for node_exporter's textfile collector (#4204, #3323).
#
# SUnreclaim counts two different things. One is the slab caches not marked reclaimable, which include the merged
# 104-byte cache that holds lsm_inode_cache (one LSM blob per in-memory inode) and btrfs_extent_map: both are freed when
# the kernel evicts inodes or shrinks extent maps under memory pressure, so that part follows the file cache (on
# 2026-11-24 an OOM on rob-dev took 242 MiB out of SUnreclaim in one minute). The other is what SUnreclaim holds outside
# any slab cache: large kmalloc/kvmalloc allocations (over 8 KiB), which is where AppArmor keeps each loaded policy's
# compressed raw data, the leak #3323 tracks. Only the second number says whether the leak grows. kvmalloc falls back to
# vmalloc when kmalloc can't get the pages, and vmalloc pages are not in SUnreclaim: on a fragmented host part of the
# leak can move into node_exporter's node_memory_VmallocUsed_bytes, which counts every vmalloc user (57 MB in all on
# rob-dev on 2026-11-26, an upper bound for that part), so this number can under-report the leak.
#
#   slab-metrics.sh [TEXTFILE_DIR]      default /var/lib/prometheus/node-exporter; run as root (/proc/slabinfo is 0400)
#
# SLAB_SYSFS, SLABINFO and MEMINFO point at /sys/kernel/slab, /proc/slabinfo and /proc/meminfo (the test's fixtures).
#
# Metrics (bytes, gauges):
#   dt_slab_unreclaimable_caches_bytes      sum of the slab caches whose reclaim_account is 0 (each counted once: the
#                                           aliases that slab merging leaves in /sys/kernel/slab are symlinks)
#   dt_sunreclaim_outside_caches_bytes      SUnreclaim minus that sum, floored at 0
#   dt_slab_lsm_inode_cache_bytes           the cache lsm_inode_cache resolves to (merged or not), absent without one
#   dt_slab_metrics_last_run_timestamp_seconds
set -euo pipefail

out_dir=${1:-/var/lib/prometheus/node-exporter}
slab_dir=${SLAB_SYSFS:-/sys/kernel/slab}
slabinfo=${SLABINFO:-/proc/slabinfo}
meminfo=${MEMINFO:-/proc/meminfo}
page_bytes=$(getconf PAGESIZE)
page_kb=$(( page_bytes / 1024 ))

sunreclaim_kb=$(awk '$1 == "SUnreclaim:" { print $2 }' "$meminfo")
[[ "$sunreclaim_kb" =~ ^[0-9]+$ ]] || { echo "slab-metrics: no SUnreclaim line in $meminfo" >&2; exit 1; }

# Sizes come from one read of /proc/slabinfo. SLUB allocates a slab at the cache's preferred size (pagesperslab pages,
# objperslab objects) or, when it can't get that, at its minimum: the smallest power-of-two pages that hold one object of
# slab_size bytes. Those are the only two sizes, so num_slabs and num_objs (the slabs' total capacity) give how many of
# each there are, and the cache's pages exactly; num_slabs x pagesperslab counts a fallback slab at the full size, and
# num_objs alone misjudges it whenever the two sizes pack objects differently. Reading each cache's /sys `slabs` file makes
# the kernel count every slab on every CPU, which took 10 s of system time a run on rob-dev. /sys/kernel/slab only
# answers whether a cache is reclaimable and which merged cache a name is (the aliases are symlinks to it).
# One find lists every entry and where each alias points; the loop below starts no process per cache (a readlink each
# took 9 s of system time a run for ~420 caches).
declare -A real_of kb_of
while read -r kind entry target; do
    if [ "$kind" = L ]; then real_of[$entry]=${target##*/}; else real_of[$entry]=$entry; fi
done < <(find "$slab_dir" -mindepth 1 -maxdepth 1 \( -type l -printf 'L %f %l\n' \) -o \( -type d -printf 'D %f\n' \))

caches_kb=0
n=0
cache_pages() {  # num_slabs num_objs objs_per_slab pages_per_slab slab_size: sets $pages, preferred plus fallback slabs
    local s=$1 n=$2 big_o=$3 big_p=$4 size=$5 p=1 o fallback
    while [ $(( p * page_bytes )) -lt "$size" ]; do p=$(( p * 2 )); done
    o=$(( p * page_bytes / size ))
    fallback=0
    if [ "$big_o" -gt "$o" ]; then
        fallback=$(( (s * big_o - n) / (big_o - o) ))
        [ "$fallback" -ge 0 ] || fallback=0
        [ "$fallback" -le "$s" ] || fallback=$s
    fi
    pages=$(( (s - fallback) * big_p + fallback * p ))  # a variable, not echo: a $(...) per cache costs a fork
}

# name active_objs num_objs objsize objperslab pagesperslab : tunables limit batch shared : slabdata active_slabs num_slabs sharedavail
while read -r name _active num_objs _size objs_per_slab pages_per_slab _c1 _tun _lim _bat _shf _c2 _sd _act_slabs num_slabs _rest; do
    real=${real_of[$name]:-}
    [ -n "$real" ] && [ -f "$slab_dir/$real/reclaim_account" ] || continue
    [ -n "${kb_of[$real]+x}" ] && continue  # a merged cache listed under a second name
    [ "${objs_per_slab:-0}" -gt 0 ] || continue
    # Every SLUB cache has slab_size; one destroyed between the find and here has none and counts at its preferred size.
    { read -r slab_size <"$slab_dir/$real/slab_size"; } 2>/dev/null || slab_size=0
    if [ "${slab_size:-0}" -gt 0 ]; then
        cache_pages "$num_slabs" "$num_objs" "$objs_per_slab" "$pages_per_slab" "$slab_size"
        kb=$(( pages * page_kb ))
    else
        kb=$(( num_slabs * pages_per_slab * page_kb ))
    fi
    kb_of[$real]=$kb
    read -r reclaim <"$slab_dir/$real/reclaim_account"
    [ "$reclaim" = 1 ] && continue
    caches_kb=$(( caches_kb + kb ))
    n=$(( n + 1 ))
done < <(tail -n +3 "$slabinfo")
[ "$n" -gt 0 ] || { echo "slab-metrics: no slab caches in $slabinfo under $slab_dir" >&2; exit 1; }

outside_kb=$(( sunreclaim_kb - caches_kb ))
[ "$outside_kb" -ge 0 ] || outside_kb=0

lsm_kb=
lsm_real=${real_of[lsm_inode_cache]:-}
if [ -n "$lsm_real" ] && [ -n "${kb_of[$lsm_real]+x}" ]; then
    lsm_kb=${kb_of[$lsm_real]}
fi

tmp=$(mktemp "$out_dir/.dt_slab.XXXXXX")
trap 'rm -f "$tmp"' EXIT
{
    echo "# HELP dt_slab_unreclaimable_caches_bytes Slab caches not marked reclaimable (part of SUnreclaim)."
    echo "# TYPE dt_slab_unreclaimable_caches_bytes gauge"
    echo "dt_slab_unreclaimable_caches_bytes $(( caches_kb * 1024 ))"
    echo "# HELP dt_sunreclaim_outside_caches_bytes SUnreclaim held outside slab caches: large kmalloc (#3323); kvmalloc's vmalloc fallback is not in it."
    echo "# TYPE dt_sunreclaim_outside_caches_bytes gauge"
    echo "dt_sunreclaim_outside_caches_bytes $(( outside_kb * 1024 ))"
    if [ -n "$lsm_kb" ]; then
        echo "# HELP dt_slab_lsm_inode_cache_bytes The slab cache lsm_inode_cache resolves to; follows the inode cache."
        echo "# TYPE dt_slab_lsm_inode_cache_bytes gauge"
        echo "dt_slab_lsm_inode_cache_bytes $(( lsm_kb * 1024 ))"
    fi
    echo "# HELP dt_slab_metrics_last_run_timestamp_seconds When slab-metrics.sh last wrote this file."
    echo "# TYPE dt_slab_metrics_last_run_timestamp_seconds gauge"
    echo "dt_slab_metrics_last_run_timestamp_seconds $(date +%s)"
} >"$tmp"
chmod 644 "$tmp"
mv "$tmp" "$out_dir/dt_slab.prom"
trap - EXIT
