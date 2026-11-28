# bhyve live migration for FreeBSD 15.1

This repository adds **live migration** to bhyve on FreeBSD 15.1 (amd64).
A running guest moves from one host to another over TCP while it keeps
running. It is paused only briefly at the end (about 100–250 ms in the
test bed). Stop-and-copy ("warm") migration is also supported.

It builds on bhyve's experimental snapshot code (`BHYVE_SNAPSHOT`), which
already saves and restores vCPU, kernel-device and emulated-device state.
This patch adds two things: kernel dirty-page tracking for guest memory,
and a network migration protocol in bhyve/bhyvectl, optionally encrypted
with TLS 1.3 and a shared key file.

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
    [--migrate-verify]           # compare all guest memory before commit
    [--migrate-key=<file>]       # encrypt, see "Encrypted migration"
```

`bhyvectl` waits for the result and prints statistics:

```
success: migration completed
  pre-copy rounds: 1
  pages sent:      70560 (277 MB transferred)
  pages in final stop-and-copy: 6246
  memory verified: 131072 pages match (34.9 ms)
  encryption:      none
  total time:      1847.0 ms
  downtime:        217.7 ms
```

If the migration succeeds, the source bhyve exits with status 5 (the same
status the snapshot code uses for "suspended"). If it fails, the guest just
keeps running on the source.

With `--migrate-verify`, the source sends a hash of every guest page after
the guest is paused, and the destination compares it with what it received
before it accepts the guest. A mismatch (a page the dirty log missed) makes
the destination refuse, and the guest keeps running on the source:

```
failed: memory verification failed: 526 of 131072 pages differ (first at gpa 0x36d000), 131072 pages compared
```

It adds roughly 30 ms of downtime per 512 MB of guest memory.

### Encrypted migration

Without a key, guest memory and state cross the network in plain text, and
anyone who can reach the destination port can push a guest into it. To
prevent both, give both hosts the same secret key file:

```sh
# once, on one host; copy the file to the other host (e.g. with scp)
install -d -m 700 /etc/bhyve
(umask 077; openssl rand -hex 32 > /etc/bhyve/migration.key)
```

Destination: add `-o migration.key=/etc/bhyve/migration.key` to the bhyve
command line. Source: add `--migrate-key=/etc/bhyve/migration.key` to
`bhyvectl --migrate`. bhyvectl then reports
`encryption: TLS 1.3, AES-128-GCM in the kernel`.

- The connection is TLS 1.3 with a pre-shared key derived from the file
  (SHA-256 of its content, trailing whitespace ignored). No certificates,
  no CA. Each side proves it has the key, so the source only sends the
  guest to a destination with the key, and the destination only accepts
  one from a source with it.
- Every session also uses a fresh ECDHE key exchange (forward secrecy): a
  recorded migration stays unreadable even if the key file leaks later.
- A destination with a key accepts no plain-text connection. Connections
  that fail the handshake, or do not finish it within 15 s, are logged
  and dropped, and the destination keeps waiting for the real source.
- The key file must be a regular file of at least 32 characters that only
  its owner can access (`chmod 600`), otherwise it is refused.
- After the handshake the kernel encrypts the socket (KTLS,
  `kern.ipc.tls.enable=1`, the default). The migration itself is
  unchanged and runs at the same speed, and the source bhyve stays in
  its Capsicum sandbox (bhyvectl does the handshake and passes the
  encrypted socket). If the kernel cannot take over the session, the
  migration fails instead of falling back to plain text.

Typical errors:

```
10.10.10.197: TLS handshake failed: tlsv1 alert decrypt error (the hosts use different keys)
failed: connection lost: Connection reset by peer (if the destination has a migration.key, use --migrate-key)
migration: rejected connection from 10.10.10.198: TLS handshake failed: wrong version number (the peer does not use encryption)
migration: handshake failed: the source uses encryption, set migration.key
```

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

**Dirty-log correctness** (see [Dirty-log correctness](#dirty-log-correctness)):

```sh
tools/dirtyproof.sh [rounds]        # checker, fault injection, verified migrations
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
content and restarts tracking. `VM_DIRTY_BITMAP_STOP` ends tracking. vCPUs
keep running during a scan, which only takes the memseg lock shared (~10 ms
for 512 MB).

