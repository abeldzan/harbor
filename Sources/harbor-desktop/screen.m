// The screen, keyboard and pointer libkrun gives Linux. Each frame goes from guest memory into one of a few IOSurfaces,
// copied by the Mac's GPU, and the app, which shows those surfaces, is told which one is new.
#import "desktop.h"
#import <Metal/Metal.h>
#include <fcntl.h>
#include <libkrun.h>
#include <libkrun_display.h>
#include <libkrun_input.h>
#include <pthread.h>
#include <sys/socket.h>
#include <unistd.h>

enum { surfaces = screen_surface_count, clients_max = 8 };

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;  // for everything down to the pointer
static id<MTLDevice> gpu;
static id<MTLCommandQueue> queue;
static IOSurfaceRef pool[surfaces];
static id<MTLTexture> target[surfaces];  // the same surfaces, for Metal to copy into
static uint32_t generation;              // of the pool: each size and format of the screen has its own
static int cur = -1, width, height;
static bool waiting;                     // the newest frame isn't in a surface yet, because nobody looked
static struct { const uint8_t *memory; size_t size, offset, stride; } newest;
static NSMutableDictionary<NSNumber *, id<MTLBuffer>> *wrapped;  // guest memory, by address
static int clients[clients_max], client_count;
static struct screen_message pointer = {.type = screen_cursor};
static NSData *pointer_pixels;

// With the lock held. An app that doesn't read for long enough to fill the socket is cut off; it connects again.
static void tell(struct screen_message m, const void *payload) {
    for (int k = 0; k < client_count; k++)
        if (!screen_send(clients[k], m, payload, false)) shutdown(clients[k], SHUT_RDWR);
}

static int32_t disable(void *i, uint32_t s) { return 0; }

static int32_t configure(void *i, uint32_t s, uint32_t dw, uint32_t dh, uint32_t w, uint32_t h, uint32_t format) {
    static uint32_t last;
    if ((int)w == width && (int)h == height && format == last) return 0;  // a page flip
    uint32_t px = format == KRUN_DISPLAY_FORMAT_R8G8B8A8_UNORM || format == KRUN_DISPLAY_FORMAT_R8G8B8X8_UNORM ? 'RGBA' : 'BGRA';
    IOSurfaceRef made[surfaces] = {0};  // rows in 16s: Metal aborts otherwise, as with Linux's 1366x768
    for (int k = 0; k < surfaces; k++) {
        made[k] = IOSurfaceCreate((CFDictionaryRef)@{(id)kIOSurfaceWidth: @(w), (id)kIOSurfaceHeight: @(h), (id)kIOSurfaceBytesPerElement: @4,
                                                     (id)kIOSurfaceBytesPerRow: @((w * 4 + 15) & ~15), (id)kIOSurfacePixelFormat: @(px)});
        if (made[k]) continue;
        while (k--) CFRelease(made[k]);
        return KRUN_DISPLAY_ERR_INTERNAL;
    }
    pthread_mutex_lock(&lock);
    for (int k = 0; k < surfaces; k++) {
        if (pool[k]) CFRelease(pool[k]);
        pool[k] = made[k];
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:px == 'RGBA' ? MTLPixelFormatRGBA8Unorm : MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
        target[k] = [gpu newTextureWithDescriptor:d iosurface:pool[k] plane:0];
    }
    last = format; width = w; height = h; cur = -1; waiting = false; newest.memory = NULL;
    generation++;
    tell((struct screen_message){screen_surfaces, {(int)generation, width, height}}, NULL);
    pthread_mutex_unlock(&lock);
    return 0;
}

static void pick(void) {  // a surface that isn't on the Mac's screen
    int next = (cur + 1) % surfaces;
    for (int k = 0; k < surfaces && IOSurfaceIsInUse(pool[next]); k++) next = (next + 1) % surfaces;
    cur = next;
}

static void tell_frame(void) { tell((struct screen_message){screen_frame, {(int)generation, cur}}, NULL); }

static int32_t alloc_frame(void *i, uint32_t s, uint8_t **buffer, size_t *size) {
    if (!pool[0]) return KRUN_DISPLAY_ERR_OUT_OF_BUFFERS;
    pthread_mutex_lock(&lock);
    pick();
    pthread_mutex_unlock(&lock);
    IOSurfaceLock(pool[cur], 0, NULL);
    *buffer = IOSurfaceGetBaseAddress(pool[cur]);
    *size = (size_t)width * height * 4;
    return cur;
}

