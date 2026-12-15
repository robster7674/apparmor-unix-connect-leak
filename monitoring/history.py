#!/usr/bin/env python3
"""Per-boot growth of unreclaimable kernel memory, from kernel-memory-hourly.csv (or a CSV export-history.py wrote).

  python3 history.py [kernel-memory-hourly.csv]

For each host and boot it prints the kernel, the window used (the first day after boot is skipped: boot-time caches
settle then), SUnreclaim at its start and end, the least-squares slope in MiB per day, and the same slope for the part of SUnreclaim outside slab caches where that series exists. Boots with
fewer than 24 hourly rows after their first day are listed without figures, as are rows without a kernel or boot time.
"""
import calendar
import csv
import sys
import time
from collections import OrderedDict

MIB = 2 ** 20


def ts(s):
    return calendar.timegm(time.strptime(s, "%Y-%m-%dT%H:%MZ"))


def slope(xs, ys):
    n = len(xs)
    mx, my = sum(xs) / n, sum(ys) / n
    return sum((x - mx) * (y - my) for x, y in zip(xs, ys)) / sum((x - mx) ** 2 for x in xs)


def main(path):
    rows = list(csv.DictReader(open(path, newline="")))
    boots = OrderedDict()
    for r in rows:
        if not r["kernel"] or not r["boot_time_utc"]:
            continue
        boots.setdefault((r["host"], r["kernel"], r["boot_time_utc"]), []).append(r)
    print("| host | kernel | booted | window | days | SUnreclaim MiB | MiB/day | outside caches MiB/day |")
    print("|---|---|---|---|---|---|---|---|")
    for (host, kernel, boot), rs in boots.items():
        rs = [r for r in rs if ts(r["time_utc"]) >= ts(boot) + 86400]
        if len(rs) < 24:
            print(f"| {host} | {kernel} | {boot} | (too few rows) | | | | |")
            continue
        t0 = ts(rs[0]["time_utc"])
        days = [(ts(r["time_utc"]) - t0) / 86400 for r in rs]
        su = [int(r["sunreclaim_bytes"]) / MIB for r in rs]
        out = [r for r in rs if r["outside_caches_bytes"]]
        oc = ""
        if len(out) >= 24:
            o0 = ts(out[0]["time_utc"])
            oc = f"{slope([(ts(r['time_utc']) - o0) / 86400 for r in out], [int(r['outside_caches_bytes']) / MIB for r in out]):.1f}"
        print(f"| {host} | {kernel} | {boot} | {rs[0]['time_utc'][:10]} to {rs[-1]['time_utc'][:10]} | {days[-1]:.1f} "
              f"| {su[0]:.0f} to {su[-1]:.0f} | {slope(days, su):.1f} | {oc} |")


if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else "kernel-memory-hourly.csv")
