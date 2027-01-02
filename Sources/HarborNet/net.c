#include "HarborNet.h"
#include <arpa/inet.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/un.h>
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
static _Atomic uint64_t uncounted[2], *traffic = uncounted;  // received and sent; in net.traffic once that is open

static void count_traffic(const char *path) {
    int fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0600);
    void *at = fd < 0 || ftruncate(fd, sizeof uncounted) ? MAP_FAILED : mmap(NULL, sizeof uncounted, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (at != MAP_FAILED) traffic = at;
    if (fd >= 0) close(fd);
}

// macOS passes nothing between two vmnet networks, so frames between a desktop (10.88.N.2) and the container VM's network
// (10.87.0.0/16: containers, pods and services) go straight from one's process to the other's. Each has a datagram
// socket in net.peers, named after the Mac's address on its network.
enum { CONTAINERS = 0x0a57, DESKTOPS = 0x0a58 };  // the first half of their addresses: 10.87 (VM.swift), 10.88 (Desktops.swift)
static struct vm_network own;
static int peer_fd = -1;
static uint8_t guest_mac[ETHER_ADDR_LEN];

static struct sockaddr_un peer_address(uint32_t host) {
    struct sockaddr_un a = {.sun_family = AF_UNIX};
    struct in_addr ip = {htonl(host)};
    snprintf(a.sun_path, sizeof a.sun_path, "%s/net-%s", own.peers, inet_ntoa(ip));
    return a;
}

static uint32_t address_at(const uint8_t *p) { return (uint32_t)p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3]; }

// Whether a frame of the guest's is for the other side, which then has it, unless it may not.
static bool sent_to_peer(const uint8_t *frame, size_t n) {
    const uint8_t *ip = frame + ETHER_HDR_LEN;
    if (peer_fd < 0 || n < ETHER_HDR_LEN + 20 || frame[12] != 8 || frame[13] != 0) return false;
    uint32_t from = address_at(ip + 12), to = address_at(ip + 16), host = ntohl(own.host.s_addr), mask = ntohl(own.mask.s_addr), peer;
    if (host >> 16 == DESKTOPS) {
        peer = CONTAINERS << 16 | 1;
        if (to >> 16 != CONTAINERS || to == peer) return false;
        if (from != host + 1) return true;
    } else {
        peer = (to & ~0xffu) | 1;
        if (to >> 16 != DESKTOPS || to == peer) return false;
        if ((from & mask) != (host & mask)) return true;
        // Containers answer desktops but don't open connections to them, as before there was this way.
        size_t tcp = ETHER_HDR_LEN + (ip[0] & 15) * 4;
        if (ip[9] == IPPROTO_TCP && ((ip[6] & 0x1f) || ip[7] || n < tcp + 20 || (frame[tcp + 13] & 0x12) == 0x02)) return true;
    }
    struct sockaddr_un a = peer_address(peer);
    sendto(peer_fd, frame, n, MSG_DONTWAIT, (struct sockaddr *)&a, sizeof a);  // lost if it isn't running, as on any network
    return true;
}

static void *peers_to_vm(void *arg) {
    (void)arg;
    uint8_t buf[65536];
    for (;;) {
        ssize_t n = recv(peer_fd, buf, sizeof buf, 0);
        if (n < ETHER_HDR_LEN) continue;
        memcpy(buf, guest_mac, sizeof guest_mac);
        traffic[0] += (uint64_t)n;
        send(vmnet_fd, buf, (size_t)n, 0);
    }
    return NULL;
}

static void open_peers(void) {
    struct sockaddr_un a = peer_address(ntohl(own.host.s_addr));
    int fd = socket(AF_UNIX, SOCK_DGRAM, 0), size = 4 << 20;
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, sizeof size);
    setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, sizeof size);
    unlink(a.sun_path);
    if (fd < 0 || bind(fd, (struct sockaddr *)&a, sizeof a)) {
        fprintf(stderr, "harbor: desktops and containers can't reach each other: %s: %s\n", a.sun_path, strerror(errno));
        if (fd >= 0) close(fd);
        return;
    }
    peer_fd = fd;
    pthread_t t;
    pthread_create(&t, NULL, peers_to_vm, NULL);
}

// On a network that isn't the Mac's, only the guest knows its address. It says it in each ARP packet.
static void learn_address(const uint8_t *frame, size_t n) {
    static uint32_t last;
    static uint8_t from[ETHER_ADDR_LEN];  // who said it
    const uint8_t *arp = frame + ETHER_HDR_LEN;
    if (n < ETHER_HDR_LEN + 28 || frame[12] != 8 || frame[13] != 6 || arp[2] != 8 || arp[3] != 0) return;
    // Of a machine inside it; or of the guest's own bridge, which then has the address instead of the card.
    if (last && memcmp(arp + 8, own.mac, ETHER_ADDR_LEN) && memcmp(arp + 8, from, ETHER_ADDR_LEN)) return;
    uint32_t ip = address_at(arp + 14);
    if (!ip || ip == last || ip >> 16 == 0xa9fe) return;  // 0: it asks whether an address is free. 169.254: it got none
    char part[1024], text[INET_ADDRSTRLEN + 1];
    struct in_addr a = {htonl(ip)};
    snprintf(part, sizeof part, "%s.part", own.address);
    FILE *f = fopen(part, "w");
    if (!f) return;
    bool written = fprintf(f, "%s\n", inet_ntop(AF_INET, &a, text, sizeof text)) > 0;
    if (fclose(f) == 0 && written && rename(part, own.address) == 0) {
        last = ip;
        memcpy(from, arp + 8, sizeof from);
    }
}

