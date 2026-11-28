/*
 * dirtytest - exercise and verify the VM_GET_DIRTY_BITMAP ioctl against a
 * running VM.
 *
 * Usage: dirtytest [-v] [-r rounds] [-i interval-ms] <vmname>
 *
 * Without -v, prints per round how many guest pages were reported dirty
 * since the previous round.  The first round reports every page with
 * content.
 *
 * With -v, checks that the dirty log never misses a modification.  The
 * guest keeps running; the check needs no cooperation from it:
 *
 *   - After every scan, the current content of each reported page is
 *     copied into a shadow copy of guest memory.
 *   - Every page that was *not* reported must still match its shadow.  A
 *     mismatch is only a candidate: the guest may have written the page
 *     after the scan, in which case the next scan reports it.
 *   - A candidate that the next scan does not report either is a proven
 *     miss: the page changed after its shadow was taken, and no scan since
 *     then has reported it.
 *
 * Proven misses are printed and make the exit status 1.  A candidate
 * reported by the next scan is "inconclusive" and is not an error.
 *
 * The dirty log has a single consumer: do not run this against a VM that
 * is being migrated (the kernel refuses with EBUSY).
 */

#include <sys/param.h>
#include <sys/mman.h>

#include <machine/vmm.h>
#include <machine/vmm_dev.h>
#include <dev/vmm/vmm_mem.h>

#include <err.h>
#include <errno.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <vmmapi.h>

#define	MAXMAPS		16
#define	MAXREPORT	20

struct map {
	vm_paddr_t	gpa;
	size_t		len;
	size_t		npages;
	char		*mem;		/* read-only mapping of guest memory */
	char		*shadow;	/* content after the last report */
	uint64_t	*dirty;		/* reported by the current scan */
	uint64_t	*cand;		/* mismatched although not reported */
	uint64_t	*zero;		/* shadow is all zeroes */
	char		*vec;		/* mincore() */
};

static struct map maps[MAXMAPS];
static int nmaps;
static volatile sig_atomic_t stop;

static bool
test(const uint64_t *bm, size_t i)
{
	return ((bm[i / 64] & (1UL << (i % 64))) != 0);
}

static void
set(uint64_t *bm, size_t i, bool v)
{
	if (v)
		bm[i / 64] |= 1UL << (i % 64);
	else
		bm[i / 64] &= ~(1UL << (i % 64));
}

static double
now_ms(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (ts.tv_sec * 1e3 + ts.tv_nsec / 1e6);
}

static size_t
scan(struct vmctx *ctx, struct map *m, int flags)
{
	size_t n;

	if (vm_get_dirty_bitmap(ctx, m->gpa, m->len, m->dirty, flags,
	    &n) != 0)
		err(1, "vm_get_dirty_bitmap(%#lx, %zu)", m->gpa, m->len);
	return (n);
}

static void
onsig(int sig __unused)
{
	stop = 1;
}

static void
usage(void)
{
	fprintf(stderr,
	    "usage: dirtytest [-v] [-r rounds] [-i interval-ms] <vm>\n");
	exit(2);
}

