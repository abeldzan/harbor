// harbor-mac: host.harbor.local's ports, in the VM and in Linux desktops. A firewall rule sends connections to the
// Mac's address here. This asks Harbor on the Mac, at MAC_ADDRESS:MAC_PORT, for the same port of the Mac with a line
// "PORT FROM\n" (FROM: who connected, which tells Harbor a sandbox machine), and Harbor answers one byte, 1 once it's
// connected, before both directions carry bytes. Harbor connects to the Mac's loopback, so servers that listen only on
// 127.0.0.1 or [::1] answer too. Without that answer, the connection is reset, as a closed port's would be.
//
// Usage: harbor-mac LISTEN_PORT MAC_ADDRESS MAC_PORT
// Build: static, as harbor-relay (vm/rootfs.sh), so the same file runs in every Linux desktop, Intel ones included:
// their kernel is the Mac's arm64.
#include <arpa/inet.h>
#include <linux/netfilter_ipv4.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static struct sockaddr_in harbor;

static int write_full(int fd, const void *buf, size_t n) {
    const char *p = buf;
    while (n > 0) {
        ssize_t w = write(fd, p, n);
        if (w <= 0) return -1;
        p += w;
        n -= (size_t)w;
    }
    return 0;
}

struct pipe { int from, to; };

// One direction, until it ends; then half-closes the other side, so the far end sees the end too.
static void *pass(void *arg) {
    struct pipe *p = arg;
    char buf[65536];
    ssize_t n;
    while ((n = read(p->from, buf, sizeof buf)) > 0)
        if (write_full(p->to, buf, (size_t)n)) break;
    shutdown(p->to, SHUT_WR);
    return NULL;
}

static void reset(int fd) {
    struct linger now = {1, 0};
    setsockopt(fd, SOL_SOCKET, SO_LINGER, &now, sizeof now);
}

static void *serve(void *arg) {
    int c = (int)(intptr_t)arg, mac = -1, on = 1;
    struct sockaddr_in to, from;
    socklen_t n = sizeof to, m = sizeof from;
    char ip[INET_ADDRSTRLEN], line[64], ok = 0;
    if (getsockopt(c, SOL_IP, SO_ORIGINAL_DST, &to, &n) || getpeername(c, (struct sockaddr *)&from, &m) ||
        !inet_ntop(AF_INET, &from.sin_addr, ip, sizeof ip))
        goto done;
    mac = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (mac < 0 || connect(mac, (struct sockaddr *)&harbor, sizeof harbor)) goto done;
    setsockopt(mac, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
    setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
    int len = snprintf(line, sizeof line, "%u %s\n", ntohs(to.sin_port), ip);
    if (write_full(mac, line, (size_t)len) || read(mac, &ok, 1) != 1 || ok != 1) goto done;
    pthread_t t;
    struct pipe up = {c, mac}, down = {mac, c};
    if (pthread_create(&t, NULL, pass, &up)) goto done;
    pass(&down);
    pthread_join(t, NULL);
done:
    if (ok != 1) reset(c);
    if (mac >= 0) close(mac);
    close(c);
    return NULL;
}

int main(int argc, char **argv) {
    if (argc != 4) {
        fprintf(stderr, "usage: harbor-mac LISTEN_PORT MAC_ADDRESS MAC_PORT\n");
        return 2;
    }
    signal(SIGPIPE, SIG_IGN);
    harbor = (struct sockaddr_in){.sin_family = AF_INET, .sin_port = htons((uint16_t)atoi(argv[3]))};
    if (inet_pton(AF_INET, argv[2], &harbor.sin_addr) != 1) {
        fprintf(stderr, "harbor-mac: %s isn't an IPv4 address\n", argv[2]);
        return 2;
    }
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0), on = 1;
    struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons((uint16_t)atoi(argv[1])), .sin_addr.s_addr = htonl(INADDR_ANY)};
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on);
    if (fd < 0 || bind(fd, (struct sockaddr *)&a, sizeof a) || listen(fd, 128)) {
        perror("harbor-mac");
        return 1;
    }
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_attr_setstacksize(&attr, 256 << 10);  // two 64 KiB buffers, one on each thread
    for (;;) {
        int c = accept4(fd, NULL, NULL, SOCK_CLOEXEC);
        if (c < 0) continue;
        pthread_t t;
        if (pthread_create(&t, &attr, serve, (void *)(intptr_t)c)) close(c);
    }
}