// macOS gives the VM the address reserved for its card only if that's what it calls itself. Some systems (netplan's) go
// by an identifier they made up: it's blanked out, and then the card's address counts. On the Mac's network too, where a
// copy of a system calls itself the same, and a router could give both one address.
static void ask_by_mac(uint8_t *frame, size_t n) {
    const uint8_t *ip = frame + ETHER_HDR_LEN;
    if (n < ETHER_HDR_LEN + 20 || frame[12] != 8 || frame[13] != 0 || ip[9] != IPPROTO_UDP) return;
    size_t udp = ETHER_HDR_LEN + (ip[0] & 15) * 4, options = udp + 8 + 240;
    if (n <= options || frame[udp + 2] != 0 || frame[udp + 3] != 67) return;
    for (size_t k = options; k + 1 < n && frame[k] != 255; k += frame[k] ? 2 + (size_t)frame[k + 1] : 1) {
        size_t size = 2 + (size_t)frame[k + 1];
        if (frame[k] != 61 || k + size > n) continue;
        if (size == 9 && frame[k + 2] == 1) return;  // Ethernet and its address
        memset(frame + k, 0, size);
        frame[udp + 6] = frame[udp + 7] = 0;  // no checksum
        return;
    }
}

static void *vmnet_from_vm(void *arg) {
    (void)arg;
    char buf[65536];
    bool known = !own.peers;
    for (;;) {
        ssize_t n = recv(vmnet_fd, buf, sizeof buf, 0);
        if (n <= 0) continue;
        traffic[1] += (uint64_t)n;
        ask_by_mac((uint8_t *)buf, (size_t)n);
        if (own.bridge && own.address) learn_address((uint8_t *)buf, (size_t)n);
        if (!known && n >= ETHER_HDR_LEN) {  // its first frame has the address that peers' frames are for
            memcpy(guest_mac, buf + ETHER_ADDR_LEN, sizeof guest_mac);
            open_peers();
            known = true;
        }
        if (sent_to_peer((uint8_t *)buf, (size_t)n)) continue;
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
        for (int k = 0; k < count; k++) {
            traffic[0] += pkts[k].vm_pkt_size;
            send(vmnet_fd, bufs[k], pkts[k].vm_pkt_size, 0);
        }
    }
}

static void forward_signal(int sig) { kill(vm_pid, sig); }

// Starts vmnet_iface on a network of the VM's own, behind the Mac.
static vmnet_return_t start_shared(struct vm_network net, dispatch_queue_t queue) {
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
    if (!network) return status;
    __block vmnet_return_t started_status = VMNET_FAILURE;
    xpc_object_t desc = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_bool(desc, vmnet_allocate_mac_address_key, false);  // the guest uses its own MAC
    dispatch_semaphore_t started = dispatch_semaphore_create(0);
    vmnet_iface = vmnet_interface_start_with_network(network, desc, queue, ^(vmnet_return_t s, xpc_object_t p) {
        (void)p;
        started_status = s;
        dispatch_semaphore_signal(started);
    });
    if (vmnet_iface) dispatch_semaphore_wait(started, DISPATCH_TIME_FOREVER);
    return started_status;
}

// Starts vmnet_iface on the network that the Mac's interface `name` is on.
static vmnet_return_t start_bridged(const char *name, dispatch_queue_t queue) {
    __block vmnet_return_t started_status = VMNET_FAILURE;
    // vmnet never answers about an interface that isn't there, such as an adapter that was unplugged.
    __block bool there = false;
    xpc_object_t shared = vmnet_copy_shared_interface_list();
    if (shared) xpc_array_apply(shared, ^bool(size_t k, xpc_object_t v) {
        (void)k;
        const char *s = xpc_string_get_string_ptr(v);
        return !(there = s && !strcmp(s, name));
    });
    if (!there) return VMNET_INVALID_ARGUMENT;
    xpc_object_t desc = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_uint64(desc, vmnet_operation_mode_key, VMNET_BRIDGED_MODE);
    xpc_dictionary_set_string(desc, vmnet_shared_interface_name_key, name);
    xpc_dictionary_set_bool(desc, vmnet_allocate_mac_address_key, false);
    dispatch_semaphore_t started = dispatch_semaphore_create(0);
    vmnet_iface = vmnet_start_interface(desc, queue, ^(vmnet_return_t s, xpc_object_t p) {
        (void)p;
        started_status = s;
        dispatch_semaphore_signal(started);
    });
    if (vmnet_iface) dispatch_semaphore_wait(started, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
    return started_status;
}

// Runs in the parent: starts the network on fd, waits for the VM to exit, stops the network, exits like the VM.
static int vmnet_serve(struct vm_network net, int fd) {
    vmnet_fd = fd;
    own = net;
    if (net.traffic) count_traffic(net.traffic);
    if (net.bridge) own.peers = NULL;  // nor does it have the address that peers know it by
    signal(SIGTERM, forward_signal);
    signal(SIGINT, forward_signal);
    signal(SIGHUP, forward_signal);
    dispatch_queue_t queue = dispatch_queue_create("harbor.vmnet", DISPATCH_QUEUE_SERIAL);
    vmnet_return_t status = net.bridge ? start_bridged(net.bridge, queue) : start_shared(net, queue);
    if (!vmnet_iface || status != VMNET_SUCCESS) {
        // 1001 on a subnet that worked before: an earlier VM on it was killed (kill -9) and macOS still holds it.
        if (net.bridge) fprintf(stderr, "harbor-vm: could not join the network %s is on (%d)\n", net.bridge, status);
        else fprintf(stderr, "harbor-vm: vmnet network failed (%d)\n", status);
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
        for (int fd = 3; fd < getdtablesize() && fd < 1024; fd++) if (fd > 63 || !(net.keep >> fd & 1)) close(fd);
        execv(net.restart[0], net.restart);
    }
    exit(code);
}
