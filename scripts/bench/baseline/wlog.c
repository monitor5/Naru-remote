/* wlog.dylib: records every socket write of the process it is injected into (time, fd, bytes)
 * and dumps them at exit to $WLOG_FILE, one "uptime_ns fd bytes" line each. Time is
 * CLOCK_UPTIME_RAW, the clock naru-probe --input-lat uses for its sends. Writes to files and
 * pipes are recorded too; inlat.py picks the input writes by size and timing.
 *   clang -dynamiclib -O2 -o wlog.dylib wlog.c
 *   DYLD_INSERT_LIBRARIES=wlog.dylib WLOG_FILE=out.txt naru-probe ... --input-lat sends.txt
 * Interposes write / send / sendto / writev / sendmsg (DYLD_INTERPOSE; the probe is unsigned
 * and built locally, so dyld honours the variable). Test tool only. */
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/uio.h>
#include <time.h>
#include <unistd.h>

#define DYLD_INTERPOSE(_r, _e) \
	__attribute__((used)) static struct { const void* r; const void* e; } _interpose_##_e \
	    __attribute__((section("__DATA,__interpose"))) = { (const void*)(unsigned long)&_r, (const void*)(unsigned long)&_e };

#define CAP (1 << 21)
static struct rec { unsigned long long t; int fd; long n; } recs[CAP];
static atomic_long nrec;

static int is_socket(int fd)
{
	struct stat s;
	return fstat(fd, &s) == 0 && S_ISSOCK(s.st_mode);
}

static void note(int fd, long n)
{
	if (n <= 0 || !is_socket(fd))
		return;
	long i = atomic_fetch_add(&nrec, 1);
	if (i < CAP)
		recs[i] = (struct rec){ clock_gettime_nsec_np(CLOCK_UPTIME_RAW), fd, n };
}

static ssize_t w_write(int fd, const void* b, size_t n) { ssize_t r = write(fd, b, n); note(fd, r); return r; }
static ssize_t w_send(int fd, const void* b, size_t n, int f) { ssize_t r = send(fd, b, n, f); note(fd, r); return r; }
static ssize_t w_sendto(int fd, const void* b, size_t n, int f, const struct sockaddr* a, socklen_t l)
{ ssize_t r = sendto(fd, b, n, f, a, l); note(fd, r); return r; }
static ssize_t w_writev(int fd, const struct iovec* v, int c) { ssize_t r = writev(fd, v, c); note(fd, r); return r; }
static ssize_t w_sendmsg(int fd, const struct msghdr* m, int f) { ssize_t r = sendmsg(fd, m, f); note(fd, r); return r; }
DYLD_INTERPOSE(w_write, write)
DYLD_INTERPOSE(w_send, send)
DYLD_INTERPOSE(w_sendto, sendto)
DYLD_INTERPOSE(w_writev, writev)
DYLD_INTERPOSE(w_sendmsg, sendmsg)

__attribute__((destructor)) static void dump(void)
{
	const char* path = getenv("WLOG_FILE");
	if (!path)
		return;
	FILE* f = fopen(path, "w");
	if (!f)
		return;
	long n = atomic_load(&nrec);
	if (n > CAP)
		n = CAP;
	for (long i = 0; i < n; i++)
		fprintf(f, "%llu %d %ld\n", recs[i].t, recs[i].fd, recs[i].n);
	fclose(f);
}
