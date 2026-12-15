#!/usr/bin/env bash
# Installs the slab split metric (#4204) on a host whose node_exporter has a textfile directory: slab-metrics.sh as
# /usr/local/sbin/dt-slab-metrics and a timer that runs it every 5 minutes as root. Idempotent; re-run after the script
# changes. provision.sh runs it on prod at every deploy; on rob-dev run it by hand from a checkout:
#
#   sudo infra/scripts/install-slab-metrics.sh
#
# SBIN_DIR, UNIT_DIR, TEXTFILE_DIR and SYSTEMCTL say where things go and what runs systemctl (the test's temp dir and
# stand-in). Without the textfile directory it installs nothing and says so: nothing would scrape the file.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
sbin=${SBIN_DIR:-/usr/local/sbin}
units=${UNIT_DIR:-/etc/systemd/system}
textfile=${TEXTFILE_DIR:-/var/lib/prometheus/node-exporter}
systemctl=${SYSTEMCTL:-systemctl}

if [ ! -d "$textfile" ]; then
    echo "install-slab-metrics: no node_exporter textfile directory $textfile on this host, nothing installed" >&2
    exit 0
fi

changed=false
put() {  # path mode content: write only when it differs, so a deploy that changes nothing reloads nothing
    if [ "$(cat "$1" 2>/dev/null)" != "$3" ]; then
        printf '%s\n' "$3" >"$1.tmp"
        chmod "$2" "$1.tmp"
        mv "$1.tmp" "$1"
        changed=true
    fi
}

put "$sbin/dt-slab-metrics" 755 "$(cat "$here/slab-metrics.sh")"
put "$units/dt-slab-metrics.service" 644 "[Unit]
Description=Split SUnreclaim into slab caches and the rest for node_exporter (#4204)

[Service]
Type=oneshot
ExecStart=$sbin/dt-slab-metrics $textfile
Nice=10"
put "$units/dt-slab-metrics.timer" 644 "[Unit]
Description=Split SUnreclaim for node_exporter every 5 minutes (#4204)

[Timer]
OnBootSec=2min
OnUnitActiveSec=5min

[Install]
WantedBy=timers.target"

if [ "$changed" = true ]; then
    "$systemctl" daemon-reload
fi
"$systemctl" enable --now dt-slab-metrics.timer
echo "install-slab-metrics: dt-slab-metrics.timer enabled, writing $textfile/dt_slab.prom"