Guest memory can be modified in exactly two ways, the same two the pager
relies on to not lose data, and the tracker follows both:

- **Through a mapping** (the guest through the nested page tables, bhyve
  through its own mapping, the kernel through `copyout()` to it): the CPU sets
  the PTE dirty bit. `pmap_is_modified()` / `pmap_clear_modify()` cover every
  mapping of a page. The dirty bit is moved to `m->dirty` before it is
  cleared, so the pager never loses data. For the nested pmap,
  `pmap_invalidate_ept()` waits until every running vCPU has seen the
  invalidation, so no stale TLB entry can complete a write without setting
  the bit again.
- **Through a page hold** (`vm_fault_hold_pages()` with write access: vmm's
  `vm_gpa_hold()` for instruction emulation and guest page-table A/D-bit
  updates, and physio / unmapped I/O, e.g. bhyve's block reads from raw
  devices, zvols or `O_DIRECT` files): the write goes through the direct map
  or DMA and sets no PTE dirty bit. Instead the holder sets `m->dirty` to
  `VM_PAGE_BITS_ALL` *before* writing and keeps the page wired until it is
  done. The tracker "arms" every page it has seen by clearing one bit of
  `m->dirty` (the page stays dirty for the pager), so the next holder marks
  it fully dirty again. If, after arming, anybody else still holds the page,
  a write may be in flight and the page is reported again by the next scan.
  Arming and holding are ordered by full barriers on both sides, so either
  the holder sees the armed page or the tracker sees the hold.

While tracking, the session **wires** every guest page it has seen. A wired
page is never laundered, freed or relocated, and the page daemon cannot
remove its mappings, so its dirty bits cannot move from the PTEs to
`m->dirty` behind the tracker's back, and the physical page stays the same.
The frame of every page is remembered (4 bytes per guest page). A page that
was not wired by the previous scan (first scan, busy, not resident) is always
reported. Non-resident pages that have swap backing are reported by every
scan. Ending the session (`VM_DIRTY_BITMAP_STOP`, a failed migration, or
destroying the VM) unwires the pages and makes armed pages fully dirty again,
as the swap pager expects.

A session belongs to the process that started it, so a second consumer
cannot silently consume dirty state that a migration still needs: `CLEAR`
scans and `STOP` from other processes fail with `EBUSY`. A session whose
owner has exited can be taken over with `CLEAR | ALL`.

The full argument is in the comment at the top of the tracking code. Counters
are under `sysctl hw.vmm.dirty` (`scans`, `reported`, `held` and `busy`
re-reports, `wired`, and `anomalies`, which must stay 0). The fail point
`debug.fail_point.vmm_dirty_drop` discards dirty reports for testing (see
below).

### bhyve: migration protocol (`usr.sbin/bhyve/migration.c`)

`bhyvectl` opens the TCP connection itself and passes the socket to bhyve
over the existing control socket (`/var/run/bhyve/<vm>`). That way bhyve does
not need network access inside its Capsicum sandbox.

With a key (`migration_tls.c`, shared by bhyvectl and bhyve), bhyvectl and
the destination bhyve first run a TLS 1.3 PSK handshake in OpenSSL
(`TLS_AES_128_GCM_SHA256`, psk_dhe_ke, no session tickets) and hand the
session keys to the kernel with `SSL_OP_ENABLE_KTLS`. The handshake only
succeeds if KTLS took over both directions. From then on the socket carries
TLS records, but both programs keep using plain `read`/`writev`, so the
protocol below is the same with and without encryption.

```
src -> dst  HELLO   protocol version 2, vCPU count, memory layout (checked
                    by the destination), verification requested
dst -> src  STATUS  accept / refuse
src -> dst  PAGES   pre-copy rounds while the guest runs:
                      round 0 = all pages with content, then the dirty log,
                      until the remainder fits the downtime target
                      (measured bandwidth), max. rounds are reached, or
                      the dirty set stops shrinking for 3 rounds
            -- source pauses vCPUs and devices (block I/O drained + fsync) --
src -> dst  PAGES   final dirty pages, then rescans until the dirty log
                    reports nothing (aborts if memory keeps changing)
src -> dst  STATE   kernel + device state (existing snapshot format, in memory)
src -> dst  VERIFY  with --migrate-verify: a hash of every guest page
src -> dst  DONE    all memory and state sent
dst -> src  STATUS  state restored (and memory verified), ready
src -> dst  GO      commit
dst -> src  STATUS  vCPUs resumed on the destination
```

