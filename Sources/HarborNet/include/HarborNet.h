// A VM's network on the Mac: a vmnet interface (shared mode: NAT to the internet, reachable from the Mac).
#pragma once
#include <net/ethernet.h>
#include <netinet/in.h>

/// The exit code of a VM whose system asked to be restarted.
#define VM_RESTART 75

struct vm_network {
    struct in_addr host, mask;  // the Mac's address on the network
    const struct ether_addr *mac;  // if set, macOS's DHCP and DNS servers serve the network, and give this MAC the address after the Mac's
    const char *peers;  // if set, a folder of sockets through which the container VM's network and the desktops' reach each other
    char *const *restart;  // if set, the command this process becomes when the VM exits with VM_RESTART
};

/// Forks, so call it while the process has one thread. In the child, which becomes the VM, returns a datagram socket
/// that carries the VM's frames. The parent owns the network: it exits, with the child's code, once the child has.
/// Returns -1 (with errno) if it couldn't fork.
int vm_network_fork(struct vm_network net);
/// Ends this process when `parent`, which owns its network, is gone.
void vm_network_follow(pid_t parent);