static int32_t present(void *i, uint32_t s, uint32_t frame, const struct krun_rect *r) {
    // libkrun wrote the rows one right after the other.
    uint8_t *base = IOSurfaceGetBaseAddress(pool[frame]);
    size_t row = IOSurfaceGetBytesPerRow(pool[frame]), tight = (size_t)width * 4;
    if (row != tight) for (size_t y = height; y-- > 1;) memmove(base + y * row, base + y * tight, tight);
    IOSurfaceUnlock(pool[frame], 0, NULL);
    pthread_mutex_lock(&lock);
    waiting = false; newest.memory = NULL;
    tell_frame();
    pthread_mutex_unlock(&lock);
    return 0;
}

// With the lock held. Waits for the GPU, so that Linux can't draw over the frame meanwhile.
static bool copy_newest(void) {
    @autoreleasepool {
        NSNumber *at = @((uintptr_t)newest.memory);
        id<MTLBuffer> b = wrapped[at];
        if (!b) {
            b = [gpu newBufferWithBytesNoCopy:(void *)newest.memory length:(newest.size + 16383) & ~16383ul options:MTLResourceStorageModeShared deallocator:nil];
            if (!b) return false;
            wrapped[at] = b;
        }
        pick();
        id<MTLCommandBuffer> c = [queue commandBuffer];
        id<MTLBlitCommandEncoder> e = [c blitCommandEncoder];
        [e copyFromBuffer:b sourceOffset:newest.offset sourceBytesPerRow:newest.stride sourceBytesPerImage:newest.stride * height sourceSize:MTLSizeMake(width, height, 1)
                toTexture:target[cur] destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [e endEncoding]; [c commit]; [c waitUntilCompleted];
        waiting = false;
        return c.status == MTLCommandBufferStatusCompleted;
    }
}

static int32_t present_memory(void *i, uint32_t s, const uint8_t *memory, size_t size, size_t offset, size_t stride, const struct krun_rect *r) {
    pthread_mutex_lock(&lock);
    bool ok = target[0] != nil;
    if (ok) {
        newest.memory = memory; newest.size = size; newest.offset = offset; newest.stride = stride;
        waiting = true;
        if (client_count && (ok = copy_newest())) tell_frame();
    }
    if (!ok) waiting = false, newest.memory = NULL;  // libkrun copies it instead
    pthread_mutex_unlock(&lock);
    return ok ? 0 : KRUN_DISPLAY_ERR_METHOD_UNSUPPORTED;
}

static void release_memory(void *i, const uint8_t *memory) {
    pthread_mutex_lock(&lock);
    if (newest.memory == memory) {
        if (waiting) copy_newest();
        newest.memory = NULL;
    }
    [wrapped removeObjectForKey:@((uintptr_t)memory)];
    pthread_mutex_unlock(&lock);
}

static void set_cursor(void *i, uint32_t s, const uint8_t *px, uint32_t w, uint32_t h, uint32_t hx, uint32_t hy) {
    pthread_mutex_lock(&lock);
    pointer_pixels = px ? [NSData dataWithBytes:px length:(size_t)w * h * 4] : nil;
    pointer = (struct screen_message){screen_cursor, {(int)w, (int)h, (int)hx, (int)hy}, (uint32_t)pointer_pixels.length};
    tell(pointer, pointer_pixels.bytes);
    pthread_mutex_unlock(&lock);
}

// Input: a queue per device, with a pipe that's readable while it has events.
enum { ev_syn, ev_key, ev_rel, ev_abs };
struct device { bool is_pointer; struct krun_input_event q[4096]; unsigned r, w; int p[2]; pthread_mutex_t m; };
static struct device keyboard = {.m = PTHREAD_MUTEX_INITIALIZER}, mouse = {.is_pointer = true, .m = PTHREAD_MUTEX_INITIALIZER};

static void push(struct device *d, const struct krun_input_event *e, unsigned n) {
    pthread_mutex_lock(&d->m);
    if (4096 - (d->w - d->r) > n) {  // all of them and the end mark, or none
        for (unsigned k = 0; k < n; k++) d->q[d->w++ % 4096] = e[k];
        d->q[d->w++ % 4096] = (struct krun_input_event){ev_syn, 0, 0};
        write(d->p[1], "", 1);
    }
    pthread_mutex_unlock(&d->m);
}
#define PUSH(device, ...) do { struct krun_input_event e[] = {__VA_ARGS__}; push(device, e, sizeof e / sizeof *e); } while (0)

static int32_t create(void **instance, const void *user, const void *r) { *instance = (void *)user; return 0; }
static int ready(void *i) { return ((struct device *)i)->p[0]; }
static int32_t next_event(void *i, struct krun_input_event *e) {
    struct device *d = i;
    int32_t got = 0;
    pthread_mutex_lock(&d->m);
    if (d->r != d->w) { *e = d->q[d->r++ % 4096]; got = 1; }
    if (d->r == d->w) { char b[512]; while (read(d->p[0], b, sizeof b) > 0) {} }
    pthread_mutex_unlock(&d->m);
    return got;
}
static int32_t device_name(void *i, uint8_t *b, size_t n) { return snprintf((char *)b, n, "Harbor %s", ((struct device *)i)->is_pointer ? "pointer" : "keyboard"); }
static int32_t serial(void *i, uint8_t *b, size_t n) { return 0; }
static int32_t ids(void *i, struct krun_input_device_ids *d) { *d = (struct krun_input_device_ids){6, 0x4842, ((struct device *)i)->is_pointer ? 2 : 1, 1}; return 0; }
static int32_t properties(void *i, uint8_t *b, size_t n) { return 0; }
static int32_t capabilities(void *i, uint8_t type, uint8_t *b, size_t n) {
    memset(b, 0, n);
    if (!((struct device *)i)->is_pointer) {
        if (type != ev_key) return 0;
        memset(b, 0xff, 31); b[0] = 0xfe;  // every key code below 248
        return 31;
    }
    if (type == ev_key) { b[34] = 31; return 35; }            // BTN_LEFT, RIGHT, MIDDLE, SIDE, EXTRA
    if (type == ev_rel) { b[0] = 0x43; b[1] = 0x19; return 2; }  // REL_X, REL_Y, wheels, and their high-resolution kind
    if (type == ev_abs) { b[0] = 3; return 1; }               // ABS_X, ABS_Y
    return 0;
}
static int32_t axis(void *i, uint8_t a, struct krun_input_absinfo *x) { *x = (struct krun_input_absinfo){0, 32767, 0, 0, 0}; return 0; }

static pthread_mutex_t keys_lock = PTHREAD_MUTEX_INITIALIZER;
static bool held[248];  // keys Linux thinks are down
static void press(int code, bool down) {
    if (code <= 0 || code >= 248) return;
    pthread_mutex_lock(&keys_lock);
    if (held[code] != down) { held[code] = down; PUSH(&keyboard, {ev_key, code, down}); }
    pthread_mutex_unlock(&keys_lock);
}
static void release_keys(void) { for (int k = 0; k < 248; k++) press(k, false); }

static bool clicked[5];  // buttons Linux thinks are down
static void click(int n, bool down) {
    if (n < 0 || n >= 5) return;
    pthread_mutex_lock(&keys_lock);
    if (clicked[n] != down) { clicked[n] = down; PUSH(&mouse, {ev_key, 0x110 + n, down}); }  // from BTN_LEFT on
    pthread_mutex_unlock(&keys_lock);
}

static void handle(struct screen_message m, void *payload) {
    switch (m.type) {
    case screen_key: press(m.v[0], m.v[1]); break;
    case screen_release: release_keys(); break;
    case screen_move: PUSH(&mouse, {ev_abs, 0, MAX(0, MIN(32767, m.v[0]))}, {ev_abs, 1, MAX(0, MIN(32767, m.v[1]))}); break;
    case screen_nudge: PUSH(&mouse, {ev_rel, 0, (uint32_t)m.v[0]}, {ev_rel, 1, (uint32_t)m.v[1]}); break;
    case screen_button: click(m.v[0], m.v[1]); break;
    case screen_scroll:
        if (m.v[0]) PUSH(&mouse, {ev_rel, 12, (uint32_t)m.v[0]});
        if (m.v[1]) PUSH(&mouse, {ev_rel, 11, (uint32_t)m.v[1]});
        break;
    case screen_size:
        if (m.v[0] >= 320 && m.v[1] >= 200 && m.v[0] <= screen_width_max && m.v[1] <= screen_width_max) krun_display_resize(0, m.v[0], m.v[1]);
        break;
    case screen_agent: if (payload) agent_send([NSData dataWithBytes:payload length:m.size]); break;
    }
}

static void remove_client(int fd) {
    pthread_mutex_lock(&lock);
    for (int k = 0; k < client_count; k++) if (clients[k] == fd) { clients[k] = clients[--client_count]; break; }
    pthread_mutex_unlock(&lock);
    close(fd);
}

static void serve_client(int fd) {
    pthread_mutex_lock(&lock);
    bool room = client_count < clients_max;
    if (room) {
        // What it needs to draw the screen as it is now.
        if (waiting) copy_newest();
        clients[client_count++] = fd;
        if (pool[0]) screen_send(fd, (struct screen_message){screen_surfaces, {(int)generation, width, height}}, NULL, false);
        if (pool[0] && cur >= 0) screen_send(fd, (struct screen_message){screen_frame, {(int)generation, cur}}, NULL, false);
        if (pointer.v[0]) screen_send(fd, pointer, pointer_pixels.bytes, false);
    }
    pthread_mutex_unlock(&lock);
    if (!room) { close(fd); return; }
    struct screen_message m;
    void *payload;
    while (screen_receive(fd, &m, &payload)) @autoreleasepool { handle(m, payload); free(payload); }
    release_keys();
    for (int k = 0; k < 5; k++) click(k, false);
    remove_client(fd);
}

void screen_agent_message(NSData *message) {
    struct screen_message m = {screen_agent, {0}, (uint32_t)message.length};
    pthread_mutex_lock(&lock);  // a frame can't go out in the middle of it
    for (int k = 0; k < client_count; k++)
        if (!screen_send(clients[k], m, message.bytes, true)) shutdown(clients[k], SHUT_RDWR);
    pthread_mutex_unlock(&lock);
}

bool screen_start(const char *name, const char *path) {
    gpu = MTLCreateSystemDefaultDevice(); queue = [gpu newCommandQueue]; wrapped = [NSMutableDictionary new];
    struct device *devices[] = {&keyboard, &mouse};
    for (int k = 0; k < 2; k++) {
        if (pipe(devices[k]->p)) return false;
        for (int e = 0; e < 2; e++) fcntl(devices[k]->p[e], F_SETFL, O_NONBLOCK);
    }
    if (!gpu || !screen_serve(name, ^uint32_t(IOSurfaceRef out[surfaces]) {
        pthread_mutex_lock(&lock);
        uint32_t g = generation;
        for (int k = 0; k < surfaces; k++) out[k] = pool[k] ? (IOSurfaceRef)CFRetain(pool[k]) : NULL;
        pthread_mutex_unlock(&lock);
        return g;
    })) return false;
    int s = screen_listen(path);
    if (s < 0) return false;
    [NSThread detachNewThreadWithBlock:^{
        for (;;) {
            int fd = accept(s, NULL, NULL);
            if (fd < 0) { if (errno == EMFILE) sleep(1); continue; }
            int size = 1 << 20, on = 1;
            setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, sizeof size);
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
            struct timeval limit = {2, 0};  // for large messages, to an app that stopped reading
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, sizeof limit);
            NSThread *t = [[NSThread alloc] initWithBlock:^{ serve_client(fd); }];
            [t start];
        }
    }];
    return true;
}

