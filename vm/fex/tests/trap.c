// A system call that a seccomp filter traps must not run: what the SIGSYS handler puts in RAX is its result. Firefox's and
// Chrome's sandboxes open files this way.
// Build for x86-64 (gcc -static -o trap trap.c), run through FEX with FEX_NEEDSSECCOMP=1; it prints "ok" or what failed.
#define _GNU_SOURCE
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <signal.h>
#include <stddef.h>
#include <stdio.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <ucontext.h>
#include <unistd.h>

static void on_trap(int sig, siginfo_t *info, void *context) {
    ((ucontext_t *)context)->uc_mcontext.gregs[REG_RAX] = info->si_syscall == SYS_mkdir ? 1234 : -1;
}

int main(void) {
    struct sigaction action = {.sa_sigaction = on_trap, .sa_flags = SA_SIGINFO};
    sigaction(SIGSYS, &action, NULL);
    struct sock_filter filter[] = {
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_mkdir, 0, 1),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_TRAP),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
    };
    struct sock_fprog program = {sizeof filter / sizeof *filter, filter};
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) || prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &program)) return perror("filter"), 1;
    char path[64];
    snprintf(path, sizeof path, "/tmp/trap-test-%d", getpid());
    for (int i = 0; i < 1000; i++) {
        long result = syscall(SYS_mkdir, path, 0700);
        struct stat made;
        if (stat(path, &made) == 0) return rmdir(path), puts("the trapped call ran"), 1;
        if (result != 1234) return printf("result %ld, not the handler's\n", result), 1;
    }
    puts("ok");
}
