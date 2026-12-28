// harbor-vm: boots Harbor's Linux microVM with libkrun. The process becomes the VM and exits when it powers off.
//
//   harbor-vm --cpus N --memory MiB --kernel IMAGE --root IMAGE --disk PATH
//             [--vmnet HOST_IP/PREFIX] [--peers DIR] [--vsock PORT:PATH]... [--vsock-connect PORT:PATH]... [--share TAG:PATH]...
//             [--console LOG] -- COMMAND [ARGS...]
//
// --kernel is a raw arm64 Image. It runs COMMAND, from --root, as its init.
// --vmnet creates a vmnet network (shared mode: NAT to the internet, reachable from the Mac) with the Mac at
// HOST_IP, and bridges it to the VM's eth0; the guest gets HOST_IP+1, passed as HARBOR_IP/HARBOR_GATEWAY.
// --peers is where the desktops' networks and this one find each other (HarborNet.h).
// --root is the read-only root filesystem (erofs), /dev/vda; --disk the writable data disk, /dev/vdb.
// --vsock makes a guest vsock port reachable at a Unix socket here; --vsock-connect the other way: a guest connection
// to the host's vsock PORT connects to the Unix socket at PATH here (the SSH agent).
// --share exposes a Mac folder over virtiofs; the guest mounts it by TAG.
#include <libkrun.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/resource.h>
#include "HarborNet.h"

// libkrun calls are adjusted by libHarborVMHooks.dylib (Sources/HarborVMHooks), which Harbor inserts at launch.

static int fail(const char *what, int err) {
    fprintf(stderr, "harbor-vm: %s failed (%d)\n", what, err);
    return 1;
}

static bool print(void *out, KrunStr s) { return fwrite(s.data, 1, s.len, out) == s.len; }

