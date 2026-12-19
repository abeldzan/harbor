// harbor-relay: the guest end of every connection from the Mac (Docker socket, published ports, API calls, shell
// commands). It listens on vsock port 2377. Each connection starts with a line naming the target:
// "unix:/var/run/docker.sock", "tcp:10.87.1.2:80", "dgram:127.0.0.1:53" (UDP), or "sh:COMMAND" (run with stdin, stdout and
// stderr connected).
// After it, both directions carry frames (4-byte big-endian length, then data); an empty frame ends a direction:
// from the Mac it half-closes the target, from here it says the target is done. The Mac then closes the connection,
// and only then does this end close it. Two libkrun quirks make it so: its vsock proxy drops a connection that the
// Mac half-closes, and spins a CPU core for seconds on one that the guest closes first. (macOS keeps apps off the
// VM's IP addresses unless the user grants Local Network access, which vsock doesn't need.)
//
// Build (static, in the VM): docker run --rm -i alpine sh -c 'apk add -q gcc musl-dev linux-headers >/dev/null &&
//   cat > r.c && gcc -static -O2 -o r r.c && strip r && cat r' < harbor-relay.c > harbor-relay
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/vm_sockets.h>
#include <netdb.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <semaphore.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHUNK 65536

static int read_full(int fd, void *buf, size_t n) {
    char *p = buf;
    while (n > 0) {
        ssize_t r = read(fd, p, n);
        if (r <= 0) return -1;
        p += r;
        n -= (size_t)r;
    }
    return 0;
}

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

// The first line, up to 1 MiB (shell commands can be long); NULL if the connection ends first. Peeks, then takes
// exactly through the newline: what follows is the Mac's frames.
static char *read_line(int fd) {
    size_t cap = 4096, n = 0;
    char *line = malloc(cap);
    for (;;) {
        if (n == cap) {
            if (cap >= 1 << 20) break;
            line = realloc(line, cap *= 2);
        }
        ssize_t r = recv(fd, line + n, cap - n, MSG_PEEK);
        if (r <= 0) break;
        char *nl = memchr(line + n, '\n', (size_t)r);
        size_t take = nl ? (size_t)(nl - (line + n)) + 1 : (size_t)r;
        if (read_full(fd, line + n, take)) break;
        n += take;
        if (nl) {
            line[n - 1] = 0;
            return line;
        }
    }
    free(line);
    return NULL;
}

// Connects to the target; for "sh:" also returns the command's pid.
static int dial(const char *spec, pid_t *pid, int *dgram) {
    if (!strncmp(spec, "unix:", 5)) {
        int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
        struct sockaddr_un a = {.sun_family = AF_UNIX};
        if (strlen(spec + 5) >= sizeof a.sun_path) return -1;
        strcpy(a.sun_path, spec + 5);
        if (fd >= 0 && connect(fd, (struct sockaddr *)&a, sizeof a) == 0) return fd;
        if (fd >= 0) close(fd);
        return -1;
    }
    // dgram: a connected UDP socket, so each frame is one datagram both ways (a published UDP port, see UDPRelay).
    int udp = !strncmp(spec, "dgram:", 6);
    if (udp || !strncmp(spec, "tcp:", 4)) {
        const char *hostport = spec + (udp ? 6 : 4);
        char host[256];
        if (strlen(hostport) >= sizeof host) return -1;
        strcpy(host, hostport);
        char *colon = strrchr(host, ':');
        if (!colon) return -1;
        *colon = 0;
        int type = udp ? SOCK_DGRAM : SOCK_STREAM;
        struct addrinfo hints = {.ai_socktype = type}, *res;
        if (getaddrinfo(host, colon + 1, &hints, &res)) return -1;
        int fd = socket(res->ai_family, type | SOCK_CLOEXEC, 0);
        int ok = fd >= 0 && connect(fd, res->ai_addr, res->ai_addrlen) == 0;
        freeaddrinfo(res);
        if (ok) {
            int on = 1;
            if (!udp) setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
            *dgram = udp;
            return fd;
        }
        if (fd >= 0) close(fd);
        return -1;
    }
    if (!strncmp(spec, "sh:", 3)) {
        int sv[2];
        if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, sv)) return -1;
        *pid = fork();
        if (*pid == 0) {
            setsid();
            dup2(sv[1], 0);
            dup2(sv[1], 1);
            dup2(sv[1], 2);
            close(sv[0]);
            close(sv[1]);
            signal(SIGPIPE, SIG_DFL);
            execl("/bin/sh", "sh", "-c", spec + 3, (char *)NULL);
            _exit(127);
        }
        close(sv[1]);
        if (*pid < 0) {
            close(sv[0]);
            return -1;
        }
        return sv[0];
    }
    return -1;
}

// Threads are reused: creating two per connection (and unmapping their stacks, which flushes TLBs on every
// vCPU) cost more guest CPU than the relaying itself.
struct task {
    void *(*fn)(void *);
    void *arg;
    struct task *next;
};
static pthread_mutex_t pool_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t pool_cv = PTHREAD_COND_INITIALIZER;
static struct task *queue_head, *queue_tail;
static int idle, queued;
static pthread_attr_t thread_attr;

static void *worker(void *unused) {
    (void)unused;
    pthread_mutex_lock(&pool_mu);
    for (;;) {
        while (!queue_head) {
            if (idle >= 64) {  // enough spares
                pthread_mutex_unlock(&pool_mu);
                return NULL;
            }
            idle++;
            pthread_cond_wait(&pool_cv, &pool_mu);
            idle--;
        }
        struct task *t = queue_head;
        queue_head = t->next;
        if (!queue_head) queue_tail = NULL;
        queued--;
        pthread_mutex_unlock(&pool_mu);
        t->fn(t->arg);
        free(t);
        pthread_mutex_lock(&pool_mu);
    }
}

