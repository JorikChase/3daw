/* R5: cost of running a plugin out-of-process. Parent ("engine") and child ("plugin host
   process") share a 2ch x 512 float block in mmap'd memory; each block the engine wakes the
   child, the child "processes" (gain), and wakes the engine back. Measures round-trip time.
   Two wake mechanisms: pipes (portable) and a spin-then-wait on a shared atomic (what an RT
   engine would use, with a bounded spin so the audio thread never blocks indefinitely).
   Build: clang -O2 src/ipc_bench.c -o zig-out/bin/ipc_bench
   SPDX-License-Identifier: AGPL-3.0-or-later */
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define FRAMES 512
#define CH 2
#define N 20000

typedef struct {
    _Atomic int seq_req, seq_done;
    float buf[CH][FRAMES];
} Shm;

static double now_us(void) {
    struct timespec t; clock_gettime(CLOCK_MONOTONIC_RAW, &t);
    return t.tv_sec * 1e6 + t.tv_nsec / 1e3;
}
static int cmp(const void* a, const void* b) {
    double x = *(const double*)a, y = *(const double*)b; return x < y ? -1 : x > y;
}
static void stats(const char* name, double* v) {
    qsort(v, N, sizeof(double), cmp);
    printf("%-28s median %6.1f us   p99 %6.1f us   p99.9 %6.1f us   max %7.1f us\n",
           name, v[N / 2], v[N * 99 / 100], v[N * 999 / 1000], v[N - 1]);
}
static void process(Shm* s) { for (int c = 0; c < CH; ++c) for (int f = 0; f < FRAMES; ++f) s->buf[c][f] *= 0.5f; }

int main(void) {
    Shm* s = mmap(NULL, sizeof(Shm), PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANON, -1, 0);
    static double t[N];

    /* 1. pipes */
    int a[2], b[2]; pipe(a); pipe(b);
    if (fork() == 0) { char c; close(a[1]); while (read(a[0], &c, 1) == 1) { process(s); write(b[1], &c, 1); } _exit(0); }
    for (int i = 0; i < N; ++i) { char c = 1; double t0 = now_us(); write(a[1], &c, 1); read(b[0], &c, 1); t[i] = now_us() - t0; }
    close(a[1]); wait(NULL);
    stats("pipe ping-pong", t);

    /* 2. shared atomic, child spins (dedicated plugin-process audio thread) */
    atomic_store(&s->seq_req, 0); atomic_store(&s->seq_done, 0);
    if (fork() == 0) {
        for (int k = 1; k <= N; ++k) { while (atomic_load_explicit(&s->seq_req, memory_order_acquire) < k) {} process(s); atomic_store_explicit(&s->seq_done, k, memory_order_release); }
        _exit(0);
    }
    for (int i = 1; i <= N; ++i) {
        double t0 = now_us();
        atomic_store_explicit(&s->seq_req, i, memory_order_release);
        while (atomic_load_explicit(&s->seq_done, memory_order_acquire) < i) {}
        t[i - 1] = now_us() - t0;
    }
    wait(NULL);
    stats("shared-memory spin", t);
    printf("block budget at 48 kHz / 512: %.0f us; at 48 kHz / 64: %.0f us\n", 512 / 48e3 * 1e6, 64 / 48e3 * 1e6);
    return 0;
}