The rescans after the pause cost one extra scan (a few ms). They catch pages
that the kernel could not vouch for during the final scan (held or busy), and
anything that still writes to the paused guest.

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
- `vmm.c`: the vCPU snapshot now includes the guest's x87/SSE/AVX register
  state (`guestfpu`). Without it, every migration (and snapshot restore)
  reset the guest's vector registers. A guest thread interrupted with live
  SIMD registers then computed wrong results after the switchover. The
  dirty-log tests surfaced this as memtest corruption in runs of 256 pages,
  while memory verification showed that all memory had been transferred
  correctly. The size of the save area is checked on restore, so hosts must
  have the same XSAVE features.
- `bhyverun.c`: `-R` option. A VM being restored or receiving a migration
  may be created without a bootrom (no separate `bhyvectl --create` needed).

## Dirty-log correctness

Live migration is only correct if the dirty log never misses a write: a
missed page silently keeps stale content on the destination. Three
independent checks cover this.

**1. A checker that proves misses on a running VM** (`dirtytest -v`). It
keeps a shadow copy of guest memory, refreshed after every scan for the
pages the scan reported. After each scan, every page that was *not* reported
must still match its shadow. A mismatch is only a candidate, because the
guest may have written the page after the scan. It is a **proven miss** if
the next scan does not report the page either: the page changed after its
shadow was taken, and no scan since has reported it. There are no false
positives, and the guest needs no cooperation.

**2. Fault injection** shows that the checks work. With
`sysctl debug.fail_point.vmm_dirty_drop='1%return'`, 1% of dirty reports
are dropped. `dirtytest -v` then reports proven misses, and a migration with
`--migrate-verify` is refused by the destination.

**3. End-to-end verification** of every migration (`--migrate-verify`) and,
always, rescans after the guest is paused until the dirty log is empty.

`tools/dirtyproof.sh` runs all of it: the guest gets a second, raw disk (a
swap-backed md(4) device with the same pseudo-random content on both hosts).
memtest writes memory through the CPU, and a `dd` loop reads the raw disk
through physio:

```
=== 1. dirty log under memtest and raw disk reads (20 rounds)
  | summary: 120204 pages reported, 4757 candidates, 4494 inconclusive, 0 proven misses
  PASS: no missed dirty pages
=== 2. the checker catches a lossy dirty log (fail point: 1% dropped)
  | summary: 79054 pages reported, 1757 candidates, 827 inconclusive, 652 proven misses
  PASS: misses detected
=== 3. live migration 10.10.10.198 -> 10.10.10.197, verified
  |   memory verified: 131072 pages match (40.3 ms)
  PASS: migration succeeded, memory verified
  PASS: guest runs on 10.10.10.197 only
  PASS: guest keeps reading its raw disk
  PASS: memtest: no mismatches
=== 4. migration back with a lossy dirty log on 10.10.10.197
  | failed: memory verification failed: 598 of 131072 pages differ (first at gpa 0x231000), 131072 pages compared
  PASS: destination refused the corrupt memory
  PASS: guest still runs on 10.10.10.197
  PASS: dirty tracking stopped, pages unwired
=== 5. live migration 10.10.10.197 -> 10.10.10.198, verified
  PASS: migration succeeded, memory verified
=== all checks passed
```

What the checks found:

- **Writes through page holds were missed.** The first version of the
  tracker only looked at PTE dirty bits, plus a bitmap of vmm's own
  `vm_gpa_hold()` writes. Writes by physio (bhyve block reads from raw
  devices, zvols, `O_DIRECT` files on UFS) go through `vm_fault_hold_pages()`
  and DMA or the direct map, and set no dirty bit. With the raw disk
  workload, `dirtytest -v` proved 136 misses in 12 rounds (the guest's `dd`
  buffer, every round). With the tracker above: 0 in hundreds of rounds. The
  NFS test bed was not affected, because NFS copies data with `copyout()`.