// Runs fn(arg) on its own thread: an idle one, else a new one (every queued task always has a thread coming).
static int spawn(void *(*fn)(void *), void *arg) {
    struct task *t = malloc(sizeof *t);
    if (!t) return -1;
    *t = (struct task){fn, arg, NULL};
    pthread_mutex_lock(&pool_mu);
    if (queue_tail) queue_tail->next = t;
    else queue_head = t;
    queue_tail = t;
    queued++;
    if (idle >= queued) {
        pthread_cond_signal(&pool_cv);
    } else {
        pthread_t th;
        pthread_create(&th, &thread_attr, worker, NULL);  // if that fails, the next thread to finish takes it
    }
    pthread_mutex_unlock(&pool_mu);
    return 0;
}

struct conn {
    int vsock, target;
    int dgram;    // UDP: each frame is one datagram after a 0 byte, so an empty one isn't the empty frame
    int closing;  // set before upstream shuts the target: a shut UDP socket then reads as empty datagrams forever
    pid_t pid;
    sem_t upstream_done;
};

// Mac -> target. An empty frame half-closes the target, then this waits for the Mac to close the connection.
// The Mac closing without one (it gave up) closes the target both ways and stops the command.
static void *upstream(void *arg) {
    struct conn *c = arg;
    char *buf = malloc(CHUNK);
    int ended = 0;
    for (;;) {
        uint32_t len;
        if (read_full(c->vsock, &len, 4)) break;
        len = ntohl(len);
        if (len > CHUNK) break;
        if (len == 0) {
            if (!ended) shutdown(c->target, SHUT_WR);
            ended = 1;
            continue;
        }
        if (read_full(c->vsock, buf, len)) break;
        if (ended) continue;
        if (c->dgram) send(c->target, buf + 1, len - 1, 0);  // write_full would skip an empty datagram
        else write_full(c->target, buf, len);
    }
    __atomic_store_n(&c->closing, 1, __ATOMIC_SEQ_CST);
    shutdown(c->target, SHUT_RDWR);
    if (c->pid > 0) kill(-c->pid, SIGTERM);
    free(buf);
    sem_post(&c->upstream_done);
    return NULL;
}

// Target -> Mac, framed, until the target closes (or, for a command, it exits and its output is drained: a
// background process it started may hold the output open forever).
static void downstream(struct conn *c) {
    char *buf = malloc(4 + CHUNK);
    int exited = 0;
    for (;;) {
        if (c->pid > 0 && !exited) {
            struct pollfd p = {.fd = c->target, .events = POLLIN};
            if (poll(&p, 1, 200) == 0) {
                if (waitpid(c->pid, NULL, WNOHANG) == c->pid) {
                    exited = 1;
                    fcntl(c->target, F_SETFL, O_NONBLOCK);
                }
                continue;
            }
        }
        if (c->dgram) {
            ssize_t r = recv(c->target, buf + 5, CHUNK - 5, 0);
            if (r < 0 || (r == 0 && __atomic_load_n(&c->closing, __ATOMIC_SEQ_CST))) break;
            uint32_t len = htonl((uint32_t)r + 1);
            memcpy(buf, &len, 4);
            buf[4] = 0;
            if (write_full(c->vsock, buf, 5 + (size_t)r)) break;
            continue;
        }
        // Header and data together fill one 64 KiB vsock packet; a full CHUNK would add a 4-byte packet per frame.
        ssize_t r = read(c->target, buf + 4, CHUNK - 4);
        if (r <= 0) break;
        uint32_t len = htonl((uint32_t)r);
        memcpy(buf, &len, 4);
        if (write_full(c->vsock, buf, 4 + (size_t)r)) break;
    }
    free(buf);
    if (c->pid > 0 && !exited) waitpid(c->pid, NULL, 0);
}

static void *serve(void *arg) {
    struct conn c = {.vsock = (int)(intptr_t)arg, .target = -1, .pid = 0};
    sem_init(&c.upstream_done, 0, 0);
    char *line = read_line(c.vsock);
    if (line) c.target = dial(line, &c.pid, &c.dgram);
    free(line);
    int started = c.target >= 0 && spawn(upstream, &c) == 0;
    if (started) downstream(&c);
    c.pid = 0;  // reaped; upstream must not signal a recycled pid
    uint32_t end = 0;
    write_full(c.vsock, &end, 4);
    if (started) {
        sem_wait(&c.upstream_done);
    } else {
        // Nothing to connect to: wait for the Mac to close.
        char b[4096];
        while (read(c.vsock, b, sizeof b) > 0) {}
    }
    if (c.target >= 0) close(c.target);
    close(c.vsock);
    return NULL;
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);
    int port = argc > 1 ? atoi(argv[1]) : 2377;
    // Close-on-exec, every socket here: a daemon a command starts (nginx) would otherwise keep the listening socket,
    // and a restarted relay could never bind its port again. (dup2 clears the flag on a command's stdin/out/err.)
    int fd = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
    struct sockaddr_vm a = {.svm_family = AF_VSOCK, .svm_port = (unsigned)port, .svm_cid = VMADDR_CID_ANY};
    if (fd < 0 || bind(fd, (struct sockaddr *)&a, sizeof a) || listen(fd, 128)) {
        perror("harbor-relay");
        return 1;
    }
    pthread_attr_init(&thread_attr);
    pthread_attr_setdetachstate(&thread_attr, PTHREAD_CREATE_DETACHED);
    pthread_attr_setstacksize(&thread_attr, 256 << 10);
    for (;;) {
        int c = accept4(fd, NULL, NULL, SOCK_CLOEXEC);
        if (c < 0) continue;
        if (spawn(serve, (void *)(intptr_t)c)) close(c);
    }
}
