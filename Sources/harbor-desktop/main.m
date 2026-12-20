// harbor-desktop: boots one Linux desktop with a screen, a GPU, sound, a network and shared folders, with libkrun. The
// process becomes the VM, starts again when Linux restarts, and exits when it powers off; the app can come and go meanwhile (see screen.m).
//
//   harbor-desktop --name NAME --dir DIR --cpus N --memory MiB --kernel IMAGE --cmdline TEXT --disk PATH
//                  [--initrd FILE] [--disk PATH]... [--readonly-disk PATH]... [--share TAG:PATH]...
//                  [--network HOST_IP/PREFIX] [--mac MAC] [--size WIDTHxHEIGHT] [--dpi N] [--refresh HZ]
//
// DIR gets screen.sock (the app connects to it), ssh.sock (the guest's SSH server, on vsock port 22), and console.log.
// The disks are /dev/vda, /dev/vdb and so on, in order. --network makes a vmnet network with the Mac at HOST_IP; macOS's
// DHCP server gives the guest the address after it.
// The caller sets DYLD_LIBRARY_PATH to the folder of libMoltenVK.dylib, which virglrenderer loads by name.
#import "desktop.h"
#include <arpa/inet.h>
#include <libkrun.h>
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <signal.h>
#include <spawn.h>
#include <sys/file.h>
#include <sys/resource.h>
#include "HarborNet.h"

static int fail(const char *what, int err) {
    fprintf(stderr, "harbor-desktop: %s failed (%d)\n", what, err);
    return 1;
}

// Runs every thread as work the user is waiting for: otherwise Linux stutters while other programs keep the Mac busy.
// The libraries start threads of their own, so this is called again to find new ones.
static void raise_priority(void) {
    static NSMutableDictionary<NSNumber *, NSValue *> *raised;
    if (!raised) raised = [NSMutableDictionary new];
    NSMutableSet *gone = [NSMutableSet setWithArray:raised.allKeys];
    thread_act_array_t list;
    mach_msg_type_number_t count;
    if (task_threads(mach_task_self(), &list, &count)) return;
    for (unsigned k = 0; k < count; k++) {
        NSNumber *port = @(list[k]);
        pthread_t t = raised[port] ? NULL : pthread_from_mach_thread_np(list[k]);
        pthread_override_t o = t ? pthread_override_qos_class_start_np(t, QOS_CLASS_USER_INTERACTIVE, 0) : NULL;
        [gone removeObject:port];
        if (o) raised[port] = [NSValue valueWithPointer:o];  // keeps the port, so its number isn't used again
        else mach_port_deallocate(mach_task_self(), list[k]);
    }
    vm_deallocate(mach_task_self(), (vm_address_t)list, count * sizeof *list);
    for (NSNumber *port in gone) {
        pthread_override_qos_class_end_np(raised[port].pointerValue);
        mach_port_deallocate(mach_task_self(), port.unsignedIntValue);
        [raised removeObjectForKey:port];
    }
}

