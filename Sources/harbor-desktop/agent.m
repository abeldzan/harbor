// The clipboard's pipe: whole messages of the SPICE agent's protocol between Linux's agent (spice-vdagent, on a
// console port) and the app, which is who reads and writes the Mac's clipboard (Sources/Harbor/DesktopClipboard.swift).
#import "desktop.h"
#include <unistd.h>

// From spice-protocol's vd_agent.h. A message goes in chunks, each with a header of its own: the agent takes chunks of
// up to 2048 bytes, but sends larger ones.
enum { client_port = 1, chunk_max = 2048, message_max = 64 << 20 };
struct __attribute__((packed)) chunk { uint32_t port, size; };
struct __attribute__((packed)) message { uint32_t protocol, type; uint64_t opaque; uint32_t size; };

static int to_guest = -1, from_guest = -1;
static dispatch_queue_t writer;

static bool write_all(const void *data, size_t n) {
    for (size_t at = 0; at < n;) {
        ssize_t k = write(to_guest, (const char *)data + at, n - at);
        if (k < 0 && errno == EINTR) continue;
        if (k <= 0) return false;
        at += k;
    }
    return true;
}

static bool read_all(void *to, size_t n) {
    for (size_t at = 0; at < n;) {
        ssize_t k = read(from_guest, (char *)to + at, n - at);
        if (k < 0 && errno == EINTR) continue;
        if (k <= 0) return false;
        at += k;
    }
    return true;
}

void agent_send(NSData *m) {
    if (!writer || m.length < sizeof(struct message)) return;
    dispatch_async(writer, ^{  // waits while Linux doesn't read
        for (size_t at = 0; at < m.length;) {
            uint32_t n = (uint32_t)MIN(chunk_max, m.length - at);
            struct chunk c = {client_port, n};
            NSMutableData *d = [NSMutableData dataWithBytes:&c length:sizeof c];
            [d appendBytes:(const char *)m.bytes + at length:n];
            if (!write_all(d.bytes, d.length)) return;
            at += n;
        }
    });
}

static void listen_to_guest(void) {
    NSMutableData *all = [NSMutableData new];
    struct chunk c;
    while (read_all(&c, sizeof c)) @autoreleasepool {
        size_t had = all.length;
        if (c.size > message_max || had + c.size > message_max + sizeof(struct message)) { NSLog(@"clipboard: Linux sent something else than the agent's protocol"); break; }
        [all increaseLengthBy:c.size];
        if (!read_all((char *)all.mutableBytes + had, c.size)) return;
        if (c.port != client_port) { all.length = had; continue; }
        struct message m;
        if (all.length < sizeof m) continue;
        memcpy(&m, all.bytes, sizeof m);
        if (m.size > message_max) { NSLog(@"clipboard: message of %u bytes refused", m.size); break; }
        if (all.length < sizeof m + m.size) continue;
        screen_agent_message([all subdataWithRange:NSMakeRange(0, sizeof m + m.size)]);
        all = [NSMutableData new];
    }
    char rest[4096];
    while (read(from_guest, rest, sizeof rest) > 0) {}  // Linux can't shut down while it waits to write here
}

bool agent_start(int *guest_reads, int *guest_writes) {
    int in[2], out[2];
    if (pipe(in) || pipe(out)) return false;
    *guest_reads = in[0]; to_guest = in[1]; from_guest = out[0]; *guest_writes = out[1];
    writer = dispatch_queue_create("harbor.agent", DISPATCH_QUEUE_SERIAL);
    [NSThread detachNewThreadWithBlock:^{ listen_to_guest(); }];
    return true;
}
