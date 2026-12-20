// harbor-vm: boots Harbor's Linux microVM with libkrun. The process becomes the VM and exits when it powers off.
//
//   harbor-vm --cpus N --memory MiB --root IMAGE --disk PATH [--kernel IMAGE]
//             [--vmnet HOST_IP/PREFIX] [--vsock PORT:PATH]... [--vsock-connect PORT:PATH]... [--share TAG:PATH]...
//             [--console LOG] -- COMMAND [ARGS...]
//
// --kernel boots a raw arm64 Image instead of libkrunfw's (which lacks the netfilter matches Docker needs).
// --vmnet creates a vmnet network (shared mode: NAT to the internet, reachable from the Mac) with the Mac at
// HOST_IP, and bridges it to the VM's eth0; the guest gets HOST_IP+1, passed as HARBOR_IP/HARBOR_GATEWAY.
// Without it, guest sockets go through libkrun's socket passthrough.
// --root is the read-only root filesystem (erofs), /dev/vda; --disk the writable data disk, /dev/vdb.
// --vsock makes a guest vsock port reachable at a Unix socket here; --vsock-connect the other way: a guest connection
// to the host's vsock PORT connects to the Unix socket at PATH here (the SSH agent).
// --share exposes a Mac folder over virtiofs; the guest mounts it by TAG.
// libkrun loads libkrunfw by bare name, so the caller sets DYLD_LIBRARY_PATH to the folder that holds it.
#include <libkrun.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <arpa/inet.h>
#include <errno.h>
#include <unistd.h>
#include <sys/resource.h>
#include "HarborNet.h"

// libkrun calls are adjusted by libHarborVMHooks.dylib (Sources/HarborVMHooks), which Harbor inserts at launch.

static int fail(const char *what, int err) {
    fprintf(stderr, "harbor-vm: %s failed (%d)\n", what, err);
    return 1;
}

