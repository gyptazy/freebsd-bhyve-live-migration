#!/bin/sh
#
# Narrated live migration demo with debug output.
#
#   tools/demo.sh [options...]       (run on your workstation)
#
# Finds the host the guest runs on, migrates it to the other host and shows
# what happens along the way:
#
#   - preflight checks on both hosts (vmm.ko, shared storage, bridge)
#   - the guest's current state and its memory dirty rate, measured with
#     the new VM_GET_DIRTY_BITMAP ioctl
#   - the destination bhyve waiting for the incoming migration
#   - LIVE, with timestamps:  [src] / [dst] bhyve migration log
#                             [guest] memtest heartbeat from the console
#                             [ping@host] where the guest answers ping
#   - verification afterwards
#
# Options (any other arguments are passed to bhyvectl, for example
# --migrate-warm or --migrate-downtime=50):
#   -w fast|slow|idle   change the guest workload first:
#                       fast  rewrite 128 MB continuously (~1.8 GB/s dirty)
#                       slow  rewrite 128 MB once every 8 seconds
#                       idle  no memtest dirtying (heartbeat only)
#
# Environment: HOST_A, HOST_B (ssh targets), ADDR_A, ADDR_B (migration
# addresses), VM, GUEST_IP.

HOST_A=${HOST_A:-root@10.10.10.198}
HOST_B=${HOST_B:-root@10.10.10.197}
ADDR_A=${ADDR_A:-10.10.10.198}
ADDR_B=${ADDR_B:-10.10.10.197}
VM=${VM:-guest1}
GUEST_IP=${GUEST_IP:-10.77.0.10}
STREAM_SECS=${STREAM_SECS:-90}
TOOLS=$(cd "$(dirname "$0")" && pwd)

WORKLOAD=
while getopts w: opt; do
	case $opt in
	w) WORKLOAD=$OPTARG ;;
	*) sed -n '3,30p' "$0"; exit 1 ;;
	esac
done
shift $((OPTIND - 1))
MIGRATE_OPTS="$*"

if [ -t 1 ]; then
	B=$(printf '\033[1m'); D=$(printf '\033[2m'); R=$(printf '\033[0m')
	C1=$(printf '\033[36m'); C2=$(printf '\033[35m'); C3=$(printf '\033[33m')
	OKC=$(printf '\033[32m'); BAD=$(printf '\033[31m')
fi

STEP=0
step() {
	STEP=$((STEP + 1))
	printf '\n%s== Step %d: %s ==%s\n' "$B" $STEP "$1" "$R"
	shift
	for l in "$@"; do printf '%s   %s%s\n' "$D" "$l" "$R"; done
}
info() { printf '   %s\n' "$*"; }
ok()   { printf '   %s[OK]%s %s\n' "$OKC" "$R" "$*"; }
fail() { printf '   %s[FAIL]%s %s\n' "$BAD" "$R" "$*"; FAILED=1; }
die()  { fail "$*"; exit 1; }

# Run a command on a host and show it first.
r() {
	h=$1; shift
	printf '   %s$ ssh %s %s%s\n' "$D" "${h#root@}" "$*" "$R" >&2
	ssh -o ConnectTimeout=10 "$h" "$@"
}
q() { ssh -o ConnectTimeout=10 "$@"; }	# quiet variant

# Prefix every line with a millisecond timestamp and a label.
stamp() {
	LABEL="$1" perl -MPOSIX=strftime -MTime::HiRes=time -ne '
	    BEGIN { $| = 1 }
	    s/\r//g;
	    $t = time;
	    # Heartbeats: at most one every 2 seconds, gaps/errors always.
	    if ($ENV{THROTTLE} && !/GAP|MISMATCH/) {
	        next if $t - $last < 2;
	        $last = $t;
	    }
	    printf("%s.%03d %s %s", strftime("%H:%M:%S", localtime($t)),
	        ($t - int($t)) * 1000, $ENV{LABEL}, $_);'
}

# ---------------------------------------------------------------------------
step "Preflight checks on both hosts" \
    "Both hosts need the patched vmm.ko, the same guest disk (shared NFS)" \
    "and the bridge the guest's virtio-net tap is attached to."

