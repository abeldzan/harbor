// harbor-desktop: boots one Linux desktop with a screen, a GPU, sound, a network and shared folders, with libkrun. The
// process becomes the VM, starts again when Linux restarts, and exits when it powers off; the app can come and go meanwhile (see screen.m).
//
//   harbor-desktop --name NAME --dir DIR --cpus N --memory MiB --kernel IMAGE --cmdline TEXT --disk PATH
//                  [--initrd FILE] [--disk PATH]... [--readonly-disk PATH]... [--install-disk PATH]... [--share TAG:PATH]... [--links DIR]
//                  [--network HOST_IP/PREFIX] [--peers DIR] [--mac MAC] [--size WIDTHxHEIGHT] [--dpi N] [--refresh HZ]
//
// For Windows, --firmware FILE --firmware-vars FILE take the place of --kernel: UEFI firmware, and its own copy of the
// variables, which it writes to. The devices are then on a PCI bus, and there's no ssh.sock.
//
// DIR gets screen.sock (the app connects to it), ssh.sock (the guest's SSH server, on vsock port 22), and console.log.
// The disks are /dev/vda, /dev/vdb and so on, in order. What's written to an --install-disk may be lost if the Mac stops,
// which makes installing much faster: the installation then starts over. --network makes a vmnet network with the Mac at HOST_IP; macOS's
// DHCP server gives the guest the address after it. --peers is where it and the container VM's network find each other (HarborNet.h).
// The caller sets DYLD_LIBRARY_PATH to the folder of libMoltenVK.dylib, which virglrenderer loads by name.
#import "desktop.h"
#include <arpa/inet.h>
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

static bool print(void *out, KrunStr s) { return fwrite(s.data, 1, s.len, out) == s.len; }

