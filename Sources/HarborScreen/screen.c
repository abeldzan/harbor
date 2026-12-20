#include "HarborScreen.h"
#include <bsm/libbsm.h>
#include <errno.h>
#include <mach/mach.h>
#include <pthread.h>
#include <servers/bootstrap.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

static int unix_socket(const char *path, struct sockaddr_un *a) {
    *a = (struct sockaddr_un){.sun_family = AF_UNIX};
    if (strlcpy(a->sun_path, path, sizeof a->sun_path) >= sizeof a->sun_path) { errno = ENAMETOOLONG; return -1; }
    int fd = socket(AF_UNIX, SOCK_STREAM, 0), size = 1 << 20, on = 1;
    if (fd < 0) return -1;
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, sizeof size);
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
    return fd;
}

int screen_listen(const char *path) {
    struct sockaddr_un a;
    int fd = unix_socket(path, &a);
    if (fd < 0) return -1;
    unlink(path);
    mode_t old = umask(0177);
    int err = bind(fd, (struct sockaddr *)&a, sizeof a) || listen(fd, 8);
    umask(old);
    if (err) { close(fd); return -1; }
    return fd;
}

int screen_connect(const char *path) {
    struct sockaddr_un a;
    int fd = unix_socket(path, &a);
    if (fd >= 0 && connect(fd, (struct sockaddr *)&a, sizeof a)) { close(fd); return -1; }
    return fd;
}

static bool send_all(int fd, const void *data, size_t n, int flags) {
    for (size_t at = 0; at < n;) {
        ssize_t k = send(fd, (const char *)data + at, n - at, flags);
        if (k < 0 && errno == EINTR) continue;
        if (k <= 0) return false;
        at += (size_t)k;
    }
    return true;
}

bool screen_send(int fd, struct screen_message m, const void *payload, bool wait) {
    int flags = wait ? 0 : MSG_DONTWAIT;
    return send_all(fd, &m, sizeof m, flags) && (!m.size || send_all(fd, payload, m.size, flags));
}

static bool receive_all(int fd, void *data, size_t n) {
    for (size_t at = 0; at < n;) {
        ssize_t k = recv(fd, (char *)data + at, n - at, 0);
        if (k < 0 && errno == EINTR) continue;
        if (k <= 0) return false;
        at += (size_t)k;
    }
    return true;
}

bool screen_receive(int fd, struct screen_message *m, void **payload) {
    *payload = NULL;
    if (!receive_all(fd, m, sizeof *m) || m->size > screen_payload_max) return false;
    if (!m->size) return true;
    if (!(*payload = malloc(m->size))) return false;
    if (receive_all(fd, *payload, m->size)) return true;
    free(*payload);
    *payload = NULL;
    return false;
}

struct reply {
    mach_msg_header_t head;
    mach_msg_body_t body;
    mach_msg_port_descriptor_t port[screen_surface_count];
    uint32_t generation;
};
struct server { mach_port_t port; uint32_t (^surfaces)(IOSurfaceRef *); };