for h in $HOST_A $HOST_B; do
	# Loads vmm/nmdm/if_bridge/if_tap and creates bridge0/tap0 if needed.
	q $h "/root/vm.sh setup" >/dev/null 2>&1 || die "cannot reach $h"
	out=$(q $h "echo name=\$(hostname);
	    kldstat -q -m vmm && echo vmm=1;
	    nm /boot/kernel/vmm.ko | grep -q vm_get_dirty_bitmap && echo dirty=1;
	    bhyve -h 2>&1 | grep -q -- '-R:' && echo recv=1;
	    test -f /nfs/vms/$VM.img && echo disk=1;
	    ifconfig bridge0 2>/dev/null | grep -q 'inet 10.77.0.1 ' && echo br=1")
	has() { echo "$out" | grep -q "^$1=1"; }
	info "${B}$(echo "$out" | sed -n 's/^name=//p')${R} (${h#root@})"
	has vmm && ok "vmm.ko loaded" || fail "vmm.ko not loaded"
	has dirty && ok "vmm.ko has dirty page tracking (VM_GET_DIRTY_BITMAP)" ||
	    fail "vmm.ko without dirty page tracking (unpatched?)"
	has recv && ok "bhyve supports -R (receive a migration)" ||
	    fail "bhyve without migration support"
	has disk && ok "shared disk /nfs/vms/$VM.img visible" ||
	    fail "shared disk /nfs/vms/$VM.img missing"
	has br && ok "bridge0 with 10.77.0.1 up" || fail "bridge0 not configured"
done
[ -n "$FAILED" ] && die "preflight failed"

# ---------------------------------------------------------------------------
step "Locate the guest" \
    "Whichever host runs 'bhyve: $VM' is the source, the other one the" \
    "destination."

if q $HOST_A "ps ax | grep -q '[b]hyve: $VM'"; then
	SRC=$HOST_A; DST=$HOST_B; DSTADDR=$ADDR_B
elif q $HOST_B "ps ax | grep -q '[b]hyve: $VM'"; then
	SRC=$HOST_B; DST=$HOST_A; DSTADDR=$ADDR_A
else
	info "guest is not running anywhere, booting it on ${HOST_A#root@}"
	r $HOST_A "/root/vm.sh start" </dev/null >/dev/null 2>&1
	SRC=$HOST_A; DST=$HOST_B; DSTADDR=$ADDR_B
	printf '   waiting for the memtest heartbeat'
	for i in $(seq 1 40); do
		q $SRC "grep -aq 'memtest:.*gen' /var/log/bhyve-$VM.console" &&
		    break
		printf '.'; sleep 3
	done
	echo
fi
SRCN=$(q $SRC hostname); DSTN=$(q $DST hostname)
ok "guest $VM runs on ${B}$SRCN${R}, will migrate to ${B}$DSTN${R} ($DSTADDR)"
r $SRC "ps -o pid,etime,rss,command -p \$(pgrep -f 'bhyve: $VM')" | sed 's/^/   /'

if [ -n "$WORKLOAD" ]; then
	case $WORKLOAD in
	fast) args="-m 128 -s 50000" ;;
	slow) args="-m 128 -s 0 -p 8" ;;
	idle) args="-m 1 -s 1000000" ;;
	*) die "unknown workload $WORKLOAD" ;;
	esac
	info "switching guest workload to '$WORKLOAD' (memtest $args)"
	q $SRC "WAIT=1 /root/vm.sh exec 'pkill memtest'" >/dev/null
	q $SRC "WAIT=4 /root/vm.sh exec 'daemon -f /usr/local/bin/memtest $args -o /dev/console'" >/dev/null
fi

# ---------------------------------------------------------------------------
step "Guest state before the migration" \
    "memtest in the guest rewrites a buffer and verifies every page against" \
    "the previous pass; a page lost by the migration shows up as MISMATCH."

info "last heartbeat on the guest console:"
q $SRC "tr -d '\r' < /var/log/bhyve-$VM.console | grep -a 'memtest:' | tail -2" |
    sed 's/^/     /'
q $SRC "ping -q -c 2 -t 3 $GUEST_IP" | grep -q " 2 packets received" &&
    ok "guest $GUEST_IP answers ping on $SRCN" ||
    fail "guest does not answer ping on $SRCN"
BEFORE_GEN=$(q $SRC "tr -d '\r' < /var/log/bhyve-$VM.console | grep -a 'memtest:.*gen' | tail -1" |
    sed -n 's/.* gen \([0-9]*\).*/\1/p')

# ---------------------------------------------------------------------------
step "Measure the guest's dirty page rate (kernel dirty log)" \
    "dirtytest calls VM_GET_DIRTY_BITMAP once per second.  Round 0 lists" \
    "every page with content; later rounds only pages written since." \
    "This is what the migration uses to find pages to resend."

q $SRC "test -x /root/dirtytest" || {
	info "building dirtytest on $SRCN"
	scp -q "$TOOLS/dirtytest.c" $SRC:/root/ &&
	    q $SRC "cc -O2 -o /root/dirtytest /root/dirtytest.c -lvmmapi"
}
r $SRC "/root/dirtytest -r 4 -i 1000 $VM" | sed 's/^/     /'

# ---------------------------------------------------------------------------
step "Start the destination bhyve in receive mode" \
    "Same configuration as the source plus '-R 0.0.0.0:24983'.  It creates" \
    "the VM and its devices and then waits; the guest does not boot."

r $DST ": > /var/log/bhyve-$VM.log; /root/vm.sh receive" </dev/null >/dev/null 2>&1
sleep 1
r $DST "sockstat -4l | grep 24983" | sed 's/^/     /'
r $DST "ps -o pid,command -p \$(pgrep -f 'bhyve.*-R')" | sed 's/^/     /' |
    cut -c1-150

