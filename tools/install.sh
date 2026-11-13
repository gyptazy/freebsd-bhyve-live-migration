#!/bin/sh
# Install the built bhyve stack locally and stage a tarball for other hosts.
FILES="/boot/kernel/vmm.ko /usr/lib/libvmmapi.so.7 /usr/sbin/bhyve /usr/sbin/bhyvectl"
cd /usr/src
for f in $FILES; do [ -e $f ] && [ ! -e $f.stock ] && cp -p $f $f.stock; done
for d in sys/modules/vmm lib/libvmmapi usr.sbin/bhyve usr.sbin/bhyvectl; do
  make -C $d install WITH_BHYVE_SNAPSHOT=yes >/dev/null 2>&1 || { echo "install $d failed"; exit 1; }
done
install -m 555 /usr/obj/usr/src/amd64.amd64/sys/modules/vmm/vmm.ko /boot/kernel/vmm.ko; rm -f /boot/modules/vmm.ko; kldxref /boot/kernel /boot/modules
tar -C / -czf /root/bhyve-stack.tgz boot/kernel/vmm.ko usr/lib/libvmmapi.so.7 usr/sbin/bhyve usr/sbin/bhyvectl usr/include/machine/vmm_dev.h usr/include/vmmapi.h
for f in $FILES; do echo "$(sha256 -q $f | cut -c1-12) $f"; done