int screen_add_devices(int ctx, int w, int h, int dpi, int refresh) {
    int err;
    if ((err = krun_add_display(ctx, w, h)) < 0 || (err = krun_display_set_dpi(ctx, 0, dpi)) < 0 || (err = krun_display_set_refresh_rate(ctx, 0, refresh)) < 0) return err;
    struct krun_display_backend b = {.features = KRUN_DISPLAY_FEATURE_BASIC_FRAMEBUFFER};
    b.vtable.basic_framebuffer = (struct krun_display_basic_framebuffer_vtable){NULL, disable, configure, alloc_frame, present, present_memory, release_memory, set_cursor};
    if ((err = krun_set_display_backend(ctx, &b, sizeof b)) < 0) return err;
    struct device *devices[] = {&keyboard, &mouse};
    for (int k = 0; k < 2; k++) {
        struct krun_input_config c = {KRUN_INPUT_CONFIG_FEATURE_QUERY, devices[k], create, {NULL, device_name, serial, ids, capabilities, axis, properties}};
        struct krun_input_event_provider e = {KRUN_INPUT_EVENT_PROVIDER_FEATURE_QUEUE, devices[k], create, {NULL, ready, next_event}};
        if ((err = krun_add_input_device(ctx, &c, sizeof c, &e, sizeof e)) < 0) return err;
    }
    return 0;
}