void check(const char *what, KrunError err) {
    if (!err) return;
    static const KrunPushStrVtable vtable = KRUN_VTABLE(KrunPushStrVtable, .push = print);
    KrunVtableHandle to = KRUN_TEMP_OBJ(KRUN_PUSH_STR_TYPE_TAG, &vtable, stderr);
    fprintf(stderr, "harbor-desktop: %s failed: ", what);
    krun_error_message(err, &to);
    fputc('\n', stderr);
    exit(1);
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

static void add_network(void *devices, int fd, const uint8_t *mac) {
    if (fd < 0) return;
    KrunError err = NULL;
    KrunNetDevice net = krun_net_device_new_unixgram_fd(KRUN_STR("net"), fd, mac, 0, 0, &err);
    check("network", err);
    krun_device_manager_add(devices, net);
}

enum { FREE = 4, AVAILABLE = 6 };  // VIRTIO_BALLOON_S_MEMFREE, in Windows its standby cache included, and _AVAIL

// Linux says what it frees, but keeps files it has read for as long as it has room (Harbor's own kernel is told not to).
// What's in its balloon counts as used there, so it's only filled to have Linux drop those files, and then emptied: the
// Mac has the memory from then until Linux uses it.
static void drop_files(uint64_t ram) {
    const int64_t mb = 1 << 20, page = 4096, keep = 768 * mb, low = 512 * mb;
    int64_t target = 0, before = 0, left = 0;  // `left`: files that stayed the last time, which would again
    for (int calm = 0, waited = 0;; usleep(250000)) {
        uint64_t stats[7];
        uint32_t pages;
        if (!krun_balloon_stats(stats, 7, &pages) || stats[AVAILABLE] == UINT64_MAX || stats[FREE] == UINT64_MAX) continue;
        int64_t available = (int64_t)stats[AVAILABLE], files = available - (int64_t)stats[FREE];
        waited++;
        if (target) {
            // Full, short of memory, or at it for 15 seconds.
            if ((int64_t)pages * page < target - 64 * mb && available > low && waited < 60) continue;
            target = calm = waited = 0;
            left = INT64_MAX;
        } else {
            calm = llabs(files - before) < 16 * mb ? calm + 1 : 0;
            before = files;
            left = MIN(left, files);
            if (files < MAX(2 * keep, left + keep)) { waited = MIN(waited, 80); continue; }
            // Once it has read nothing for 5 seconds, or after a minute if it doesn't stop.
            if (waited < 80 || (calm < 20 && waited < 240)) continue;
            // What's free has to go in first, so a part of it all would drop nothing. Linux takes about 0.4 seconds of a CPU for a GB.
            target = MIN(available - keep, (int64_t)ram - 2048 * mb);
            if (target < keep) { target = waited = 0; continue; }
            waited = 0;
        }
        krun_balloon_set_target((uint32_t)(target / page));
    }
}

// Windows' balloon driver gives memory back only when asked. So this asks for what it doesn't use, except a little, and
// lets it have a lot at once as soon as it runs short of it.
static void size_balloon(uint64_t ram) {
    // Windows' driver takes 400 MB a second out of its balloon, so this has to last while a program starts: with 512 MB,
    // Edge took twice as long to open.
    const int64_t keep = 768ll << 20, low = 512ll << 20;
    const int64_t page = 4096, most = (int64_t)ram - (2ll << 30), step = 512ll << 20, burst = 2ll << 30;
    int64_t target = 0;
    for (int calm = 0;; usleep(250000)) {
        uint64_t stats[7];
        uint32_t pages;
        if (!krun_balloon_stats(stats, 7, &pages) || stats[FREE] == UINT64_MAX) continue;
        int64_t had = (int64_t)pages * page, spare = (int64_t)stats[FREE], want = target;
        if (spare < low) {
            want = MIN(target, had - burst);
            calm = 0;
        } else if (++calm > 20) {  // 5 seconds after it last ran short, or what a program is about to use would go back and forth
            want = MIN(had + spare - keep, had + step);  // a little at a time, so its cache goes gradually
        }
        want = MAX(0, MIN(want, most));
        if (llabs(want - target) >= 64ll << 20) {  // a change worth the work
            target = want;
            krun_balloon_set_target((uint32_t)(target / page));
        }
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

// Places for disks: libkrun's PCI bus has 31, and a machine that starts from firmware has 10 other devices.
enum { DISKS = 20 };

int main(int argc, char **argv) {
    @autoreleasepool {
        struct rlimit nofile;
        if (getrlimit(RLIMIT_NOFILE, &nofile) == 0) {
            nofile.rlim_cur = MIN(nofile.rlim_max, 65536);
            setrlimit(RLIMIT_NOFILE, &nofile);
        }
        signal(SIGPIPE, SIG_IGN);
        signal(SIGUSR1, SIG_IGN);  // the power button
        int cpus = 4, memory = 4096, width = 1920, height = 1200, dpi = 220, refresh = 60, net_fd = -1, direct3d = 0, linux_iso = 0, screen = 1;
        const char *name = NULL, *dir = NULL, *kernel = NULL, *firmware = NULL, *vars = NULL, *initrd = NULL, *cmdline = "", *network = NULL, *peers = NULL, *bridge = NULL, *address = NULL;
        struct ether_addr mac = {{0x5a, 0x94, 0xef, 0xe4, 0x0d, 0x01}};
        const char *disk[DISKS], *serial[DISKS] = {0}, *share[24], *links = NULL;
        bool readonly[DISKS], install[DISKS];
        int disks = 0, shares = 0;
        uint64_t drives = 0;
        for (int i = 1; i < argc; i += 2) {
            const char *flag = argv[i], *value = i + 1 < argc ? argv[i + 1] : NULL;
            if (!value) return fail(flag, -1);
            if (!strcmp(flag, "--name")) name = value;
            else if (!strcmp(flag, "--dir")) dir = value;
            else if (!strcmp(flag, "--cpus")) cpus = atoi(value);
            else if (!strcmp(flag, "--memory")) memory = atoi(value);
            else if (!strcmp(flag, "--kernel")) kernel = value;
            else if (!strcmp(flag, "--firmware")) firmware = value;
            else if (!strcmp(flag, "--firmware-vars")) vars = value;
            else if (!strcmp(flag, "--initrd")) initrd = value;
            else if (!strcmp(flag, "--cmdline")) cmdline = value;
            else if ((!strcmp(flag, "--disk") || !strcmp(flag, "--readonly-disk") || !strcmp(flag, "--install-disk")) && disks < DISKS)
                readonly[disks] = flag[2] == 'r', install[disks] = flag[2] == 'i', disk[disks++] = value;
            else if (!strcmp(flag, "--drive") && disks < DISKS && atoi(value) > 2 && atoi(value) < 64) {  // FD:SERIAL, open already: only root may
                char *path = NULL, *colon = strchr(value, ':');
                if (colon && colon[1]) serial[disks] = colon + 1;
                asprintf(&path, "/dev/fd/%d", atoi(value));
                drives |= 1ull << atoi(value);
                readonly[disks] = install[disks] = false, disk[disks++] = path;
            }
            else if (!strcmp(flag, "--share") && shares < 24) share[shares++] = value;
            else if (!strcmp(flag, "--links")) links = value;
            else if (!strcmp(flag, "--network")) network = value;
            else if (!strcmp(flag, "--peers")) peers = value;
            else if (!strcmp(flag, "--bridge")) bridge = value;
            else if (!strcmp(flag, "--address")) address = value;
            else if (!strcmp(flag, "--linux")) linux_iso = atoi(value);
            else if (!strcmp(flag, "--mac")) { struct ether_addr *m = ether_aton(value); if (!m) return fail(flag, -1); mac = *m; }
            else if (!strcmp(flag, "--size")) { if (sscanf(value, "%dx%d", &width, &height) != 2) return fail(flag, -1); }
            else if (!strcmp(flag, "--dpi")) dpi = atoi(value);
            else if (!strcmp(flag, "--refresh")) refresh = atoi(value);
            else if (!strcmp(flag, "--direct3d")) direct3d = atoi(value);
            else if (!strcmp(flag, "--screen")) screen = atoi(value);
            else if (!strcmp(flag, "--network-fd")) net_fd = atoi(value);
            else return fail(flag, -1);
        }
        if (!name || !dir || !disks || (firmware ? !vars : !kernel)) {
            fprintf(stderr, "usage: harbor-desktop --name NAME --dir DIR --kernel IMAGE | --firmware FILE --firmware-vars FILE --disk PATH [options]\n");
            return 2;
        }
        const bool windows = firmware && !linux_iso;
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
            struct vm_network net = {.restart = restart, .keep = drives, .bridge = bridge, .address = address, .traffic = [@(dir) stringByAppendingPathComponent:@"traffic"].fileSystemRepresentation, .peers = peers, .mask = {htonl(prefix > 0 && prefix < 31 ? ~0u << (32 - prefix) : 0)}, .mac = &mac};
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
        int clip_in, clip_out;
        if (!agent_start(&clip_in, &clip_out)) return fail("clipboard", errno);
        if (!screen_start(name, file(@"screen.sock"))) return fail("screen", errno);

        KrunError err = NULL;
        krun_init_log(STDERR_FILENO, KRUN_LOG_LEVEL_ERROR, KRUN_LOG_STYLE_AUTO, KRUN_LOG_OPTIONS_NO_ENV, &err);
        check("log", err);
        void *devices = firmware ? krun_pci_device_manager_new() : krun_mmio_device_manager_new();
        if (linux_iso) { krun_balloon_deflate_on_oom(); krun_gpu_is_vga(); }
        KrunBalloonDevice balloon = krun_balloon_device_new(&err);
        check("balloon", err);
        // Memory Linux frees goes back to macOS.
        krun_balloon_device_set_free_page_reporting_mode(balloon, KRUN_FREE_PAGE_REPORTING_MODE_REPLACE);
        krun_device_manager_add(devices, balloon);
        KrunRngDevice rng = krun_rng_device_new(&err);
        check("random numbers", err);
        krun_device_manager_add(devices, rng);
        static dispatch_source_t shut_down;
        shut_down = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGUSR1, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        dispatch_source_set_event_handler(shut_down, ^{ krun_press_power_button(); });
        dispatch_resume(shut_down);
        if (!windows && screen) video_start();  // Windows' driver doesn't use it, and Linux's reaches it through the graphics card
        screen_add_devices(devices, screen, windows, firmware, direct3d, width, height, dpi, refresh);
        // Windows has no driver for virtio sound, nor do all of Linux's kernels.
        void *sound = firmware ? krun_hda_device_new(&err) : krun_snd_device_new(&err);
        check("sound", err);
        krun_device_manager_add(devices, sound);
        // Linux names the card after its place, which a disk before it would change: it has more or fewer over time.
        if (linux_iso) add_network(devices, net_fd, mac.octet);
        for (int k = 0; k < disks; k++) {
            char id[21];  // Linux has it in /dev/disk/by-id: a drive keeps its own when there are more or fewer disks before it
            if (serial[k]) snprintf(id, sizeof id, "%s", serial[k]);
            else snprintf(id, sizeof id, "disk%d", k);
            KrunBlockDevice d = krun_block_device_new(KRUN_STR(id), KRUN_PATH(disk[k]), KRUN_DISK_FORMAT_RAW, &err);
            check(disk[k], err);
            krun_block_device_set_read_only(d, readonly[k]);
            if (install[k]) krun_block_device_set_sync_mode(d, KRUN_SYNC_MODE_NONE);
            krun_device_manager_add(devices, d);
        }
        if (!linux_iso) add_network(devices, net_fd, mac.octet);
        for (int k = 0; k < shares; k++) {
            const char *colon = strchr(share[k], ':');
            if (!colon) return fail("--share", -1);
            KrunFsDevice fs = krun_fs_device_new((KrunStr){share[k], (size_t)(colon - share[k])}, KRUN_PATH(colon + 1), &err);
            check("share", err);
            // Simplified: each Linux user sees the Mac's files as their own, since the two don't have the same user ids.
            krun_fs_device_set_permission_semantics(fs, KRUN_PERMISSION_SEMANTICS_LINUX_SIMPLIFIED, &err);
            check("share", err);
            krun_device_manager_add(devices, fs);
        }
        if (links) {  // The folders the Mac shares, each a link in DIR, which Harbor makes and removes while this runs.
            KrunFsDevice fs = krun_fs_device_new(KRUN_STR("Mac"), KRUN_PATH(links), &err);
            check("links", err);
            krun_fs_device_set_permission_semantics(fs, KRUN_PERMISSION_SEMANTICS_LINUX_SIMPLIFIED, &err);
            check("links", err);
            krun_fs_device_set_root_links(fs, true, &err);
            check("links", err);
            krun_device_manager_add(devices, fs);
        }
        unlink(file(@"ssh.sock"));
        if (!firmware) {  // Nothing answers in a system from an ISO, and Windows' driver waits forever for this device to reset, which libkrun's can't.
            KrunVsockDevice sockets = krun_vsock_device_new(3, 0, &err);
            check("vsock", err);
            krun_vsock_device_add_unix_port(sockets, 22, KRUN_PATH(file(@"ssh.sock")), true);
            krun_device_manager_add(devices, sockets);
        }
        int console = open(file(@"console.log"), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
        if (console < 0) return fail("console.log", errno);
        KrunConsoleBuilder ports = krun_console_device_builder();
        krun_console_builder_add_inout_port(ports, KRUN_STR(""), -1, console, &(KrunTermSize){0, 0}, &err);
        check("console", err);
        krun_console_builder_add_inout_port(ports, KRUN_STR("com.redhat.spice.0"), clip_in, clip_out, NULL, &err);
        check("clipboard", err);
        KrunConsoleDevice consoles = krun_console_builder_build(ports, &err);
        check("console", err);
        krun_device_manager_add(devices, consoles);

        KrunVmmBuilder builder = krun_vmm_builder_new();
        KrunPayload payload;
        if (firmware) {
            payload = krun_payload_load_firmware(KRUN_PATH(firmware), KRUN_STR(""), &err);
            check("firmware", err);
            krun_payload_set_firmware_vars(payload, KRUN_PATH(vars));
            krun_vmm_builder_acpi(builder, true, &err);
            check("acpi", err);
            krun_vmm_builder_add_serial_console(builder, -1, dup(console), &err);
            check("console", err);
        } else {
            payload = krun_payload_load_external(KRUN_PATH(kernel), KRUN_KERNEL_FORMAT_RAW, KRUN_PATH(initrd), KRUN_STR(cmdline), &err);
            check("kernel", err);
        }
        krun_vmm_builder_vcpus(builder, (uint8_t)cpus, &err);
        check("--cpus", err);
        krun_vmm_builder_ram_mib(builder, (uint32_t)memory, &err);
        check("--memory", err);
        krun_vmm_builder_reset_exit_code(builder, VM_RESTART);
        krun_vmm_builder_payload(builder, payload);
        krun_vmm_builder_devices(builder, devices);
        KrunVmm vm = krun_vmm_builder_build(builder, &err);
        check("vm", err);
        [NSThread detachNewThreadWithBlock:^{
            for (;; sleep(1)) @autoreleasepool {
                raise_priority();
                if (!firmware) keep_clock(at);  // nothing answers in the others
            }
        }];
        if (firmware) [NSThread detachNewThreadWithBlock:^{ windows ? size_balloon((uint64_t)memory << 20) : drop_files((uint64_t)memory << 20); }];
        // Others use what's on the Mac's network when nobody is at the Mac.
        static id awake;
        if (bridge) awake = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityIdleSystemSleepDisabled reason:@"A machine serves the network"];
        krun_vmm_run_and_exit(vm, &err);  // only returns on failure
        check("start", err);
        return 1;
    }
}
