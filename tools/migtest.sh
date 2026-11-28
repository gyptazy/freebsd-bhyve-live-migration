#!/bin/sh
#
# Ping-pong live migration test between two hosts.
#
#   tools/migtest.sh [iterations] [bhyvectl migrate options...]
#
# The guest must be running on HOST_A (tools/vm.sh start).  After every
# migration the destination is checked:
#   - the source bhyve process is gone
#   - the guest answers ping on the destination's bridge
#   - memtest inside the guest reported no MISMATCH and keeps running
#
# Environment: HOST_A, HOST_B (ssh targets), ADDR_A, ADDR_B (migration
# addresses), GUEST_IP, SETTLE (seconds to watch the guest after a migration),
# EXTRA (bhyve options the guest was started with, see tools/vm.sh), KEY
# (migration key file on both hosts: every migration is encrypted).

HOST_A=${HOST_A:-root@10.10.10.198}
HOST_B=${HOST_B:-root@10.10.10.197}
ADDR_A=${ADDR_A:-10.10.10.198}
ADDR_B=${ADDR_B:-10.10.10.197}
GUEST_IP=${GUEST_IP:-10.77.0.10}
VM=${VM:-guest1}
N=${1:-4}
[ $# -gt 0 ] && shift
OPTS="$* ${KEY:+--migrate-key=$KEY}"

src=$HOST_A; dst=$HOST_B; dstaddr=$ADDR_B
fail=0
for i in $(seq 1 $N); do
	echo "=== migration $i/$N: ${src#root@} -> ${dst#root@} $OPTS"
	ssh $dst ": > /var/log/bhyve-$VM.log;
	    EXTRA='$EXTRA' KEY='$KEY' /root/vm.sh receive" \
	    </dev/null >/dev/null 2>&1
	sleep 1
	# Count mismatches seen so far so only new ones are reported.
	before=$(ssh $src "grep -a -c MISMATCH /var/log/bhyve-$VM.console")
	ssh $src "bhyvectl --vm=$VM --migrate=$dstaddr $OPTS" | sed 's/^/  /'
	sleep ${SETTLE:-10}
	procs=$(ssh $src "ps ax | grep -c '[b]hyve: $VM'")
	ping=$(ssh $dst "ping -q -c 3 -t 5 $GUEST_IP" | grep -o '[0-9]* packets received')
	beats=$(ssh $dst "grep -a 'memtest:' /var/log/bhyve-$VM.console | tail -1" | tr -d '\r')
	mism=$(ssh $dst "grep -a -c MISMATCH /var/log/bhyve-$VM.console")
	echo "  source bhyve processes: $procs, ping: $ping"
	echo "  guest: $beats"
	if [ "$procs" != 0 ] || [ "$ping" != "3 packets received" ] ||
	    [ "$mism" != 0 ] || [ -z "$beats" ]; then
		echo "  FAILED (mismatches on destination: $mism, before: $before)"
		ssh $dst "grep -a MISMATCH /var/log/bhyve-$VM.console | head -5"
		fail=1
		break
	fi
	echo "  OK"
	t=$src; src=$dst; dst=$t
	[ "$dstaddr" = "$ADDR_B" ] && dstaddr=$ADDR_A || dstaddr=$ADDR_B
done
[ $fail = 0 ] && echo "=== all $N migrations passed"
exit $fail