// The guest's clock stands still while the Mac sleeps. Sets it after each sleep: the clock that counts sleep has then
// gone further than the one that doesn't.
static void keep_clock(NSString *dir) {
    static uint64_t before;
    uint64_t slept = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (before && slept > before + 2 * NSEC_PER_SEC) {
        NSTask *t = [NSTask new];
        t.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
        t.arguments = @[[dir stringByAppendingPathComponent:@"ssh"], @"-n", @"root@desktop", [NSString stringWithFormat:@"date -s @%ld", time(NULL)]];
        t.standardInput = t.standardOutput = NSFileHandle.fileHandleWithNullDevice;
        t.terminationHandler = ^(NSTask *x) {};
        [t launchAndReturnError:nil];
    }
    before = slept;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        struct rlimit nofile;
        if (getrlimit(RLIMIT_NOFILE, &nofile) == 0) {
            nofile.rlim_cur = MIN(nofile.rlim_max, 65536);
            setrlimit(RLIMIT_NOFILE, &nofile);
        }
        signal(SIGPIPE, SIG_IGN);
        int cpus = 4, memory = 4096, width = 1920, height = 1200, dpi = 220, refresh = 60, net_fd = -1;
        const char *name = NULL, *dir = NULL, *kernel = NULL, *initrd = NULL, *cmdline = "", *network = NULL;
        struct ether_addr mac = {{0x5a, 0x94, 0xef, 0xe4, 0x0d, 0x01}};
        const char *disk[8], *share[8];
        bool readonly[8];
        int disks = 0, shares = 0;
        for (int i = 1; i < argc; i += 2) {
            const char *flag = argv[i], *value = i + 1 < argc ? argv[i + 1] : NULL;
            if (!value) return fail(flag, -1);
            if (!strcmp(flag, "--name")) name = value;
            else if (!strcmp(flag, "--dir")) dir = value;
            else if (!strcmp(flag, "--cpus")) cpus = atoi(value);
            else if (!strcmp(flag, "--memory")) memory = atoi(value);
            else if (!strcmp(flag, "--kernel")) kernel = value;
            else if (!strcmp(flag, "--initrd")) initrd = value;
            else if (!strcmp(flag, "--cmdline")) cmdline = value;
            else if ((!strcmp(flag, "--disk") || !strcmp(flag, "--readonly-disk")) && disks < 8) readonly[disks] = flag[2] == 'r', disk[disks++] = value;
            else if (!strcmp(flag, "--share") && shares < 8) share[shares++] = value;
            else if (!strcmp(flag, "--network")) network = value;
            else if (!strcmp(flag, "--mac")) { struct ether_addr *m = ether_aton(value); if (!m) return fail(flag, -1); mac = *m; }
            else if (!strcmp(flag, "--size")) { if (sscanf(value, "%dx%d", &width, &height) != 2) return fail(flag, -1); }
            else if (!strcmp(flag, "--dpi")) dpi = atoi(value);
            else if (!strcmp(flag, "--refresh")) refresh = atoi(value);
            else if (!strcmp(flag, "--network-fd")) net_fd = atoi(value);
            else return fail(flag, -1);
        }
        if (!name || !dir || !kernel || !disks) {
            fprintf(stderr, "usage: harbor-desktop --name NAME --dir DIR --kernel IMAGE --disk PATH [options]\n");
            return 2;
        }
        if (net_fd < 0) {
            // Two machines writing to one disk would destroy it. Held until this process ends.
            int lock = open([@(dir) stringByAppendingPathComponent:@"lock"].fileSystemRepresentation, O_RDWR | O_CREAT | O_CLOEXEC, 0600);
            if (lock < 0 || flock(lock, LOCK_EX | LOCK_NB)) return fail("already running: lock", errno);
        }
        if (network && net_fd < 0) {
            char host[64];
            snprintf(host, sizeof host, "%s", network);
            char *slash = strchr(host, '/');
            int prefix = slash ? atoi(slash + 1) : 24;
            if (slash) *slash = 0;
            char path[PATH_MAX];
            uint32_t size = sizeof path;
            if (_NSGetExecutablePath(path, &size)) return fail("path", -1);
            // When Linux restarts, this process starts over, with a new machine.
            char **restart = calloc(argc + 1, sizeof *restart);
            memcpy(restart, argv, argc * sizeof *restart);
            restart[0] = path;
            struct vm_network net = {.restart = restart, .mask = {htonl(prefix > 0 && prefix < 31 ? ~0u << (32 - prefix) : 0)}, .mac = &mac};
            if (!net.mask.s_addr || inet_pton(AF_INET, host, &net.host) != 1) return fail("--network", -1);
            if ((net_fd = vm_network_fork(net)) < 0) return fail("network", errno);
            // The VM starts over as a program of its own: Apple's frameworks don't work in a forked child.
            char fd[16];
            snprintf(fd, sizeof fd, "%d", net_fd);
            char **again = calloc(argc + 3, sizeof *again);
            memcpy(again, argv, argc * sizeof *again);
            again[argc] = "--network-fd"; again[argc + 1] = fd;
            execv(path, again);
            return fail("exec", errno);
        }
        if (net_fd >= 0) vm_network_follow(getppid());

        NSString *at = @(dir);
        const char *(^file)(NSString *) = ^(NSString *f) { return [at stringByAppendingPathComponent:f].UTF8String; };
        int clip_in, clip_out, err, port;
        if (!agent_start(&clip_in, &clip_out)) return fail("clipboard", errno);
        if (!screen_start(name, file(@"screen.sock"))) return fail("screen", errno);

        krun_init_log(2, KRUN_LOG_LEVEL_ERROR, 0, KRUN_LOG_OPTION_NO_ENV);
        int ctx = krun_create_ctx();
        if ((err = krun_set_vm_config(ctx, cpus, memory)) < 0) return fail("vm config", err);
        if ((err = krun_set_reset_exit_code(ctx, VM_RESTART)) < 0) return fail("restart", err);
        // Memory Linux frees goes back to macOS.
        if ((err = krun_set_balloon_free_page_reporting_mode(ctx, KRUN_FREE_PAGE_REPORTING_MODE_REPLACE)) < 0) return fail("free page reporting", err);
        if ((err = krun_set_gpu_options2(ctx, VIRGLRENDERER_VENUS | VIRGLRENDERER_NO_VIRGL | VIRGLRENDERER_RENDER_SERVER | VIRGLRENDERER_THREAD_SYNC | VIRGLRENDERER_USE_ASYNC_FENCE_CB, 8ull << 30)) < 0) return fail("gpu", err);
        if ((err = screen_add_devices(ctx, width, height, dpi, refresh)) < 0) return fail("screen", err);
        if ((err = krun_set_snd_device(ctx, true)) < 0) return fail("sound", err);
        for (int k = 0; k < disks; k++) {
            char id[8];
            snprintf(id, sizeof id, "disk%d", k);
            if ((err = krun_add_disk(ctx, id, disk[k], readonly[k])) < 0) return fail(disk[k], err);
        }
        if (net_fd >= 0 && (err = krun_add_net_unixgram(ctx, NULL, net_fd, mac.octet, 0, 0)) < 0) return fail("network", err);
        for (int k = 0; k < shares; k++) {
            char tag[64];
            const char *colon = strchr(share[k], ':');
            if (!colon || colon - share[k] >= (long)sizeof tag) return fail("--share", -1);
            snprintf(tag, sizeof tag, "%.*s", (int)(colon - share[k]), share[k]);
            // Simplified: each Linux user sees the Mac's files as their own, since the two don't have the same user ids.
            if ((err = krun_add_virtiofs4(ctx, tag, colon + 1, 0, false, KRUN_SEMANTICS_LINUX_SIMPLIFIED)) < 0) return fail("share", err);
        }
        if ((err = krun_set_kernel(ctx, kernel, KRUN_KERNEL_FORMAT_RAW, initrd, cmdline)) < 0) return fail("kernel", err);
        unlink(file(@"ssh.sock"));
        if ((err = krun_add_vsock_port2(ctx, 22, file(@"ssh.sock"), true)) < 0) return fail("vsock", err);
        if ((err = krun_set_console_output(ctx, file(@"console.log"))) < 0) return fail("console", err);
        if ((port = krun_add_virtio_console_multiport(ctx)) < 0) return fail("console", port);
        if ((err = krun_add_console_port_inout(ctx, port, "com.redhat.spice.0", clip_in, clip_out)) < 0) return fail("clipboard", err);
        [NSThread detachNewThreadWithBlock:^{
            for (;; sleep(1)) @autoreleasepool { raise_priority(); keep_clock(at); }
        }];
        return fail("start", krun_start_enter(ctx));  // only returns on failure
    }
}
