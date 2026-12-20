#include "HarborNet.h"
#include <dispatch/dispatch.h>
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>
#include <vmnet/vmnet.h>

// The Mac side of the VM's network: a vmnet interface whose frames go to and from libkrun over a datagram pair.
// macOS keeps a network's subnet reserved when its process exits without stopping the interface (and the next start
// on it fails), and libkrun ends the process with _exit when the guest powers off, so a parent process owns the
// network and stops it once the VM (its child) exits, however it exits.
static interface_ref vmnet_iface;
static int vmnet_fd = -1;
static pid_t vm_pid;

static void *vmnet_from_vm(void *arg) {
    (void)arg;
    char buf[65536];
    for (;;) {
        ssize_t n = recv(vmnet_fd, buf, sizeof buf, 0);
        if (n <= 0) continue;
        struct iovec iov = {buf, (size_t)n};
        struct vmpktdesc pkt = {(size_t)n, &iov, 1, 0};
        int count = 1;
        vmnet_write(vmnet_iface, &pkt, &count);
    }
    return NULL;
}

static void vmnet_to_vm(void) {
    enum { batch = 32 };
    static char bufs[batch][65536];
    struct iovec iov[batch];
    struct vmpktdesc pkts[batch];
    for (;;) {
        for (int k = 0; k < batch; k++) {
            iov[k] = (struct iovec){bufs[k], sizeof bufs[k]};
            pkts[k] = (struct vmpktdesc){sizeof bufs[k], &iov[k], 1, 0};
        }
        int count = batch;
        if (vmnet_read(vmnet_iface, pkts, &count) != VMNET_SUCCESS || count == 0) return;
        for (int k = 0; k < count; k++) send(vmnet_fd, bufs[k], pkts[k].vm_pkt_size, 0);
    }
}

static void forward_signal(int sig) { kill(vm_pid, sig); }

// Runs in the parent: starts the network on fd, waits for the VM to exit, stops the network, exits like the VM.
static int vmnet_serve(struct vm_network net, int fd) {
    vmnet_fd = fd;
    signal(SIGTERM, forward_signal);
    signal(SIGINT, forward_signal);
    signal(SIGHUP, forward_signal);
    vmnet_return_t status;
    vmnet_network_configuration_ref config = vmnet_network_configuration_create(VMNET_SHARED_MODE, &status);
    if (config && vmnet_network_configuration_set_ipv4_subnet(config, &net.host, &net.mask) == VMNET_SUCCESS) {
        if (net.mac) {
            struct in_addr guest = {htonl(ntohl(net.host.s_addr) + 1)};
            vmnet_network_configuration_add_dhcp_reservation(config, net.mac, &guest);
        } else {
            vmnet_network_configuration_disable_dhcp(config);       // the guest's address is static
            vmnet_network_configuration_disable_dns_proxy(config);  // Harbor's DNS server answers on the Mac's address
        }
    }
    vmnet_network_ref network = config ? vmnet_network_create(config, &status) : NULL;
    __block vmnet_return_t started_status = VMNET_FAILURE;
    dispatch_queue_t queue = dispatch_queue_create("harbor.vmnet", DISPATCH_QUEUE_SERIAL);
    if (network) {
        xpc_object_t desc = xpc_dictionary_create(NULL, NULL, 0);
        xpc_dictionary_set_bool(desc, vmnet_allocate_mac_address_key, false);  // the guest uses its own MAC
        dispatch_semaphore_t started = dispatch_semaphore_create(0);
        vmnet_iface = vmnet_interface_start_with_network(network, desc, queue, ^(vmnet_return_t s, xpc_object_t p) {
            (void)p;
            started_status = s;
            dispatch_semaphore_signal(started);
        });
        if (vmnet_iface) dispatch_semaphore_wait(started, DISPATCH_TIME_FOREVER);
    }
    if (!vmnet_iface || started_status != VMNET_SUCCESS) {
        // 1001 on a subnet that worked before: an earlier VM on it was killed (kill -9) and macOS still holds it.
        fprintf(stderr, "harbor-vm: vmnet network failed (%d)\n", network ? started_status : status);
        kill(vm_pid, SIGKILL);
        waitpid(vm_pid, NULL, 0);
        return 3;
    }
    vmnet_interface_set_event_callback(vmnet_iface, VMNET_INTERFACE_PACKETS_AVAILABLE, queue,
                                       ^(interface_event_t e, xpc_object_t ev) { (void)e; (void)ev; vmnet_to_vm(); });
    pthread_t t;
    pthread_create(&t, NULL, vmnet_from_vm, NULL);
    int wstatus = 0;
    while (waitpid(vm_pid, &wstatus, 0) < 0 && errno == EINTR) {}
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    vmnet_stop_interface(vmnet_iface, dispatch_queue_create("harbor.vmnet.stop", NULL), ^(vmnet_return_t s) {
        (void)s;
        dispatch_semaphore_signal(done);
    });
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    return WIFEXITED(wstatus) ? WEXITSTATUS(wstatus) : 128 + WTERMSIG(wstatus);
}

// In the VM process: libkrun keeps running if the parent dies (no network then), so follow it.
static void *follow_parent(void *arg) {
    pid_t parent = (pid_t)(intptr_t)arg;
    while (getppid() == parent) sleep(1);
    _exit(1);
}

void vm_network_follow(pid_t parent) {
    pthread_t t;
    pthread_create(&t, NULL, follow_parent, (void *)(intptr_t)parent);
}

static void power_button(int signal) { kill(vm_pid, signal); }

int vm_network_fork(struct vm_network net) {
    int pair[2];
    if (socketpair(AF_UNIX, SOCK_DGRAM, 0, pair)) return -1;
    int size = 4 << 20;
    for (int k = 0; k < 2; k++) {
        setsockopt(pair[k], SOL_SOCKET, SO_SNDBUF, &size, sizeof size);
        setsockopt(pair[k], SOL_SOCKET, SO_RCVBUF, &size, sizeof size);
    }
    if ((vm_pid = fork()) < 0) return -1;
    if (!vm_pid) {
        close(pair[0]);
        return pair[1];
    }
    close(pair[1]);
    signal(SIGUSR1, power_button);
    int code = vmnet_serve(net, pair[0]);
    if (code == VM_RESTART && net.restart) {
        for (int fd = 3; fd < getdtablesize() && fd < 1024; fd++) close(fd);
        execv(net.restart[0], net.restart);
    }
    exit(code);
}