int main(int argc, char **argv) {
    // libkrun keeps the socket of each closed vsock connection for 5 s before its reaper frees it, so a burst of
    // connections (a load test against a published port) ran out of descriptors at ~2,400 and every new one failed.
    struct rlimit nofile;
    if (getrlimit(RLIMIT_NOFILE, &nofile) == 0) {
        nofile.rlim_cur = nofile.rlim_max < 65536 ? nofile.rlim_max : 65536;
        setrlimit(RLIMIT_NOFILE, &nofile);
    }
    int cpus = 2, memory = 2048;
    const char *root = NULL, *disk = NULL, *kernel = NULL, *vmnet = NULL, *console = NULL;
    const char *vsock[8], *share[8];
    bool outward[8];
    int nvsock = 0, nshare = 0, i = 1;
    for (; i < argc && strcmp(argv[i], "--"); i++) {
        const char *flag = argv[i], *value = i + 1 < argc ? argv[i + 1] : NULL;
        if (!value) return fail(flag, -1);
        if (!strcmp(flag, "--cpus")) cpus = atoi(value);
        else if (!strcmp(flag, "--memory")) memory = atoi(value);
        else if (!strcmp(flag, "--disk")) disk = value;
        else if (!strcmp(flag, "--kernel")) kernel = value;
        else if (!strcmp(flag, "--root")) root = value;
        else if (!strcmp(flag, "--vmnet")) vmnet = value;
        else if (!strcmp(flag, "--console")) console = value;
        else if (!strcmp(flag, "--vsock") && nvsock < 8) outward[nvsock] = false, vsock[nvsock++] = value;
        else if (!strcmp(flag, "--vsock-connect") && nvsock < 8) outward[nvsock] = true, vsock[nvsock++] = value;
        else if (!strcmp(flag, "--share") && nshare < 8) share[nshare++] = value;
        else return fail(flag, -1);
        i++;
    }
    if (!root || !disk || i + 1 >= argc) {
        fprintf(stderr, "usage: harbor-vm --root IMAGE --disk PATH [options] -- COMMAND [ARGS...]\n");
        return 2;
    }
    char **command = &argv[i + 1];

    char guest_env[64] = "HARBOR_IP=", gateway_env[64] = "HARBOR_GATEWAY=";
    int vmnet_vm_fd = -1;
    if (vmnet) {
        char host[64], guest[INET_ADDRSTRLEN];
        snprintf(host, sizeof host, "%s", vmnet);
        char *slash = strchr(host, '/');
        int prefix = slash ? atoi(slash + 1) : 24;
        if (slash) *slash = 0;
        struct in_addr addr, mask = {htonl(prefix > 0 && prefix < 31 ? ~0u << (32 - prefix) : 0)};
        if (!mask.s_addr || inet_pton(AF_INET, host, &addr) != 1) return fail("--vmnet", -1);
        struct in_addr guest_addr = {htonl(ntohl(addr.s_addr) + 1)};
        inet_ntop(AF_INET, &guest_addr, guest, sizeof guest);
        snprintf(guest_env + 10, sizeof guest_env - 10, "%s/%d", guest, prefix);
        snprintf(gateway_env + 15, sizeof gateway_env - 15, "%s", host);
        // Fork while still single-threaded: the parent owns the network, the child becomes the VM.
        pid_t parent = getpid();
        if ((vmnet_vm_fd = vm_network_fork((struct vm_network){addr, mask, NULL})) < 0) return fail("network", errno);
        vm_network_follow(parent);
    }

    int err, ctx = krun_create_ctx();
    krun_set_log_level(KRUN_LOG_LEVEL_ERROR);
    if ((err = krun_set_vm_config(ctx, cpus, memory))) return fail("vm config", err);
    // Give memory the guest frees back to macOS (the default mode keeps pages the guest wrote to).
    if ((err = krun_set_balloon_free_page_reporting_mode(ctx, KRUN_FREE_PAGE_REPORTING_MODE_REPLACE)))
        return fail("free page reporting", err);
    // libkrun's own command line; init.krun comes from the virtiofs root libkrun provides.
    // Memory macOS counts against Harbor: slabs of at least 16 KiB (one Mac page, so small kernel allocations don't
    // pin scattered pages of free memory), no 64 MiB bounce buffer (virtio needs none), no per-cgroup accounting of
    // kernel memory; and fewer wakeups of idle vCPUs. Hash tables sized for a container VM, not for its RAM (the
    // kernel zeroes 28 MB of them at 12 GiB). RAM mapped in blocks, not 4 KiB pages (24 MB of page tables at 12 GiB):
    // read-only kernel memory stays read-only, only its aliases outside the kernel image (BPF programs; there are no
    // modules) stay writable.
    const char *cmdline = "reboot=k panic=-1 panic_print=0 nomodule console=hvc0 rootfstype=virtiofs rw quiet no-kvmapf "
                          "slab_min_order=2 swiotlb=noforce cgroup.memory=nokmem,nosocket workqueue.power_efficient=1 "
                          "dhash_entries=131072 ihash_entries=65536 thash_entries=16384 uhash_entries=1024 "
                          "rodata=noalias init=/init.krun";
    if (kernel && (err = krun_set_kernel(ctx, kernel, KRUN_KERNEL_FORMAT_RAW, NULL, cmdline))) return fail("kernel", err);
    if ((err = krun_add_disk(ctx, "root", root, true))) return fail("root", err);
    if ((err = krun_add_disk(ctx, "data", disk, false))) return fail("disk", err);
    if ((err = krun_set_root_disk_remount(ctx, "/dev/vda", "erofs", "ro"))) return fail("root disk", err);
    if (vmnet) {
        // No offloads: vmnet gets plain frames, as large as the MTU.
        uint8_t mac[6] = {0x5a, 0x94, 0xef, 0xe4, 0x0c, 0xee};
        if ((err = krun_add_net_unixgram(ctx, NULL, vmnet_vm_fd, mac, 0, 0))) return fail("net", err);
    }
    for (int v = 0; v < nvsock; v++) {
        char *colon = strchr(vsock[v], ':');
        if (!colon) return fail("vsock", -1);
        if ((err = krun_add_vsock_port2(ctx, (uint32_t)atoi(vsock[v]), colon + 1, !outward[v]))) return fail("vsock", err);
    }
    for (int v = 0; v < nshare; v++) {
        char tag[64];
        const char *colon = strchr(share[v], ':');
        if (!colon || colon - share[v] >= (long)sizeof tag) return fail("share", -1);
        snprintf(tag, sizeof tag, "%.*s", (int)(colon - share[v]), share[v]);
        if ((err = krun_add_virtiofs(ctx, tag, colon + 1))) return fail("share", err);
    }
    if (console && (err = krun_set_console_output(ctx, console))) return fail("console", err);
    if ((err = krun_set_workdir(ctx, "/"))) return fail("workdir", err);
    const char *env[] = {"PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", "HOME=/root",
                         vmnet ? guest_env : NULL, gateway_env, NULL};
    if ((err = krun_set_exec(ctx, command[0], (const char *const *)&command[1], env))) return fail("exec", err);
    err = krun_start_enter(ctx);  // only returns on failure
    return fail("start", err);
}
