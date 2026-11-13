#!/bin/sh
#
# Guest-side disk workload for migration tests.
#
#   disktest.sh run      keep rewriting 64 files (fsync'd) and their sha256
#   disktest.sh stop     stop the writer
#   disktest.sh verify   check every file against its recorded checksum
#
# Run it during migrations, then verify; reboot the guest and verify again
# to check what actually reached the disk.

D=/var/tmp/dt

case "$1" in
run)
	mkdir -p $D
	rm -f $D/stop
	i=0
	while [ ! -f $D/stop ]; do
		f=$D/f.$((i % 64))
		dd if=/dev/random of=$f.tmp bs=64k count=4 conv=fsync \
		    2>/dev/null
		sha256 -q $f.tmp > $f.sum.tmp
		mv $f.tmp $f
		mv $f.sum.tmp $f.sum
		i=$((i + 1))
	done
	echo "disktest: writer stopped after $i files" > /dev/console
	;;
stop)
	touch $D/stop
	;;
verify)
	n=0
	bad=0
	for f in $D/f.*; do
		case $f in
		*.sum|*.tmp) continue ;;
		esac
		n=$((n + 1))
		if [ "$(sha256 -q $f)" != "$(cat $f.sum)" ]; then
			echo "disktest: BAD $f"
			bad=$((bad + 1))
		fi
	done
	echo "disktest: verified $n files, $bad bad"
	;;
*)
	echo "usage: $0 run|stop|verify"
	exit 1
	;;
esac