- **Pageout could hide modifications** (found in review, not reproduced
  with the old tracker). To launder a page, the page daemon write-protects
  it, which moves its PTE dirty bit to `m->dirty`, and clears `m->dirty`
  once the page is on swap. The page keeps its physical address but looks
  clean, so a write between two scans was lost. A frame freed and reused
  for the same page fooled the frame check the same way. Wiring the pages
  during a session rules both out. The checker passes while the host swaps
  heavily (2 GB host, 1.3 GB memory hog, 530 MB of swap in use).
- **A second dirty-log consumer** (e.g. running `dirtytest` during a
  migration) could consume dirty state the migration needed (found in
  review). Sessions now have an owner.
- **The guest's FPU/SIMD registers were not migrated** (see
  [Other changes](#other-changes)). memtest saw pages written with a wrong
  pattern in runs of 256 pages, while memory verification proved that the
  memory itself was transferred correctly.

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
- Without `--migrate-key`/`migration.key`, the migration socket is neither
  encrypted nor authenticated: use a trusted migration network. With a key,
  both hosts need OpenSSL and KTLS (both in GENERIC/base on 15.1).
- No compression or zero-page elision yet. Never-touched pages are not sent.
- While a migration runs, the dirty tracker wires the guest's memory (like
  `bhyve -S`), so the guest must fit into host RAM. A failed migration
  releases the pages again.
- The hosts need the same XSAVE features (guest FPU state is migrated as-is).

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
| `dirtytest -v`, memtest + raw disk reads (physio), 120 rounds | 0 proven misses (old tracker: 136 in 12 rounds) |
| `dirtytest -v` while the host swaps (530 MB swap in use), 40 rounds | 0 proven misses, 0 anomalies |
| `tools/dirtyproof.sh` + 6× ping-pong `--migrate-verify --migrate-downtime=5`, 3 times | all pass, 27 verified migrations, 0 memtest errors (2 of 2 runs failed before the FPU fix) |
| lossy dirty log (fail point, 1%) with `--migrate-verify`, 6× | destination refuses (~600 pages differ), guest continues on the source |
| second dirty-log consumer during a migration | `EBUSY`, migration aborts cleanly, guest continues |
| encrypted, `--migrate-verify`, 4× ping-pong | OK, 0 errors, 1.0–1.5 s total, downtime 181–209 ms (plain text: 1.6 s, 172 ms) |
| encrypted: `tools/dirtyproof.sh` + 6× ping-pong `--migrate-verify --migrate-downtime=5` | all pass, 0 memtest errors, downtime 145–156 ms |
| encrypted, packet capture | only TLS records: no protocol magic, no VM name (plain text: both visible) |
| wrong key / source without key / idle connection (15 s) | each rejected and logged, destination keeps waiting, the next migration with the right key succeeds |
| source with key, destination without | destination says "the source uses encryption, set migration.key", guest continues on source |
| key file mode 644, too short, missing | refused with a message, on either side |

## Tools

- `tools/vm.sh` (on the hosts): `setup`, `start`, `receive [port]`,
  `migrate <host>`, `stop`, `console`, `exec <cmd>`, `log`; `EXTRA` adds
  bhyve options (e.g. a second disk), `KEY` encrypts (`receive`/`migrate`;
  also honored by `migtest.sh` and `dirtyproof.sh`)
- `tools/demo.sh [-w fast|slow|idle] [bhyvectl options]`: narrated demo
  with live, timestamped logs from both hosts, the guest and ping
- `tools/migtest.sh N [bhyvectl options]`: ping-pong migration test with
  checks after each hop
- `tools/deploy.sh [--reload]`: install the build from the build host and
  copy it to the peer
- `tools/dirtytest.c [-v] [-r rounds] [-i ms] <vm>`: exercises
  `VM_GET_DIRTY_BITMAP` against a running VM; `-v` proves missed dirty pages
- `tools/dirtyproof.sh [rounds]`: dirty-log correctness checks, fault
  injection and verified migrations with a raw-disk workload
- `tools/build.sh`, `tools/install.sh`: build/install on the build host