# ---------------------------------------------------------------------------
step "Live migration ${SRCN} -> ${DSTN}" \
    "Live streams (timestamps from this workstation):" \
    "  ${C1}[src]${R}${D}   bhyve migration log on $SRCN" \
    "  ${C2}[dst]${R}${D}   bhyve migration log on $DSTN" \
    "  ${C3}[guest]${R}${D} memtest heartbeat from the guest console (every 2s)" \
    "  [ping@host] guest reachability as seen from each host's bridge"

# Every stream's ssh carries this marker so it can be stopped precisely.
TAG=": demo-stream-$$"
q $SRC "$TAG; timeout $STREAM_SECS tail -n 0 -F /var/log/bhyve-$VM.log 2>/dev/null |
    grep --line-buffered migration" | stamp "${C1}[src]${R}" &
q $DST "$TAG; timeout $STREAM_SECS tail -n 0 -F /var/log/bhyve-$VM.log 2>/dev/null |
    grep --line-buffered migration" | stamp "${C2}[dst]${R}" &
for h in $SRC $DST; do
	n=$(q $h hostname)
	q $h "$TAG; timeout $STREAM_SECS tail -n 0 -F /var/log/bhyve-$VM.console 2>/dev/null |
	    grep --line-buffered -a -E 'memtest:|MISMATCH'" |
	    THROTTLE=1 stamp "${C3}[guest@$n]${R}" &
	q $h "$TAG; timeout $STREAM_SECS sh -c 'prev=; while :; do
	    if ping -c 1 -W 200 $GUEST_IP >/dev/null 2>&1; then s=reachable;
	    else s=unreachable; fi;
	    [ \"\$s\" != \"\$prev\" ] && echo \"guest \$s\"; prev=\$s;
	    sleep 0.1; done'" | stamp "[ping@$n]" &
done
sleep 2

printf '\n   %s$ ssh %s bhyvectl --vm=%s --migrate=%s %s%s\n\n' "$B" "$SRCN" \
    "$VM" "$DSTADDR" "$MIGRATE_OPTS" "$R"
q $SRC "bhyvectl --vm=$VM --migrate=$DSTADDR $MIGRATE_OPTS" > /tmp/demo.$$ 2>&1
RC=$?
sleep 1
printf '\n   %sbhyvectl result (exit %d):%s\n' "$B" $RC "$R"
sed 's/^/     /' /tmp/demo.$$
rm -f /tmp/demo.$$

info ""
info "watching the guest on its new host for 12 seconds..."
sleep 12
# Stop the streams: kill their ssh clients, the local filters then exit on
# EOF and the remote side ends via timeout(1) at the latest.
pkill -f "demo-stream-$$" 2>/dev/null
wait 2>/dev/null

# ---------------------------------------------------------------------------
step "Verification" \
    "Source process gone, guest running and reachable on the destination," \
    "memtest still counting with 0 errors."

FAILED=
if [ $RC -eq 0 ]; then NEWH=$DST; NEWN=$DSTN; else NEWH=$SRC; NEWN=$SRCN; fi
[ $RC -eq 0 ] && ok "bhyvectl reported success" ||
    fail "migration failed, the guest should still run on $SRCN"
n=$(q $SRC "ps ax | grep -c '[b]hyve: $VM'")
[ $RC -ne 0 ] || { [ "$n" = 0 ] && ok "no bhyve for $VM left on $SRCN" ||
    fail "bhyve still running on $SRCN"; }
q $NEWH "ps ax | grep -q '[b]hyve: $VM'" && ok "bhyve for $VM running on $NEWN" ||
    fail "no bhyve for $VM on $NEWN"
q $NEWH "ping -q -c 3 -t 5 $GUEST_IP" | grep -q " 3 packets received" &&
    ok "guest answers ping on $NEWN" || fail "guest does not answer ping on $NEWN"
last=$(q $NEWH "tr -d '\r' < /var/log/bhyve-$VM.console | grep -a 'memtest:.*gen' | tail -1")
gen=$(echo "$last" | sed -n 's/.* gen \([0-9]*\).*/\1/p')
errs=$(echo "$last" | sed -n 's/.* errors \([0-9]*\).*/\1/p')
mism=$(q $NEWH "grep -a -c MISMATCH /var/log/bhyve-$VM.console")
info "guest: $last"
[ -n "$gen" ] && [ "$gen" -gt "${BEFORE_GEN:-0}" ] &&
    ok "memtest kept running (generation $BEFORE_GEN -> $gen, same process)" ||
    fail "no memtest progress"
[ "$errs" = 0 ] && [ "$mism" = 0 ] && ok "memtest: 0 errors, no MISMATCH" ||
    fail "memtest reported errors ($errs, $mism mismatch lines)"
r $NEWH "/root/vm.sh exec uptime" 2>/dev/null | grep -a "load averages" |
    tail -1 | sed 's/^/     guest uptime:/'

echo
[ -z "$FAILED" ] && printf '%sDemo completed: %s now runs on %s.%s\n' "$OKC" \
    "$VM" "$NEWN" "$R" || printf '%sDemo found problems, see above.%s\n' \
    "$BAD" "$R"
[ -z "$FAILED" ]
