// What signals-at-block-starts.patch fixes, and what it could break. x86-64: gcc -static -O1 -o signals signals.c
// "ok" for each, or it says what is wrong; a hang ends with SIGKILL from `timeout`.
#define _GNU_SOURCE
#include <setjmp.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/time.h>
#include <time.h>
#include <ucontext.h>
#include <unistd.h>

static volatile long calls, wanted;
static int ends[2];
static sigjmp_buf out;

static void timer(long first, long every) {
    struct itimerval t = {.it_interval.tv_usec = every, .it_value.tv_usec = first};
    setitimer(ITIMER_REAL, &t, NULL);
}

static void handle(void (*f)(int, siginfo_t *, void *), int flags) {
    struct sigaction a = {.sa_sigaction = f, .sa_flags = SA_SIGINFO | flags};
    sigaction(SIGALRM, &a, NULL);
}

// As Go's runtime stops a goroutine: calls a function where the thread was interrupted, if it may be there (the rest of
// this program, unlike Go, keeps things below the stack pointer).
void stopped(void);
extern char loop[], loop_end[];
asm("stopped: pushfq; push %rax; push %rcx; mov $100, %ecx; 1: dec %ecx; jnz 1b; pop %rcx; pop %rax; popfq; ret");
static void stop(int s, siginfo_t *i, void *c) {
    greg_t *r = ((ucontext_t *)c)->uc_mcontext.gregs;
    if (r[REG_RIP] < (long)loop || r[REG_RIP] >= (long)loop_end) return;
    r[REG_RSP] -= 8;
    *(long *)r[REG_RSP] = r[REG_RIP];
    r[REG_RIP] = (long)stopped;
    calls++;
}

static void count(int s, siginfo_t *i, void *c) { calls++; }
static void leave(int s, siginfo_t *i, void *c) { siglongjmp(out, 1); }
static void feed(int s, siginfo_t *i, void *c) {
    if (++calls % 2 == 0) (void)!write(ends[1], "x", 1);
}

static volatile long came[65];
static void each(int s) { came[s]++; }

int main(void) {
    long n = 1500000000, a = 0, b = 0, d = 0, e = 0, m = 0;
    handle(stop, SA_RESTART | SA_ONSTACK);
    timer(50, 50);
    asm volatile("sub $256, %%rsp; mov %5, %%rcx\n"
                 "loop: add $1, %0; mov %0, 8(%%rsp); add $1, %1; lea 1(%2), %2; push %0; pop %4; adc $0, %3; add $1, %3; dec %%rcx; jnz loop; loop_end:\n"
                 "add $256, %%rsp" : "+r"(a), "+r"(b), "+r"(d), "+r"(e), "+r"(m) : "r"(n) : "rcx", "memory", "cc");
    timer(0, 0);
    if (a != n || b != n || d != n || e != n || m != n) return printf("registers: %ld stops, %ld %ld %ld %ld %ld\n", calls, a, b, d, e, m), 1;
    printf("ok registers, %ld stops\n", calls);

    handle(count, 0);
    calls = 0;
    timer(1000, 0);
    while (!calls) {}
    handle(leave, SA_NODEFER);
    if (!sigsetjmp(out, 1)) {
        timer(1000, 0);
        asm volatile("1: jmp 1b");
    }
    printf("ok loops\n");

    // The read only ends when the second signal's handler has run, whenever they come.
    (void)!pipe(ends);
    for (int flags = 0; flags <= SA_RESTART; flags += SA_RESTART) {
        handle(feed, flags);
        for (int k = 0; k < 20000; k++) {
            char c;
            calls = 0;
            timer(1 + k % 40, 30);
            for (volatile int w = k % 97; w > 0; w--) {}
            while (read(ends[0], &c, 1) != 1) {}
            timer(0, 0);
            while (calls >= 4) { calls -= 2; (void)!read(ends[0], &c, 1); }
        }
    }
    printf("ok reads\n");

    // Two signals that come while FEX itself handles one: each of these additions is a SIGBUS for it. It must go on getting
    // those, and the program both of its signals.
    static _Alignas(64) char line[64];
    signal(SIGALRM, each);
    signal(SIGVTALRM, each);
    timer(50, 50);
    setitimer(ITIMER_VIRTUAL, &(struct itimerval){{0, 50}, {0, 50}}, NULL);
    for (long k = 0; k < 10000000; k++) asm volatile("lock incl %0" : "+m"(*(int *)(line + 14)) : : "cc");
    long alarms = came[SIGALRM], virtuals = came[SIGVTALRM];
    for (time_t end = time(NULL) + 3; time(NULL) < end && (came[SIGALRM] == alarms || came[SIGVTALRM] == virtuals);) {}
    timer(0, 0);
    if (came[SIGALRM] == alarms || came[SIGVTALRM] == virtuals) return printf("a signal stays blocked\n"), 1;
    printf("ok unaligned, %ld and %ld signals\n", came[SIGALRM], came[SIGVTALRM]);
    return 0;
}
