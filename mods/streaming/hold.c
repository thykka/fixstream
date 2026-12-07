// SPDX-License-Identifier: GPL-3.0-or-later
// Streaming mod: holds the encoded stream through a connection drop.
// Encoded audio comes in on stdin and goes out of a FIFO, to whichever uploader has it open. While none does, or one is too slow,
// it stays in a fixed RAM ring; once that's full the oldest goes, so the encoder is never held up and memory never grows.
// An uploader that stops reading while audio waits is stuck on a dead connection, which ffmpeg's Icecast output can't time out,
// so it's killed, by the pid in the pid file, and the control script starts the next one.
// Usage: emod-hold <fifo> <pid file> <ring bytes> <stall seconds>. Exits 0 at the end of stdin, once a reader has the rest or there's none.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define READ_BYTES 8192
#define OPEN_RETRY_MS 100
#define STALL_CHECK_MS 500

static char *ring;
static size_t ring_bytes;
static size_t start, used;  // Where the oldest byte is, and how many are held

static time_t now(void) {
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec;
}

static void store(const char *in, size_t n) {
	size_t over = used + n > ring_bytes ? used + n - ring_bytes : 0;
	start = (start + over) % ring_bytes;
	used -= over;
	size_t at = (start + used) % ring_bytes;
	size_t first = ring_bytes - at < n ? ring_bytes - at : n;
	memcpy(ring + at, in, first);
	memcpy(ring, in + first, n - first);
	used += n;
}

static int open_reader(const char *path) {  // Fails until a reader is there
	int fd = open(path, O_WRONLY | O_NONBLOCK | O_CLOEXEC);
#ifdef F_SETPIPE_SZ
	if (fd >= 0) fcntl(fd, F_SETPIPE_SZ, 4096);  // What the FIFO holds is lost if the uploader dies, so as little as possible
#endif
	return fd;
}

static void kill_reader(const char *pid_file) {
	FILE *f = fopen(pid_file, "r");
	long pid = 0;
	if (!f) return;
	if (fscanf(f, "%ld", &pid) == 1 && pid > 1) kill((pid_t)pid, SIGKILL);
	fclose(f);
}

int main(int argc, char **argv) {
	char *bytes_end = 0, *stall_end = 0;
	long bytes = argc == 5 ? strtol(argv[3], &bytes_end, 10) : 0;
	long stall = argc == 5 ? strtol(argv[4], &stall_end, 10) : 0;
	if (bytes < READ_BYTES || stall <= 0 || *bytes_end || *stall_end) {  // store() relies on a read fitting in the ring
		fprintf(stderr, "usage: %s <fifo> <pid file> <ring bytes, at least %d> <stall seconds>\n", argv[0], READ_BYTES);
		return 2;
	}
	ring_bytes = (size_t)bytes;
	ring = malloc(ring_bytes);
	if (!ring) return 1;
	signal(SIGPIPE, SIG_IGN);
	int out = -1, input_open = 1;
	time_t last_taken = now();  // When the reader last took something, or there last was nothing for it to take
	for (;;) {
		if (out < 0) {
			out = open_reader(argv[1]);
			if (out >= 0) last_taken = now();
		}
		if (!input_open && (used == 0 || out < 0)) return 0;
		struct pollfd p[2] = {{.fd = input_open ? 0 : -1, .events = POLLIN}, {.fd = out, .events = used ? POLLOUT : 0}};
		// Waits with no timer only if it's up to stdin or the reader leaving
		int wait_ms = out < 0 ? OPEN_RETRY_MS : used ? STALL_CHECK_MS : -1;
		if (poll(p, 2, wait_ms) < 0 && errno != EINTR) return 1;
		if (p[0].revents) {
			char in[READ_BYTES];
			ssize_t n = read(0, in, sizeof in);
			if (n > 0) {
				if (used == 0) last_taken = now();  // A wait for audio isn't a stall
				store(in, (size_t)n);
			} else if (n == 0 || errno != EINTR) {
				input_open = 0;
			}
		}
		if (out < 0) continue;
		int gone = (p[1].revents & (POLLERR | POLLHUP)) != 0;
		if (!gone && used && (p[1].revents & POLLOUT)) {
			size_t to_end = ring_bytes - start;
			ssize_t n = write(out, ring + start, used < to_end ? used : to_end);
			if (n > 0) {
				start = (start + (size_t)n) % ring_bytes;
				used -= (size_t)n;
				last_taken = now();
			} else if (n < 0 && errno != EAGAIN && errno != EINTR) {
				gone = 1;
			}
		}
		if (gone) {
			close(out);
			out = -1;
		} else if (used && now() - last_taken >= stall) {
			kill_reader(argv[2]);
			last_taken = now();  // Once per stall: it's gone, or it's not ours to fight with
		}
	}
}
