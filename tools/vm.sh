#!/bin/sh
#
# Helper for the bhyve live migration test bed.
#
#   vm.sh setup                  load modules, create bridge0/tap0
#   vm.sh start                  bhyveload + bhyve (guest boots fresh)
#   vm.sh receive [port]         start bhyve waiting for an incoming migration
#   vm.sh migrate <host> [port]  live-migrate the running guest to <host>
#   vm.sh stop                   destroy the guest
#   vm.sh console                attach to the serial console (cu, ~. to exit)
#   vm.sh exec <command>         type a command on the guest console
#   vm.sh log                    show the captured console log
#
# EXTRA adds bhyve options, e.g. EXTRA="-s 4,virtio-blk,/dev/md9" for a
# second disk (used by tools/dirtyproof.sh).
#
# KEY is a migration key file (same content on both hosts, mode 600): with
# it, receive only accepts an encrypted migration, and migrate encrypts.
#
# All bhyve output goes to /var/log/bhyve-$VM.log, the guest console is
# captured to /var/log/bhyve-$VM.console.

VM=${VM:-guest1}
DISK=${DISK:-/nfs/vms/${VM}.img}
MEM=${MEM:-512M}
CPUS=${CPUS:-1}
PORT=${PORT:-24983}
NMDM=${NMDM:-/dev/nmdm0}
LOG=/var/log/bhyve-${VM}.log
CONLOG=/var/log/bhyve-${VM}.console
CONPID=/var/run/bhyve-${VM}.console.pid

devargs() {
	echo "-c ${CPUS} -m ${MEM} -H -A -P" \
	    "-s 0,hostbridge -s 1,lpc" \
	    "-s 2,virtio-blk,${DISK},direct" \
	    "-s 3,virtio-net,tap0,mac=58:9c:fc:00:77:10" \
	    "-l com1,${NMDM}A" ${EXTRA}
}

setup() {
	for m in vmm nmdm if_bridge if_tap; do
		kldstat -q -m $m || kldload $m
	done
	sysctl -q net.link.tap.up_on_open=1 >/dev/null
	ifconfig bridge0 >/dev/null 2>&1 || ifconfig bridge0 create
	ifconfig bridge0 inet 10.77.0.1/24 up
	ifconfig tap0 >/dev/null 2>&1 || ifconfig tap0 create
	ifconfig bridge0 addm tap0 2>/dev/null
	ifconfig tap0 up
}

stop_console() {
	[ -f ${CONPID} ] && kill $(cat ${CONPID}) 2>/dev/null
	rm -f ${CONPID}
}

capture_console() {
	# Keep a reader on the nmdm B side so the guest never blocks on
	# console output and we keep a log of it.
	stop_console
	( exec < ${NMDM}B > /dev/null 2>&1; stty raw -echo clocal;
	  exec cat >> ${CONLOG} ) < /dev/null > /dev/null 2>&1 &
	echo $! > ${CONPID}
}

case "$1" in
setup)
	setup
	;;
start)
	setup
	bhyvectl --destroy --vm=${VM} >/dev/null 2>&1
	: > ${CONLOG}
	# Open the A side first so nmdm exists, then capture the B side.
	bhyveload -m ${MEM} -d ${DISK} -c ${NMDM}A ${VM} >/dev/null &
	loader=$!
	sleep 0.5; capture_console; wait $loader
	daemon -o ${LOG} bhyve $(devargs) ${VM} </dev/null >/dev/null 2>&1
	;;
receive)
	setup
	bhyvectl --destroy --vm=${VM} >/dev/null 2>&1
	: > ${CONLOG}
	echo "=== receive $(date)" >> ${LOG}
	daemon -o ${LOG} bhyve $(devargs) ${KEY:+-o migration.key=${KEY}} \
	    -R 0.0.0.0:${2:-$PORT} ${VM} </dev/null >/dev/null 2>&1
	sleep 1; capture_console
	;;
migrate)
	[ -n "$2" ] || { echo "usage: $0 migrate <host> [port]"; exit 1; }
	shift
	bhyvectl --vm=${VM} --migrate=$1:${2:-$PORT} \
	    ${KEY:+--migrate-key=${KEY}} ${MIGRATE_OPTS}
	;;
stop)
	bhyvectl --vm=${VM} --force-poweroff >/dev/null 2>&1
	sleep 0.5
	bhyvectl --destroy --vm=${VM}
	stop_console
	;;
console)
	cu -l ${NMDM}B
	;;
exec)
	# Type a command on the guest serial console (logged in as root).
	shift
	printf '\003\r' > ${NMDM}B; sleep 0.5
	# Log in if the console sits at the login prompt.
	if tail -2 ${CONLOG} | grep -q 'login: *$'; then
		printf 'root\r' > ${NMDM}B; sleep 2
		# The login shell's resizewin(1) eats the next input.
		printf '\r' > ${NMDM}B; sleep 1
	fi
	printf '%s\r' "$*" > ${NMDM}B; sleep ${WAIT:-2}
	tail -${LINES:-10} ${CONLOG} | tr -d '\r'
	;;
log)
	tail -${2:-30} ${CONLOG}
	;;
*)
	sed -n '3,18p' $0
	exit 1
	;;
esac