int
main(int argc, char **argv)
{
	struct vmctx *ctx;
	struct map *m;
	vm_paddr_t gpa;
	vm_ooffset_t segoff;
	size_t len, n, ndirty, ncand, nchecked, nmiss, ninconcl, nskipped;
	size_t tot_dirty, tot_cand, tot_miss, tot_inconcl;
	double t0, t_scan;
	char *p;
	int ch, fd, rounds, interval, segid, prot, flags;
	bool verify;

	verify = false;
	rounds = 5;
	interval = 1000;
	while ((ch = getopt(argc, argv, "vr:i:")) != -1) {
		switch (ch) {
		case 'v':
			verify = true;
			break;
		case 'r':
			rounds = atoi(optarg);
			break;
		case 'i':
			interval = atoi(optarg);
			break;
		default:
			usage();
		}
	}
	argc -= optind;
	argv += optind;
	if (argc != 1)
		usage();

	if ((ctx = vm_open(argv[0])) == NULL)
		err(1, "vm_open");
	fd = vm_get_device_fd(ctx);

	/* Enumerate the system memory mappings. */
	gpa = 0;
	while (nmaps < MAXMAPS && vm_mmap_getnext(ctx, &gpa, &segid, &segoff,
	    &len, &prot, &flags) == 0) {
		if (segid < VM_BOOTROM) {
			m = &maps[nmaps++];
			m->gpa = gpa;
			m->len = len;
			m->npages = len / PAGE_SIZE;
			n = howmany(m->npages, 64) * sizeof(uint64_t);
			if ((m->dirty = calloc(1, n)) == NULL ||
			    (m->cand = calloc(1, n)) == NULL ||
			    (m->zero = calloc(1, n)) == NULL)
				err(1, "calloc");
			printf("sysmem map: gpa %#lx len %zu MiB\n", gpa,
			    len >> 20);
			if (verify) {
				m->mem = mmap(NULL, len, PROT_READ, MAP_SHARED,
				    fd, gpa);
				if (m->mem == MAP_FAILED)
					err(1, "mmap guest memory");
				m->shadow = malloc(len);
				m->vec = malloc(m->npages);
				if (m->shadow == NULL || m->vec == NULL)
					err(1, "malloc");
			}
		}
		gpa += len;
	}
	if (nmaps == 0)
		errx(1, "no system memory");
	signal(SIGINT, onsig);
	signal(SIGTERM, onsig);

	tot_dirty = tot_cand = tot_miss = tot_inconcl = 0;
	for (int r = 0; (rounds == 0 || r < rounds) && !stop; r++) {
		/* The first round restarts tracking and reports everything. */
		flags = VM_DIRTY_BITMAP_CLEAR |
		    (r == 0 ? VM_DIRTY_BITMAP_ALL : 0);
		t0 = now_ms();
		ndirty = 0;
		for (int i = 0; i < nmaps; i++)
			ndirty += scan(ctx, &maps[i], flags);
		t_scan = now_ms() - t0;

		if (!verify) {
			printf("round %d: %zu dirty pages (%zu MiB), "
			    "scan %.2f ms\n", r, ndirty, ndirty * PAGE_SIZE >>
			    20, t_scan);
			fflush(stdout);
			usleep(interval * 1000);
			continue;
		}

		ncand = nchecked = nmiss = ninconcl = nskipped = 0;
		for (int i = 0; i < nmaps; i++) {
			m = &maps[i];
			if (mincore(m->mem, m->len, m->vec) != 0)
				err(1, "mincore");
			for (size_t pg = 0; pg < m->npages; pg++) {
				p = m->mem + pg * PAGE_SIZE;
				if (test(m->dirty, pg)) {
					/* Reported: take a new shadow. */
					memcpy(m->shadow + pg * PAGE_SIZE, p,
					    PAGE_SIZE);
					set(m->zero, pg, false);
					if (test(m->cand, pg)) {
						set(m->cand, pg, false);
						ninconcl++;
					}
					continue;
				}
				if (r == 0) {
					/* No content: reads as zeroes. */
					memset(m->shadow + pg * PAGE_SIZE, 0,
					    PAGE_SIZE);
					set(m->zero, pg, true);
					continue;
				}
				if (test(m->cand, pg)) {
					/*
					 * Differed after the previous scan,
					 * and neither that scan nor this one
					 * reported it.
					 */
					nmiss++;
					if (tot_miss + nmiss <= MAXREPORT)
						printf("MISS: round %d gpa %#lx "
						    "changed but was never "
						    "reported dirty\n", r,
						    m->gpa + pg * PAGE_SIZE);
					/* Resynchronize to keep going. */
					memcpy(m->shadow + pg * PAGE_SIZE, p,
					    PAGE_SIZE);
					set(m->cand, pg, false);
					continue;
				}
				/*
				 * Do not fault in pages without content just
				 * to compare them with zeroes.
				 */
				if (test(m->zero, pg) &&
				    (m->vec[pg] & MINCORE_INCORE) == 0) {
					nskipped++;
					continue;
				}
				nchecked++;
				if (memcmp(m->shadow + pg * PAGE_SIZE, p,
				    PAGE_SIZE) != 0) {
					set(m->cand, pg, true);
					ncand++;
				}
			}
		}
		tot_dirty += ndirty;
		tot_cand += ncand;
		tot_miss += nmiss;
		tot_inconcl += ninconcl;
		printf("round %d: %zu dirty, scan %.2f ms, %zu clean pages "
		    "compared, %zu candidates, %zu inconclusive, %zu MISSED\n",
		    r, ndirty, t_scan, nchecked, ncand, ninconcl, nmiss);
		fflush(stdout);
		usleep(interval * 1000);
	}
	/* End the session: the kernel wired the guest's pages for it. */
	if (vm_get_dirty_bitmap(ctx, 0, 0, NULL, VM_DIRTY_BITMAP_STOP,
	    NULL) != 0)
		warn("stopping dirty tracking");
	if (verify) {
		printf("summary: %zu pages reported, %zu candidates, "
		    "%zu inconclusive, %zu proven misses\n", tot_dirty,
		    tot_cand, tot_inconcl, tot_miss);
		printf("%s\n", tot_miss == 0 ? "PASS: no missed dirty pages" :
		    "FAIL: the dirty log missed modifications");
	}
	return (tot_miss == 0 ? 0 : 1);
}