// Ends the process if the last libkrun call, which was about `what`, failed.
static void check(const char *what, KrunError err) {
    if (!err) return;
    static const KrunPushStrVtable vtable = KRUN_VTABLE(KrunPushStrVtable, .drop = NULL, .push = print);
    KrunVtableHandle to = KRUN_TEMP_OBJ(KRUN_PUSH_STR_TYPE_TAG, &vtable, stderr);
    fprintf(stderr, "harbor-vm: %s failed: ", what);
    krun_error_message(err, &to);
    fputc('\n', stderr);
    exit(1);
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
    const char *root = NULL, *disk = NULL, *kernel = NULL, *vmnet = NULL, *peers = NULL, *console = NULL;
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
        else if (!strcmp(flag, "--peers")) peers = value;
        else if (!strcmp(flag, "--console")) console = value;
        else if (!strcmp(flag, "--vsock") && nvsock < 8) outward[nvsock] = false, vsock[nvsock++] = value;
        else if (!strcmp(flag, "--vsock-connect") && nvsock < 8) outward[nvsock] = true, vsock[nvsock++] = value;
        else if (!strcmp(flag, "--share") && nshare < 8) share[nshare++] = value;
        else return fail(flag, -1);
        i++;
    }
    if (!kernel || !root || !disk || i + 1 >= argc) {
        fprintf(stderr, "usage: harbor-vm --kernel IMAGE --root IMAGE --disk PATH [options] -- COMMAND [ARGS...]\n");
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
        if ((vmnet_vm_fd = vm_network_fork((struct vm_network){.host = addr, .mask = mask, .peers = peers})) < 0) return fail("network", errno);
        vm_network_follow(parent);
    }

    KrunError err = NULL;
    krun_init_log(STDERR_FILENO, KRUN_LOG_LEVEL_ERROR, KRUN_LOG_STYLE_AUTO, KRUN_LOG_OPTIONS_NO_ENV, &err);
    check("log", err);
    // The kernel mounts the root itself and runs the command, with what it doesn't know of this as its environment.
    // Memory macOS counts against Harbor: slabs of at least 16 KiB (one Mac page, so small kernel allocations don't
    // pin scattered pages of free memory), no 64 MiB bounce buffer (virtio needs none), no per-cgroup accounting of
    // kernel memory; and fewer wakeups of idle vCPUs. Hash tables sized for a container VM, not for its RAM (the
    // kernel zeroes 28 MB of them at 12 GiB). RAM mapped in blocks, not 4 KiB pages (24 MB of page tables at 12 GiB):
    // read-only kernel memory stays read-only, only its aliases outside the kernel image (BPF programs; there are no
    // modules) stay writable.
    char cmdline[2048];
    int n = snprintf(cmdline, sizeof cmdline,
                          "reboot=k panic=-1 panic_print=0 nomodule console=hvc0 root=/dev/vda rootfstype=erofs ro quiet "
                          "slab_min_order=2 swiotlb=noforce cgroup.memory=nokmem,nosocket workqueue.power_efficient=1 "
                          "dhash_entries=131072 ihash_entries=65536 thash_entries=16384 uhash_entries=1024 "
                          "rodata=noalias HOME=/root PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin "
                          "%s %s init=%s --", vmnet ? guest_env : "", vmnet ? gateway_env : "", command[0]);
    // Quoted: the Mac's paths can have spaces.
    for (char **a = command + 1; *a && n < (int)sizeof cmdline; a++) n += snprintf(cmdline + n, sizeof cmdline - n, " \"%s\"", *a);
    if (n >= (int)sizeof cmdline) return fail("command line", E2BIG);
    KrunPayload payload = krun_payload_load_external(KRUN_PATH(kernel), KRUN_KERNEL_FORMAT_RAW, KRUN_PATH(NULL), KRUN_STR(cmdline), &err);
    check("kernel", err);

    KrunMmioDeviceManager devices = krun_mmio_device_manager_new();
    // Give memory the guest frees back to macOS (the default mode keeps pages the guest wrote to).
    KrunBalloonDevice balloon = krun_balloon_device_new(&err);
    check("balloon", err);
    krun_balloon_device_set_free_page_reporting_mode(balloon, KRUN_FREE_PAGE_REPORTING_MODE_REPLACE);
    krun_device_manager_add(devices, balloon);
    KrunRngDevice rng = krun_rng_device_new(&err);
    check("rng", err);
    krun_device_manager_add(devices, rng);
    // In this order: /dev/vda, /dev/vdb.
    KrunBlockDevice disks[2] = {krun_block_device_new(KRUN_STR("root"), KRUN_PATH(root), KRUN_DISK_FORMAT_RAW, &err)};
    check("root", err);
    krun_block_device_set_read_only(disks[0], true);
    disks[1] = krun_block_device_new(KRUN_STR("data"), KRUN_PATH(disk), KRUN_DISK_FORMAT_RAW, &err);
    check("disk", err);
    for (int d = 0; d < 2; d++) krun_device_manager_add(devices, disks[d]);
    if (vmnet) {
        // No offloads: vmnet gets plain frames, as large as the MTU.
        uint8_t mac[6] = {0x5a, 0x94, 0xef, 0xe4, 0x0c, 0xee};
        KrunNetDevice net = krun_net_device_new_unixgram_fd(KRUN_STR("net"), vmnet_vm_fd, mac, 0, 0, &err);
        check("net", err);
        krun_device_manager_add(devices, net);
    }
    KrunVsockDevice sockets = krun_vsock_device_new(3, 0, &err);
    check("vsock", err);
    for (int v = 0; v < nvsock; v++) {
        char *colon = strchr(vsock[v], ':');
        if (!colon) return fail("vsock", -1);
        krun_vsock_device_add_unix_port(sockets, (uint32_t)atoi(vsock[v]), KRUN_PATH(colon + 1), !outward[v]);
    }
    krun_device_manager_add(devices, sockets);
    for (int v = 0; v < nshare; v++) {
        const char *colon = strchr(share[v], ':');
        if (!colon) return fail("share", -1);
        KrunFsDevice fs = krun_fs_device_new((KrunStr){share[v], (size_t)(colon - share[v])}, KRUN_PATH(colon + 1), &err);
        check("share", err);
        krun_device_manager_add(devices, fs);
    }
    KrunConsoleBuilder ports = krun_console_device_builder();
    int log = console ? open(console, O_WRONLY | O_CREAT | O_TRUNC, 0644) : STDOUT_FILENO;
    if (log < 0) return fail("console", errno);
    krun_console_builder_add_inout_port(ports, KRUN_STR(""), -1, log, &(KrunTermSize){0, 0}, &err);
    check("console", err);
    KrunConsoleDevice hvc = krun_console_builder_build(ports, &err);
    check("console", err);
    krun_device_manager_add(devices, hvc);

    KrunVmmBuilder vm = krun_vmm_builder_new();
    krun_vmm_builder_vcpus(vm, (uint8_t)cpus, &err);
    check("CPUs", err);
    krun_vmm_builder_ram_mib(vm, (uint32_t)memory, &err);
    check("memory", err);
    krun_vmm_builder_payload(vm, payload);
    krun_vmm_builder_devices(vm, devices);
    KrunVmm vmm = krun_vmm_builder_build(vm, &err);
    check("VM", err);
    krun_vmm_run_and_exit(vmm, &err);  // only returns on failure
    check("start", err);
    return 1;
}
