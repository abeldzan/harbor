// What signal-mask-during-wait.patch fixes: a signal let through only by the mask of a wait reaches its handler (gpg-agent
// waits for SIGTERM this way). x86-64: gcc -static -O1 -o waits waits.c; prints "ok" or which wait fails.
#define _GNU_SOURCE
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <sys/epoll.h>
#include <sys/select.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static volatile int got;
static void handle(int s) { got = s; }

int main(void) {
    const char *names[] = {"pselect", "ppoll", "epoll_pwait", "sigsuspend", "pselect that keeps it blocked"};
    int failed = 0;
    for (int k = 0; k < 5; k++) {
        pid_t child = fork();
        if (!child) {
            struct sigaction a = {.sa_handler = handle};
            sigaction(SIGTERM, &a, NULL);
            sigset_t blocked, none;
            sigemptyset(&none), sigemptyset(&blocked), sigaddset(&blocked, SIGTERM);
            sigprocmask(SIG_BLOCK, &blocked, NULL);
            struct timespec limit = {2, 0};
            struct epoll_event e;
            int r = 0;
            alarm(5);
            if (k == 0) r = pselect(0, NULL, NULL, NULL, &limit, &none);
            if (k == 1) r = ppoll(NULL, 0, &limit, &none);
            if (k == 2) r = epoll_pwait(epoll_create1(0), &e, 1, 2000, &none);
            if (k == 3) r = sigsuspend(&none);
            if (k == 4) r = pselect(0, NULL, NULL, NULL, &limit, &blocked);
            _exit(k == 4 ? r != 0 || got : r != -1 || got != SIGTERM);
        }
        int status;
        usleep(500000);
        kill(child, SIGTERM);
        waitpid(child, &status, 0);
        if (status) printf("%s: failed\n", names[k]), failed = 1;
    }
    if (!failed) puts("ok");
    return failed;
}
