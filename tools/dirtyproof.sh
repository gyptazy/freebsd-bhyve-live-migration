#!/bin/sh
#
# Check that the kernel dirty page log is complete, and that a lossy one is
# caught before it can corrupt a migrated guest.
#
#   tools/dirtyproof.sh [rounds]
#
# The guest is booted on HOST_A with a second disk: a swap-backed md(4)
# device with the same pseudo-random content on both hosts.  In the guest,
# memtest rewrites memory (CPU writes through the nested page tables), and a
# dd loop reads the raw disk.  bhyve's reads from the md device go through
# physio, which writes guest memory without setting any PTE dirty bit (the
# case the first version of the tracker missed).
#
#   1. dirtytest -v on the running guest: no proven misses
#   2. the same with the vmm_dirty_drop fail point losing 1% of the dirty
#      reports: dirtytest -v must detect the misses
#   3. live migration HOST_A -> HOST_B with --migrate-verify: succeeds, all
#      pages match, the guest runs on HOST_B
#   4. the same back to HOST_A with the fail point active on HOST_B: the
#      destination must refuse the corrupt memory, and the guest must keep
#      running on HOST_B with its pages unwired again
#   5. live migration HOST_B -> HOST_A with --migrate-verify: succeeds
#
# Environment: HOST_A, HOST_B (ssh targets), ADDR_A, ADDR_B (migration
# addresses), GUEST_IP, VM, KEY (migration key file: encrypted migrations).  Needs the patched stack on both hosts and
# /root/vm.sh, /root/dirtytest (tools/vm.sh, tools/dirtytest.c) on them.

HOST_A=${HOST_A:-root@10.10.10.198}
HOST_B=${HOST_B:-root@10.10.10.197}
ADDR_A=${ADDR_A:-10.10.10.198}
ADDR_B=${ADDR_B:-10.10.10.197}
GUEST_IP=${GUEST_IP:-10.77.0.10}
VM=${VM:-guest1}
ROUNDS=${1:-20}
MD=9
EXTRA="-s 4,virtio-blk,/dev/md$MD"
FP=debug.fail_point.vmm_dirty_drop
failed=0

say() { printf '\n=== %s\n' "$*"; }
pass() { echo "  PASS: $*"; }
fail() { echo "  FAIL: $*"; failed=$((failed + 1)); }

# The same pseudo-random content on every host.
setup_disk() {
	ssh $1 "mdconfig -l -u $MD >/dev/null 2>&1 ||
	    mdconfig -a -t swap -s 256m -u $MD &&
	    openssl enc -aes-128-ctr -pass pass:dirtyproof -nosalt -pbkdf2 \
	    </dev/zero 2>/dev/null |
	    dd of=/dev/md$MD bs=1m count=256 iflag=fullblock 2>/dev/null &&
	    sha256 -q /dev/md$MD"
}

md_reads() {
	ssh $1 "iostat -x -w 1 -c 2 md$MD | tail -1" | awk '{ print int($2) }'
}

running_on() {
	ssh $1 "ps ax | grep -c '[b]hyve: $VM'"
}

