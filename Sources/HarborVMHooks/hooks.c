// Adjusts libkrun's system calls in harbor-vm. Harbor loads this with DYLD_INSERT_LIBRARIES: dyld honors __interpose
// sections only in libraries, not in the main executable.
#include <sys/socket.h>

// libkrun's vsock proxy writes the guest's bytes into the Unix socket accepted on relay.sock. A macOS Unix socket's
// send buffer is 8 KiB by default and the sender's buffer is the window, so each 64 KiB vsock packet took many
// sendto calls on libkrun's single event thread: port forwards ran at 0.8 GB/s, 2.2 GB/s with this.
static int harbor_accept(int fd, struct sockaddr *addr, socklen_t *len) {
    int c = accept(fd, addr, len);
    int size = 4 << 20;
    if (c >= 0) setsockopt(c, SOL_SOCKET, SO_SNDBUF, &size, sizeof size);
    return c;
}

// libkrun listens on relay.sock with a backlog of 5, so a sixth connection arriving at once (a browser, a load
// test) was refused and the Mac side reset its client.
static int harbor_listen(int fd, int backlog) {
    return listen(fd, backlog < SOMAXCONN ? SOMAXCONN : backlog);
}

__attribute__((used, section("__DATA,__interpose"))) static const struct { const void *replacement, *replacee; } hooks[] = {
    {(const void *)harbor_accept, (const void *)accept},
    {(const void *)harbor_listen, (const void *)listen},
};
