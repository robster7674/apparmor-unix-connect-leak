#!/usr/bin/env python3
"""Exports hourly kernel memory history from Prometheus to the CSV that history.py reads.

  python3 export-history.py --prom http://127.0.0.1:9090 --job node --host <instance>=<alias> [--host ...] \
      --start 2026-10-15 > kernel-memory-hourly.csv

kernel-memory-hourly.csv in this directory was written by this script on 2026-12-15 from the original hosts' Prometheus,
with the instances renamed ci-host and second-host. Rows without SUnreclaim, the kernel or the boot time are left out. Points are Prometheus's value at each full hour (a range query with
a one-hour step), not averages.
"""
import argparse
import calendar
import csv
import json
import sys
import time
import urllib.parse
import urllib.request

SERIES = {
    "sunreclaim_bytes": "node_memory_SUnreclaim_bytes",
    "sreclaimable_bytes": "node_memory_SReclaimable_bytes",
    "memavailable_bytes": "node_memory_MemAvailable_bytes",
    "unreclaimable_caches_bytes": "dt_slab_unreclaimable_caches_bytes",
    "outside_caches_bytes": "dt_sunreclaim_outside_caches_bytes",
    "lsm_inode_cache_bytes": "dt_slab_lsm_inode_cache_bytes",
}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--prom", required=True)
    ap.add_argument("--job", required=True)
    ap.add_argument("--host", action="append", required=True, help="instance=alias")
    ap.add_argument("--start", required=True, help="YYYY-MM-DD (UTC)")
    a = ap.parse_args()
    start = calendar.timegm(time.strptime(a.start, "%Y-%m-%d"))
    end = int(time.time()) // 3600 * 3600

    def q(expr):
        u = a.prom.rstrip("/") + "/api/v1/query_range?" + urllib.parse.urlencode(
            {"query": expr, "start": start, "end": end, "step": 3600})
        r = json.load(urllib.request.urlopen(u, timeout=120))
        if r["status"] != "success":
            sys.exit(f"export-history: {expr}: {r}")
        return r["data"]["result"]

    rows = {}
    for spec in a.host:
        inst, alias = spec.split("=", 1)
        sel = f'{{job="{a.job}",instance="{inst}"}}'
        for col, metric in SERIES.items():
            for s in q(metric + sel):
                for t, v in s["values"]:
                    rows.setdefault((alias, int(t)), {})[col] = int(float(v))
        for s in q("node_uname_info" + sel):
            for t, _ in s["values"]:
                rows.setdefault((alias, int(t)), {})["kernel"] = s["metric"]["release"]
        for s in q("node_boot_time_seconds" + sel):
            for t, v in s["values"]:
                rows.setdefault((alias, int(t)), {})["boot_time_utc"] = time.strftime("%Y-%m-%dT%H:%MZ", time.gmtime(float(v)))
    cols = ["time_utc", "host", "kernel", "boot_time_utc", *SERIES]
    w = csv.writer(sys.stdout, lineterminator="\n")
    w.writerow(cols)
    for alias, t in sorted(rows):
        r = rows[(alias, t)]
        if "sunreclaim_bytes" in r and "kernel" in r and "boot_time_utc" in r:
            w.writerow([time.strftime("%Y-%m-%dT%H:%MZ", time.gmtime(t)), alias] + [r.get(c, "") for c in cols[2:]])


if __name__ == "__main__":
    main()