# migrate <src> <dst> <dstaddr> <expect: ok|refused>
migrate() {
	ssh $2 ": > /var/log/bhyve-$VM.log;
	    EXTRA='$EXTRA' KEY='$KEY' /root/vm.sh receive" \
	    </dev/null >/dev/null 2>&1
	sleep 1
	out=$(ssh $1 ": > /var/log/bhyve-$VM.log;
	    bhyvectl --vm=$VM --migrate=$3 --migrate-verify \
	    ${KEY:+--migrate-key=$KEY}")
	rc=$?
	echo "$out" | sed 's/^/  | /'
	sleep 5
	if [ $4 = ok ]; then
		[ $rc = 0 ] && echo "$out" | grep -q 'memory verified' &&
		    pass "migration succeeded, memory verified" ||
		    fail "migration did not succeed"
		[ "$(running_on $1)" = 0 ] && [ "$(running_on $2)" = 1 ] &&
		    pass "guest runs on ${2#root@} only" ||
		    fail "guest not running on ${2#root@} only"
		ssh $2 "ping -q -c 3 -t 5 $GUEST_IP" | grep -q ' 3 packets rec' &&
		    pass "guest answers ping" || fail "guest does not answer ping"
		[ "$(md_reads $2)" -gt 100 ] &&
		    pass "guest keeps reading its raw disk" ||
		    fail "guest raw disk reads stopped"
		mism=$(ssh $2 "grep -a -c MISMATCH /var/log/bhyve-$VM.console")
		[ "$mism" = 0 ] && pass "memtest: no mismatches" ||
		    fail "memtest reports $mism mismatches"
	else
		[ $rc != 0 ] && echo "$out" | grep -q 'verification failed' &&
		    pass "destination refused the corrupt memory" ||
		    fail "corrupt migration was not refused"
		[ "$(running_on $1)" = 1 ] &&
		    pass "guest still runs on ${1#root@}" ||
		    fail "guest no longer runs on ${1#root@}"
		ssh $1 "ping -q -c 3 -t 5 $GUEST_IP" | grep -q ' 3 packets rec' &&
		    pass "guest answers ping" || fail "guest does not answer ping"
		w=$(ssh $1 "sysctl -n hw.vmm.dirty.wired")
		[ "$w" = 0 ] && pass "dirty tracking stopped, pages unwired" ||
		    fail "$w pages still wired by dirty tracking"
		ssh $2 "/root/vm.sh stop" >/dev/null 2>&1
	fi
}

say "setup"
a=$(setup_disk $HOST_A) b=$(setup_disk $HOST_B)
[ -n "$a" ] && [ "$a" = "$b" ] && pass "md$MD identical on both hosts" ||
    { fail "md$MD differs between the hosts"; exit 1; }
for h in $HOST_A $HOST_B; do
	ssh $h "sysctl $FP=off; /root/vm.sh stop" >/dev/null 2>&1
done
ssh $HOST_A "EXTRA='$EXTRA' /root/vm.sh start"
for i in $(seq 1 30); do
	sleep 3
	ssh $HOST_A "grep -q 'login:' /var/log/bhyve-$VM.console" && break
done
ssh $HOST_A "/root/vm.sh exec 'daemon sh -c \"while :; do dd if=/dev/vtbd1 \
    of=/dev/null bs=64k; done\"'" >/dev/null
sleep 3
[ "$(md_reads $HOST_A)" -gt 100 ] && pass "guest reads its raw disk" ||
    { fail "guest workload did not start"; exit 1; }

say "1. dirty log under memtest and raw disk reads ($ROUNDS rounds)"
out=$(ssh $HOST_A "/root/dirtytest -v -r $ROUNDS -i 500 $VM")
rc=$?
echo "$out" | tail -3 | sed 's/^/  | /'
[ $rc = 0 ] && pass "no missed dirty pages" || fail "dirty pages were missed"

say "2. the checker catches a lossy dirty log (fail point: 1% dropped)"
out=$(ssh $HOST_A "sysctl $FP='1%return' >/dev/null;
    /root/dirtytest -v -r 6 -i 500 $VM; rc=\$?; sysctl $FP=off >/dev/null;
    exit \$rc")
rc=$?
echo "$out" | tail -2 | sed 's/^/  | /'
[ $rc = 1 ] && echo "$out" | grep -q 'MISS:' && pass "misses detected" ||
    fail "misses not detected"

say "3. live migration ${HOST_A#root@} -> ${HOST_B#root@}, verified"
migrate $HOST_A $HOST_B $ADDR_B ok

say "4. migration back with a lossy dirty log on ${HOST_B#root@}"
ssh $HOST_B "sysctl $FP='1%return'" >/dev/null
migrate $HOST_B $HOST_A $ADDR_A refused
ssh $HOST_B "sysctl $FP=off" >/dev/null

say "5. live migration ${HOST_B#root@} -> ${HOST_A#root@}, verified"
migrate $HOST_B $HOST_A $ADDR_A ok

echo
[ $failed = 0 ] && echo "=== all checks passed" ||
    echo "=== $failed checks FAILED"
exit $((failed != 0))
