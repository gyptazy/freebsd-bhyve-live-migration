# bhyve live migration for FreeBSD 15.1

This repository adds **live migration** to bhyve on FreeBSD 15.1 (amd64).
A running guest moves from one host to another over TCP while it keeps
running. It is paused only briefly at the end (about 100–250 ms in the
test bed). Stop-and-copy ("warm") migration is also supported.

It builds on bhyve's experimental snapshot code (`BHYVE_SNAPSHOT`), which
already saves and restores vCPU, kernel-device and emulated-device state.
This patch adds two things: kernel dirty-page tracking for guest memory,
and a network migration protocol in bhyve/bhyvectl.

```
patches/bhyve-live-migration-15.1.patch   patch against releng/15.1 (src)
tools/                                      build/test helpers (see below)
```

## Usage

Both hosts need the patched `vmm.ko`, `libvmmapi`, `bhyve` and `bhyvectl`,
and shared storage for the guest disk.

Destination: start bhyve with the **same configuration** as the source,
plus `-R [address:]port`. It creates the VM and devices, then waits for the
incoming guest instead of booting:

```sh
bhyve -c 2 -m 512M -H -A -P -s 0,hostbridge -s 1,lpc \
      -s 2,virtio-blk,/nfs/vms/guest1.img,direct \
      -s 3,virtio-net,tap0,mac=58:9c:fc:00:77:10 -l com1,/dev/nmdm0A \
      -R 0.0.0.0:24983 guest1
```

Source:

```sh
bhyvectl --vm=guest1 --migrate=10.10.10.197[:24983]
    [--migrate-warm]             # stop-and-copy instead of pre-copy
    [--migrate-downtime=<ms>]    # downtime target, default 300
    [--migrate-rounds=<n>]       # max. pre-copy rounds, default 30
```

`bhyvectl` waits for the result and prints statistics:

```
success: migration completed
  pre-copy rounds: 1
  pages sent:      68478 (268 MB transferred)
  pages in final stop-and-copy: 3695
  total time:      1062.4 ms
  downtime:        138.5 ms
```

If the migration succeeds, the source bhyve exits with status 5 (the same
status the snapshot code uses for "suspended"). If it fails, the guest just
keeps running on the source.

## Testing it yourself

Everything is driven from your workstation over ssh. The defaults use the
test bed hosts 10.10.10.198 (fbsd01) and 10.10.10.197 (fbsd02); override
them with `HOST_A`, `HOST_B`, `ADDR_A`, `ADDR_B`.

**Narrated demo with live debug output** (one migration, either direction):

```sh
tools/demo.sh                       # migrate the guest to the other host
tools/demo.sh -w fast               # guest dirties ~1.8 GB/s: many rounds
tools/demo.sh -w slow               # 128 MB rewritten every 8 s: converges
tools/demo.sh -w idle               # nearly idle guest: minimal downtime
tools/demo.sh --migrate-warm        # stop-and-copy for comparison
tools/demo.sh --migrate-downtime=50 # extra bhyvectl options are passed on
```

It checks both hosts and finds the guest (booting it if needed). It shows
the guest's dirty page rate from the kernel and starts the destination in
receive mode. During the migration it streams, with millisecond
timestamps:

```
10:33:00.915 [src] migration: round 1: sent 76380 pages in 1504 ms (208.4 MB/s)
10:33:00.921 [src] migration: 9227 pages dirty, stopping pre-copy (fits the downtime target)
10:33:00.921 [src] migration: pausing vCPUs and devices (guest stops here)
10:33:01.047 [src] migration: +126.0 ms final copy of 9227 pages sent
10:33:01.119 [dst] migration: devices and vCPU state restored, waiting for GO
10:33:01.119 [src] migration: +201.4 ms destination restored the state, sending GO (commit point)
10:33:01.120 [dst] migration: GO received, resuming vCPUs
10:33:01.130 [src] migration: +210.9 ms guest running on the destination
10:33:01.134 [ping@fbsd01] guest reachable
10:33:02.273 [ping@fbsd02] guest unreachable
```

