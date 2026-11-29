// memory-bandwidth + CPU hog: one thread per listed cpu, memcpy between two 128 MiB buffers until killed
#define _GNU_SOURCE
#include <pthread.h>
#include <sched.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#define SZ (128UL << 20)
static void *run(void *p) {
    cpu_set_t s; CPU_ZERO(&s); CPU_SET((long)p, &s); pthread_setaffinity_np(pthread_self(), sizeof s, &s);
    char *a = malloc(SZ), *b = malloc(SZ); memset(a, 1, SZ); memset(b, 2, SZ);
    for (;;) { memcpy(b, a, SZ); memcpy(a, b, SZ); }
    return NULL;   /* never reached: the loop runs until the process is killed */
}
int main(int c, char **v) {
    pthread_t t;
    for (int i = 1; i < c; i++) pthread_create(&t, 0, run, (void *)atol(v[i]));
    pthread_join(t, 0);
}
