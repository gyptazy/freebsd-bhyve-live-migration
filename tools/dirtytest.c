/*
 * dirtytest - exercise the VM_GET_DIRTY_BITMAP ioctl against a running VM.
 *
 * Usage: dirtytest <vmname> [rounds] [interval-ms]
 *
 * Prints, per round, how many guest pages were reported dirty since the
 * previous round.  The first round reports every page with content.
 */

#include <sys/param.h>

#include <machine/vmm.h>
#include <machine/vmm_dev.h>
#include <dev/vmm/vmm_mem.h>

#include <err.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>
#include <vmmapi.h>

static size_t
scan(struct vmctx *ctx, vm_paddr_t gpa, size_t len, uint64_t *bm)
{
	size_t n;

	if (len == 0)
		return (0);
	if (vm_get_dirty_bitmap(ctx, gpa, len, bm, VM_DIRTY_BITMAP_CLEAR,
	    &n) != 0)
		err(1, "vm_get_dirty_bitmap(%#lx, %zu)", gpa, len);
	return (n);
}

int
main(int argc, char **argv)
{
	struct vmctx *ctx;
	struct timespec t0, t1;
	struct { vm_paddr_t gpa; size_t len; } maps[16];
	uint64_t *bm;
	vm_paddr_t gpa;
	vm_ooffset_t segoff;
	size_t len, maxlen, n;
	int nmaps, rounds, interval, segid, prot, flags;

	if (argc < 2)
		errx(1, "usage: dirtytest <vm> [rounds] [interval-ms]");
	rounds = argc > 2 ? atoi(argv[2]) : 5;
	interval = argc > 3 ? atoi(argv[3]) : 1000;

	if ((ctx = vm_open(argv[1])) == NULL)
		err(1, "vm_open");
	/* Enumerate the system memory mappings. */
	nmaps = 0;
	maxlen = 0;
	gpa = 0;
	while (nmaps < 16 && vm_mmap_getnext(ctx, &gpa, &segid, &segoff, &len,
	    &prot, &flags) == 0) {
		if (segid < VM_BOOTROM) {
			printf("sysmem map: gpa %#lx len %zu MiB\n", gpa,
			    len >> 20);
			maps[nmaps].gpa = gpa;
			maps[nmaps].len = len;
			maxlen = MAX(maxlen, len);
			nmaps++;
		}
		gpa += len;
	}
	if ((bm = calloc(howmany(maxlen / PAGE_SIZE, 64), sizeof(uint64_t)))
	    == NULL)
		err(1, "calloc");

	for (int r = 0; r < rounds; r++) {
		clock_gettime(CLOCK_MONOTONIC, &t0);
		n = 0;
		for (int i = 0; i < nmaps; i++)
			n += scan(ctx, maps[i].gpa, maps[i].len, bm);
		clock_gettime(CLOCK_MONOTONIC, &t1);
		printf("round %d: %zu dirty pages (%zu MiB), scan %.2f ms\n",
		    r, n, n * PAGE_SIZE >> 20,
		    (t1.tv_sec - t0.tv_sec) * 1e3 +
		    (t1.tv_nsec - t0.tv_nsec) / 1e6);
		usleep(interval * 1000);
	}
	return (0);
}