- `[src]`/`[dst]`: bhyve's migration log on each host
- `[guest@host]`: memtest heartbeat from the guest console
- `[ping@host]`: where the guest answers ping

At the end it verifies: the source process is gone, the guest runs and
answers on the destination, and memtest keeps counting with 0 errors.

**Repeated ping-pong test** (pass/fail per migration):

```sh
SETTLE=20 tools/migtest.sh 10                      # 10 live migrations
SETTLE=20 tools/migtest.sh 4 --migrate-downtime=5  # force more rounds
```

**By hand**, on the hosts:

```sh
fbsd02# /root/vm.sh receive                      # destination waits on :24983
fbsd01# bhyvectl --vm=guest1 --migrate=10.10.10.197
fbsd01# tail -f /var/log/bhyve-guest1.log        # bhyve's migration log
fbsd02# /root/vm.sh console                      # guest console (~. to quit)
```

To rebuild after changing the sources on fbsd01: `/root/build.sh` on fbsd01,
then `tools/deploy.sh` (add `--reload` after changing `vmm.ko`, with all VMs
stopped).

## How it works

### Kernel: dirty page tracking (`sys/dev/vmm/vmm_mem.c`)

New ioctl `VM_GET_DIRTY_BITMAP` (`struct vm_dirty_bitmap`): returns a bitmap
of the guest pages in a GPA range that were modified since the previous call
with `VM_DIRTY_BITMAP_CLEAR`. `VM_DIRTY_BITMAP_ALL` reports every page with
content and restarts tracking. vCPUs keep running during a scan, which only
takes the memseg lock shared (~10 ms for 512 MB).

- **Guest and device-emulation writes** are taken from the hardware dirty
  bits. `pmap_is_modified()` / `pmap_clear_modify()` cover every mapping of a
  page: the nested page tables (AMD RVI / Intel EPT) and bhyve's own mapping
  of guest memory. The TLB shootdown for the nested pmap is handled by the
  existing `pm_eptgen` mechanism. The page is marked `vm_page_dirty()` before
  its pmap bit is cleared, so the pager never loses data.
- **Writes by vmm itself** go through `vm_gpa_hold()` and the direct map
  (instruction emulation, guest page-table A/D-bit updates). They set no pmap
  dirty bit, so write holds are recorded in a per-segment bitmap. A counter of
  in-flight write holds ensures a write that is still in progress is reported
  again by the next scan.
- **Page replacement**: if a page is paged out and back in, or relocated, the
  new physical page has clean dirty bits. The last seen physical frame of every
  page is remembered (4 bytes per guest page), and a change counts as a
  modification. Non-resident pages that have swap backing are always reported.

### bhyve: migration protocol (`usr.sbin/bhyve/migration.c`)

`bhyvectl` opens the TCP connection itself and passes the socket to bhyve
over the existing control socket (`/var/run/bhyve/<vm>`). That way bhyve does
not need network access inside its Capsicum sandbox.

```
src -> dst  HELLO   vCPU count, memory layout (checked by the destination)
dst -> src  STATUS  accept / refuse
src -> dst  PAGES   pre-copy rounds while the guest runs:
                      round 0 = all pages with content, then the dirty log,
                      until the remainder fits the downtime target
                      (measured bandwidth), max. rounds are reached, or
                      the dirty set stops shrinking for 3 rounds
            -- source pauses vCPUs and devices (block I/O drained + fsync) --
src -> dst  PAGES   final dirty pages
src -> dst  STATE   kernel + device state (existing snapshot format, in memory)
dst -> src  STATUS  state restored, ready
src -> dst  GO      commit
dst -> src  STATUS  vCPUs resumed on the destination
```

The `READY`/`GO` two-phase commit ensures the guest never runs on both
hosts. Before `GO`, the source can still abort and resume the guest locally.
If the destination never receives `GO`, it exits without starting the guest.

### Other changes

- `libvmmapi`: `vm_get_dirty_bitmap()`; the ioctl is added to the Capsicum
  ioctl allow-list.
