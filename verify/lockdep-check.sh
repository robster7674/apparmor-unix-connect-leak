#!/bin/bash
# Runs last in the guest: is lockdep built in, and is it still armed (debug_locks: 1 means no splat since boot)?
zcat /proc/config.gz 2>/dev/null | grep -E '^CONFIG_(PROVE_LOCKING|LOCKDEP|DEBUG_ATOMIC_SLEEP|SECURITY_APPARMOR_DEBUG_ASSERTS)=' \
  || echo "no /proc/config.gz"
grep -E 'debug_locks|lock-classes' /proc/lockdep_stats || echo "no /proc/lockdep_stats"
echo "RESULT LOCKDEP debug_locks=$(awk '/debug_locks:/{print $2}' /proc/lockdep_stats 2>/dev/null)"