static void *serve(void *arg) {
    struct server *s = arg;
    for (;;) {
        struct { mach_msg_header_t head; mach_msg_audit_trailer_t trailer; char room[256]; } ask;
        if (mach_msg(&ask.head, MACH_RCV_MSG | MACH_RCV_TRAILER_TYPE(MACH_MSG_TRAILER_FORMAT_0) | MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT),
                     0, sizeof ask, s->port, 0, MACH_PORT_NULL)) continue;
        mach_msg_audit_trailer_t *t = (void *)((char *)&ask + round_msg(ask.head.msgh_size));
        if (ask.head.msgh_size != sizeof ask.head || ask.head.msgh_bits & MACH_MSGH_BITS_COMPLEX || audit_token_to_euid(t->msgh_audit) != geteuid()) {
            mach_msg_destroy(&ask.head);
            continue;
        }
        IOSurfaceRef f[screen_surface_count] = {0};
        struct reply r = {.generation = s->surfaces(f), .body = {screen_surface_count}};
        r.head = (mach_msg_header_t){.msgh_bits = MACH_MSGH_BITS_COMPLEX | MACH_MSGH_BITS(MACH_MSG_TYPE_MOVE_SEND_ONCE, 0), .msgh_size = sizeof r, .msgh_remote_port = ask.head.msgh_remote_port};
        for (int k = 0; k < screen_surface_count; k++) {
            r.port[k] = (mach_msg_port_descriptor_t){.name = f[k] ? IOSurfaceCreateMachPort(f[k]) : MACH_PORT_NULL, .disposition = MACH_MSG_TYPE_MOVE_SEND, .type = MACH_MSG_PORT_DESCRIPTOR};
            if (f[k]) CFRelease(f[k]);
        }
        if (mach_msg(&r.head, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof r, 0, MACH_PORT_NULL, 1000, MACH_PORT_NULL)) mach_msg_destroy(&r.head);
    }
    return NULL;
}

static void service_name(char out[BOOTSTRAP_MAX_NAME_LEN], const char *name) { snprintf(out, BOOTSTRAP_MAX_NAME_LEN, "dev.harbor.desktop.%s", name); }

bool screen_serve(const char *name, uint32_t (^surfaces)(IOSurfaceRef *)) {
    char service[BOOTSTRAP_MAX_NAME_LEN];
    service_name(service, name);
    struct server *s = malloc(sizeof *s);
    s->surfaces = Block_copy(surfaces);
    if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &s->port) ||
        mach_port_insert_right(mach_task_self(), s->port, s->port, MACH_MSG_TYPE_MAKE_SEND)) return false;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    // The replacement, a launchd job per service, needs the name in a file launchd knows; desktops are named by the user.
    if (bootstrap_register(bootstrap_port, service, s->port)) return false;
#pragma clang diagnostic pop
    pthread_t t;
    return !pthread_create(&t, NULL, serve, s);
}

bool screen_fetch(const char *name, uint32_t *generation, IOSurfaceRef out[screen_surface_count]) {
    char service[BOOTSTRAP_MAX_NAME_LEN];
    service_name(service, name);
    mach_port_t port, answer;
    if (bootstrap_look_up(bootstrap_port, service, &port)) return false;
    if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &answer)) { mach_port_deallocate(mach_task_self(), port); return false; }
    union { mach_msg_header_t head; struct { struct reply r; mach_msg_max_trailer_t t; } in; } m = {0};
    m.head = (mach_msg_header_t){.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE), .msgh_size = sizeof m.head, .msgh_remote_port = port, .msgh_local_port = answer};
    bool ok = mach_msg(&m.head, MACH_SEND_MSG | MACH_RCV_MSG | MACH_SEND_TIMEOUT | MACH_RCV_TIMEOUT, sizeof m.head, sizeof m, answer, 2000, MACH_PORT_NULL) == 0;
    if (ok && (m.head.msgh_size != sizeof m.in.r || !(m.head.msgh_bits & MACH_MSGH_BITS_COMPLEX) || m.in.r.body.msgh_descriptor_count != screen_surface_count)) {
        mach_msg_destroy(&m.head);
        ok = false;
    }
    if (ok) {
        *generation = m.in.r.generation;
        for (int k = 0; k < screen_surface_count; k++) {
            mach_port_t p = m.in.r.port[k].name;
            out[k] = p ? IOSurfaceLookupFromMachPort(p) : NULL;
            if (p) mach_port_deallocate(mach_task_self(), p);
            ok = ok && out[k];
        }
        if (!ok) for (int k = 0; k < screen_surface_count; k++) if (out[k]) { CFRelease(out[k]); out[k] = NULL; }
    }
    mach_port_mod_refs(mach_task_self(), answer, MACH_PORT_RIGHT_RECEIVE, -1);
    mach_port_deallocate(mach_task_self(), port);
    return ok;
}
