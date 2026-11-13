/*
 * memtest - guest-side workload for validating bhyve live migration.
 *
 * Continuously rewrites a buffer with a generation-dependent pattern and
 * verifies it on the next pass.  If the migration loses a page that the
 * guest dirtied, the destination ends up with stale contents and the
 * verification pass reports a mismatch.
 *
 * It also prints a heartbeat to the console so stalls (the migration
 * downtime as seen from inside the guest) are visible.
 *
 * With -p the pass is spread over that many seconds, so most pages are
 * written once and then left alone for a while: this checks that pages
 * dirtied during early pre-copy rounds are not lost.
 *
 * Usage: memtest [-m MiB] [-s usec-sleep-between-passes] [-p pass-seconds]
 *	  [-o output]
 */

#include <sys/param.h>
#include <sys/mman.h>

#include <err.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define	PAGE_WORDS	(4096 / sizeof(uint64_t))

static const char *outpath;

/*
 * Print a line.  When writing to a file or device it is reopened for every
 * line: getty revokes /dev/console descriptors when it takes over the
 * console, which would silently swallow all later output.
 */
static void
emit(const char *fmt, ...)
{
	char buf[256];
	va_list ap;
	int fd, len;

	va_start(ap, fmt);
	len = vsnprintf(buf, sizeof(buf), fmt, ap);
	va_end(ap);
	if (len < 0)
		return;
	len = MIN((size_t)len, sizeof(buf) - 1);
	if (outpath == NULL) {
		fwrite(buf, 1, len, stdout);
		fflush(stdout);
		return;
	}
	if ((fd = open(outpath, O_WRONLY | O_APPEND | O_NOCTTY)) >= 0) {
		(void)write(fd, buf, len);
		close(fd);
	}
}

static double
now_mono(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (ts.tv_sec + ts.tv_nsec / 1e9);
}

static inline uint64_t
pattern(uint64_t gen, uint64_t page, uint64_t word)
{
	return ((gen << 40) ^ (page << 12) ^ word ^ 0x5a5a5a5a00000000ULL);
}

int
main(int argc, char **argv)
{
	uint64_t *buf, gen, npages, errors, p, w;
	double t0, last_beat, t, maxgap, pass_s;
	useconds_t chunk_us;
	size_t mib;
	useconds_t pause_us;
	int ch;

	mib = 128;
	pause_us = 20000;
	pass_s = 0;
	while ((ch = getopt(argc, argv, "m:s:p:o:")) != -1) {
		switch (ch) {
		case 'm':
			mib = strtoul(optarg, NULL, 0);
			break;
		case 's':
			pause_us = strtoul(optarg, NULL, 0);
			break;
		case 'p':
			pass_s = strtod(optarg, NULL);
			break;
		case 'o':
			outpath = optarg;
			break;
		default:
			errx(1, "usage: memtest [-m MiB] [-s usec] [-p secs] "
			    "[-o file]");
		}
	}

	npages = mib * 1024 * 1024 / 4096;
	buf = mmap(NULL, npages * 4096, PROT_READ | PROT_WRITE,
	    MAP_ANON | MAP_PRIVATE, -1, 0);
	if (buf == MAP_FAILED)
		err(1, "mmap");

	/* Sleep after every 256 pages to stretch a pass to 'pass_s'. */
	chunk_us = pass_s > 0 ? pass_s * 1e6 / (npages / 256) : 0;
	emit("memtest: %zu MiB, %ju pages, pause %u us, pass %.1f s\n", mib,
	    (uintmax_t)npages, pause_us, pass_s);

	errors = 0;
	maxgap = 0;
	t0 = last_beat = now_mono();
	/* Generation 0: initial fill. */
	for (p = 0; p < npages; p++)
		for (w = 0; w < PAGE_WORDS; w++)
			buf[p * PAGE_WORDS + w] = pattern(0, p, w);

	for (gen = 1;; gen++) {
		/*
		 * Verify each page still holds the previous generation, then
		 * rewrite it.  Any switchover between two passes is covered.
		 */
		for (p = 0; p < npages; p++) {
			uint64_t *pg = &buf[p * PAGE_WORDS];

			for (w = 0; w < PAGE_WORDS; w++) {
				if (pg[w] == pattern(gen - 1, p, w))
					continue;
				errors++;
				emit("memtest: MISMATCH gen %ju page %ju "
				    "word %ju: %#jx != %#jx\n", (uintmax_t)gen,
				    (uintmax_t)p, (uintmax_t)w, (uintmax_t)pg[w],
				    (uintmax_t)pattern(gen - 1, p, w));
				break;
			}
			for (w = 0; w < PAGE_WORDS; w++)
				pg[w] = pattern(gen, p, w);
			if (chunk_us != 0 && p % 256 == 255)
				usleep(chunk_us);
		}
		if (pause_us != 0)
			usleep(pause_us);

		t = now_mono();
		if (t - last_beat > maxgap)
			maxgap = t - last_beat;
		if (t - last_beat > 1.0 + pass_s * 1.5) {
			emit("memtest: GAP %.3f s at gen %ju\n",
			    t - last_beat, (uintmax_t)gen);
		}
		if (gen % 10 == 0 || pass_s >= 1.0 ||
		    t - last_beat > 1.0 + pass_s * 1.5) {
			time_t wall = time(NULL);
			char ts[32];

			strftime(ts, sizeof(ts), "%T", localtime(&wall));
			emit("memtest: %s up %.1fs gen %ju errors %ju "
			    "maxgap %.3fs\n", ts, t - t0, (uintmax_t)gen,
			    (uintmax_t)errors, maxgap);
		}
		last_beat = t;
	}
}
