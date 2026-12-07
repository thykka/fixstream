// SPDX-License-Identifier: GPL-3.0-or-later
// Streaming mod: loaded into Engine to capture the master mix. Copies the master
// channels of each write to the output PCM into a ring; a thread that isn't real-time passes the ring on to a
// FIFO, where any program can read raw PCM. The audio thread only does the copy: it doesn't block, allocate or
// lock, and drops what it can't store. With no reader it doesn't copy at all.
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

// The unit's output, proven by a live test on the unit
#define PCM_NAME "hw:1"
#define PCM_CHANNELS 6
#define MASTER_FIRST 4  // Pair 4/5: the full mix, whatever the Main and Speaker knobs say
#define MASTER_CHANNELS 2
#ifndef FIFO_PATH  // The host test has its own
#define FIFO_PATH "/tmp/emod-master.fifo"
#endif
#define SAMPLE_BYTES 4          // S32_LE
#define RING_BYTES (1u << 19)   // About 1.5 s of two channels; a power of 2
#define PLAYBACK 0              // SND_PCM_STREAM_PLAYBACK

typedef struct _snd_pcm snd_pcm_t;
static int (*real_open)(snd_pcm_t **, const char *, int, int);
static long (*real_writei)(snd_pcm_t *, const void *, unsigned long);
static long (*real_frames_to_bytes)(snd_pcm_t *, long);

static _Atomic(snd_pcm_t *) master;
static atomic_bool has_reader;
static atomic_uint head, tail;  // Free-running byte counts: the audio thread owns head, the drain thread tail
static char ring[RING_BYTES];

__attribute__((constructor)) static void resolve(void) {
	real_open = dlsym(RTLD_NEXT, "snd_pcm_open");
	real_writei = dlsym(RTLD_NEXT, "snd_pcm_writei");
	real_frames_to_bytes = dlsym(RTLD_NEXT, "snd_pcm_frames_to_bytes");
}

static void capture(const int32_t *in, long frames) {
	unsigned h = atomic_load_explicit(&head, memory_order_relaxed);
	unsigned t = atomic_load_explicit(&tail, memory_order_acquire);
	if (RING_BYTES - (h - t) < (unsigned long)frames * MASTER_CHANNELS * SAMPLE_BYTES) return;
	for (long f = 0; f < frames; f++, in += PCM_CHANNELS)
		for (int c = 0; c < MASTER_CHANNELS; c++, h += SAMPLE_BYTES)
			memcpy(ring + (h & (RING_BYTES - 1)), &in[MASTER_FIRST + c], SAMPLE_BYTES);
	atomic_store_explicit(&head, h, memory_order_release);
}

static void *drain(void *unused) {
	(void)unused;
	sigset_t all;
	sigfillset(&all);
	pthread_sigmask(SIG_BLOCK, &all, 0);  // Above all SIGPIPE, which a reader leaving would otherwise send to Engine
	mkfifo(FIFO_PATH, 0600);
	int fd = -1;
	for (const struct timespec wait = {0, 20000000};; nanosleep(&wait, 0)) {
		if (fd < 0) {
			fd = open(FIFO_PATH, O_WRONLY | O_NONBLOCK | O_CLOEXEC);  // Fails until a reader is there
			if (fd >= 0) {
				atomic_store(&tail, atomic_load(&head));  // The reader starts from now, on a frame boundary
				atomic_store(&has_reader, 1);
			}
			continue;
		}
		unsigned t = atomic_load_explicit(&tail, memory_order_relaxed);
		unsigned used = atomic_load_explicit(&head, memory_order_acquire) - t;
		unsigned to_end = RING_BYTES - (t & (RING_BYTES - 1));
		if (!used) continue;
		ssize_t n = write(fd, ring + (t & (RING_BYTES - 1)), used < to_end ? used : to_end);
		if (n > 0) {
			atomic_store_explicit(&tail, t + (unsigned)n, memory_order_release);
		} else if (n < 0 && errno != EAGAIN) {
			atomic_store(&has_reader, 0);
			close(fd);
			fd = -1;
		}
	}
}

static void start_drain(void) {
	mlock(ring, sizeof ring);  // No page faults in the audio thread. Engine's own mlockall should cover it too
	pthread_attr_t attr;
	pthread_attr_init(&attr);
	pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
	pthread_attr_setstacksize(&attr, 65536);
	pthread_attr_setinheritsched(&attr, PTHREAD_EXPLICIT_SCHED);  // Whoever opens the PCM may be real-time
	struct sched_param normal = {0};
	pthread_attr_setschedpolicy(&attr, SCHED_OTHER);
	pthread_attr_setschedparam(&attr, &normal);
	pthread_t thread;
	pthread_create(&thread, &attr, drain, 0);
	pthread_attr_destroy(&attr);
}

int snd_pcm_open(snd_pcm_t **pcm, const char *name, int stream, int mode) {
	static pthread_once_t once = PTHREAD_ONCE_INIT;
	int result = real_open(pcm, name, stream, mode);
	if (result == 0 && stream == PLAYBACK && strcmp(name, PCM_NAME) == 0) {
		pthread_once(&once, start_drain);
		atomic_store(&master, *pcm);
	}
	return result;
}

long snd_pcm_writei(snd_pcm_t *pcm, const void *buffer, unsigned long frames) {
	long written = real_writei(pcm, buffer, frames);
	if (written > 0 && pcm == atomic_load_explicit(&master, memory_order_relaxed) &&
	    atomic_load_explicit(&has_reader, memory_order_relaxed) &&
	    real_frames_to_bytes(pcm, 1) == PCM_CHANNELS * SAMPLE_BYTES)  // In the unit's libasound it only reads the PCM's fields
		capture(buffer, written);
	return written;
}
