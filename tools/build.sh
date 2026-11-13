#!/bin/sh
# Build the bhyve stack with BHYVE_SNAPSHOT. Usage: build.sh [vmm] [lib] [bhyve] [ctl]
cd /usr/src || exit 1
# Userland builds use the installed headers: refresh the ones we patch.
for h in vmm.h vmm_dev.h vmm_snapshot.h; do
  cmp -s sys/amd64/include/$h /usr/include/machine/$h || install -m 444 sys/amd64/include/$h /usr/include/machine/$h
done
cmp -s lib/libvmmapi/vmmapi.h /usr/include/vmmapi.h || install -m 444 lib/libvmmapi/vmmapi.h /usr/include/vmmapi.h
what=${*:-vmm lib bhyve ctl}
for w in $what; do
  case $w in
    vmm) d=sys/modules/vmm;; lib) d=lib/libvmmapi;; bhyve) d=usr.sbin/bhyve;; ctl) d=usr.sbin/bhyvectl;;
  esac
  if make -C $d -j2 WITH_BHYVE_SNAPSHOT=yes > /tmp/b-$w.log 2>&1; then echo "$w OK"; else echo "$w FAILED"; grep -A3 "error:" /tmp/b-$w.log | head -40; exit 1; fi
done