- `snapshot.c`: `vm_save_state()` (device + kernel state to a descriptor),
  `load_restore_buffers()` (restore from memory), and exported
  `vm_vcpu_pause()`/`vm_vcpu_resume()`. IPC handlers get the control
  connection so they can reply.
- `bhyverun.c`: `-R` option. A VM being restored or receiving a migration
  may be created without a bootrom (no separate `bhyvectl --create` needed).

## Requirements and limitations

- amd64 only, like `BHYVE_SNAPSHOT`. Build with `WITH_BHYVE_SNAPSHOT=yes`;
  `vmm.ko` must be built with the option too (see `tools/build.sh`).
- Source and destination need the same bhyve command line and devices, and
  storage that gives the **same backing type** on both hosts.
  virtio-blk refuses to restore if the host capabilities differ, e.g. local
  ZFS (supports TRIM) on one side and NFS on the other. In the test bed both
  hosts open the image over NFS, with `direct` (O_DIRECT) and
  `vfs.nfs.nfs_directio_enable=1`, so there are no stale client caches.
- Supported devices are those the snapshot code supports (virtio-blk,
  virtio-net, ahci, e1000, lpc/uart, atkbdc, xhci, fbuf, hda, ...). PCI
  passthrough cannot be migrated.
- Same CPU model/TSC frequency is assumed. Guest TSC is carried over
  continuously; the guest wall clock lags by the downtime (NTP fixes it).
- No encryption/authentication on the migration socket. Use a trusted
  migration network (or tunnel it).
- No compression or zero-page elision yet. Never-touched pages are not sent.

## Test bed and results

Two FreeBSD 15.1 VMs (1 vCPU, 2 GB each, nested AMD SVM on a Ryzen 7 5700U).
Guest: FreeBSD 15.1 VM image, 512 MB, virtio-blk on NFS, virtio-net on a
host-local bridge (same IP on both hosts). Migration bandwidth ~290 MB/s.

Guest workloads (`tools/`):

- `memtest`: rewrites a 128 MB buffer and verifies every page against the
  previous generation before rewriting it. Any page lost by the migration
  shows up as `MISMATCH`. `-p` spreads a pass over N seconds, so most pages
  are written once and then left alone; this checks that pages dirtied in
  *earlier* pre-copy rounds are not lost.
- `disktest.sh`: rewrites 64 files with `fsync` and records their checksums.

| Test | Result |
|---|---|
| stop-and-copy, memtest fast (~1.8 GB/s dirtying) | OK, 0 errors, downtime ~1.0 s (255 MB) |
| live, memtest fast (does not converge) | OK, 0 errors, 5 rounds, downtime 560 ms |
| live, memtest slow sweep, 4× ping-pong | OK, 0 errors, downtime 138–171 ms |
| live, 5 ms downtime target, 4× ping-pong | OK, 0 errors, downtime 96–106 ms |
| live during fsync'd disk writes, 4× ping-pong | OK, 2940 files written, 64/64 verified live and after cold reboot, fs clean |
| destination refuses (memory size mismatch) | refused with message, guest continues on source |
| destination unreachable | bhyvectl error, guest unaffected |
| destination killed during pre-copy | source aborts (`Broken pipe`), guest continues |
| destination killed during stop-and-copy | source resumes paused guest, guest continues |

## Tools

- `tools/vm.sh` (on the hosts): `setup`, `start`, `receive [port]`,
  `migrate <host>`, `stop`, `console`, `exec <cmd>`, `log`
- `tools/demo.sh [-w fast|slow|idle] [bhyvectl options]`: narrated demo
  with live, timestamped logs from both hosts, the guest and ping
- `tools/migtest.sh N [bhyvectl options]`: ping-pong migration test with
  checks after each hop
- `tools/deploy.sh [--reload]`: install the build from the build host and
  copy it to the peer
- `tools/dirtytest.c`: exercises `VM_GET_DIRTY_BITMAP` against a running VM
- `tools/build.sh`, `tools/install.sh`: build/install on the build host
