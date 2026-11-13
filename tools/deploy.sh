#!/bin/sh
#
# Install the bhyve stack built on the build host and copy it to the other
# hosts, relaying through this machine (the hosts do not trust each other).
#
#   tools/deploy.sh [--reload]
#
# --reload also reloads vmm.ko on every host; all VMs must be stopped.

BUILD=${BUILD:-root@10.10.10.198}
PEERS=${PEERS:-root@10.10.10.197}
TMP=$(mktemp -d)
trap 'rm -rf $TMP' EXIT

ssh $BUILD /root/install.sh || exit 1
scp -q $BUILD:/root/bhyve-stack.tgz $TMP/ || exit 1
for p in $PEERS; do
	scp -q $TMP/bhyve-stack.tgz $p:/root/ &&
	ssh $p 'tar -C / -xzf /root/bhyve-stack.tgz && kldxref /boot/kernel' &&
	echo "deployed to $p"
done

if [ "$1" = "--reload" ]; then
	for h in $BUILD $PEERS; do
		ssh $h 'kldunload vmm && kldload vmm && echo "$(hostname): vmm reloaded"'
	done
fi
