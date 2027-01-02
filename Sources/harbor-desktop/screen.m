// The screen, keyboard and pointer libkrun gives Linux. Each frame goes from guest memory into one of a few IOSurfaces,
// copied by the Mac's GPU, and the app, which shows those surfaces, is told which one is new.
#import "desktop.h"
#import <Metal/Metal.h>
#include <fcntl.h>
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
static struct { int width, height, dpi, refresh; } monitor;  // the one Linux sees
static bool windows;

// With the lock held. An app that doesn't read for long enough to fill the socket is cut off; it connects again.
static void tell(struct screen_message m, const void *payload) {
    for (int k = 0; k < client_count; k++)
        if (!screen_send(clients[k], m, payload, false)) shutdown(clients[k], SHUT_RDWR);
}

// Windows' driver reserves memory for the largest size its monitor lists, once, and refuses anything larger later.
enum { windows_pixels = 5120 * 2160 };

// Always the same one: Windows keeps the scale of text by it.
static void windows_monitor(uint8_t e[256]) {
    static const uint8_t base[] = {0, 255, 255, 255, 255, 255, 255, 0, 0x22, 0x42, 1, 0, 0, 0, 0, 0, 0, 36, 1, 4, 0xa5, 0, 0, 0x78, 0x06,  // "HRB"
        0xee, 0x91, 0xa3, 0x54, 0x4c, 0x99, 0x26, 0x0f, 0x50, 0x54, 0, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,  // sRGB, no timings
        0x28, 0x3c, 0x80, 0xa0, 0x70, 0xb0, 0x23, 0x40, 0x30, 0x20, 0x36, 0, 0, 0, 0, 0, 0, 0x1a,  // 1920x1200 at 60 Hz
        0, 0, 0, 0xfc, 0, 'H', 'a', 'r', 'b', 'o', 'r', '\n', ' ', ' ', ' ', ' ', ' ', ' '};
    static const uint8_t more[] = {2, 3, 7, 0, 0x42, 126, 97};  // 5120x2160 and 3840x2160; the driver doesn't read the last one
    _Static_assert(sizeof base == 90, "half of the descriptors");
    memset(e, 0, 256); memcpy(e, base, sizeof base); memcpy(e + 128, more, sizeof more);
    e[93] = e[111] = 0x10;  // two unused descriptors
    e[126] = 1;
    for (int k = 0; k < 127; k++) { e[127] -= e[k]; e[255] -= e[128 + k]; }
}

static KrunResult display_info(void *i, uint32_t s, KrunDisplayInfoWriter info, KrunError *err) {
    pthread_mutex_lock(&lock);
    krun_display_info_writer_enabled(info, true);
    krun_display_info_writer_size(info, monitor.width, monitor.height);
    krun_display_info_writer_dpi(info, monitor.dpi);
    krun_display_info_writer_refresh_rate(info, monitor.refresh);
    if (windows) {
        uint8_t edid[256]; windows_monitor(edid);
        krun_display_info_writer_edid(info, (KrunBytes){edid, sizeof edid}, NULL);
    }
    pthread_mutex_unlock(&lock);
    krun_display_info_writer_destroy(info);
    return KRUN_RESULT_SUCCESS;
}

static void resize(int w, int h) {
    while (windows && w * h > windows_pixels) { w /= 2; h /= 2; }
    pthread_mutex_lock(&lock);
    bool changed = monitor.width != w || monitor.height != h;
    monitor.width = w; monitor.height = h;
    pthread_mutex_unlock(&lock);
    if (changed) krun_gpu_displays_changed();
}

static KrunResult configure(void *i, uint32_t s, uint32_t w, uint32_t h, uint32_t format, KrunError *err) {
    static uint32_t last;
    if ((int)w == width && (int)h == height && format == last) return 0;  // a page flip
    uint32_t px = format == KRUN_RESOURCE_FORMAT_R_G_B_A || format == KRUN_RESOURCE_FORMAT_R_G_B_X ? 'RGBA' : 'BGRA';
    IOSurfaceRef made[surfaces] = {0};  // rows in 16s: Metal aborts otherwise, as with Linux's 1366x768
    for (int k = 0; k < surfaces; k++) {
        made[k] = IOSurfaceCreate((CFDictionaryRef)@{(id)kIOSurfaceWidth: @(w), (id)kIOSurfaceHeight: @(h), (id)kIOSurfaceBytesPerElement: @4,
                                                     (id)kIOSurfaceBytesPerRow: @((w * 4 + 15) & ~15), (id)kIOSurfacePixelFormat: @(px)});
        if (made[k]) continue;
        while (k--) CFRelease(made[k]);
        return KRUN_ERROR_DISPLAY_BACKEND_UNSPECIFIED_ERROR;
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

static KrunResult alloc_frame(void *i, uint32_t s, uint32_t *frame, KrunError *err) {
    if (!pool[0]) return KRUN_ERROR_DISPLAY_BACKEND_OUT_OF_BUFFERS;
    pthread_mutex_lock(&lock);
    pick();
    pthread_mutex_unlock(&lock);
    IOSurfaceLock(pool[cur], 0, NULL);
    *frame = cur;
    return KRUN_RESULT_SUCCESS;
}

static KrunResult frame_buffer(void *i, uint32_t frame, KrunBytesMut *buffer, KrunError *err) {
    *buffer = (KrunBytesMut){IOSurfaceGetBaseAddress(pool[frame]), (size_t)width * height * 4};
    return KRUN_RESULT_SUCCESS;
}

static void release_frame(void *i, uint32_t frame) { IOSurfaceUnlock(pool[frame], 0, NULL); }  // not presented

static KrunResult present(void *i, uint32_t s, uint32_t frame, const KrunRect *r, KrunError *err) {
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

static bool present_memory(uint32_t s, const uint8_t *memory, size_t size, size_t offset, size_t stride) {
    pthread_mutex_lock(&lock);
    bool ok = target[0] != nil;
    if (ok) {
        newest.memory = memory; newest.size = size; newest.offset = offset; newest.stride = stride;
        waiting = true;
        if (client_count && (ok = copy_newest())) tell_frame();
    }
    if (!ok) waiting = false, newest.memory = NULL;  // libkrun copies it instead
    pthread_mutex_unlock(&lock);
    return ok;
}

static void release_memory(const uint8_t *memory) {
    pthread_mutex_lock(&lock);
    if (newest.memory == memory) {
        if (waiting) copy_newest();
        newest.memory = NULL;
    }
    [wrapped removeObjectForKey:@((uintptr_t)memory)];
    pthread_mutex_unlock(&lock);
}

// The firmware's screen: memory drawn on without telling, so it's shown over and over until the GPU has a picture.
static _Atomic unsigned gpu_pictures;  // how many times the GPU got a screen
static struct { const uint8_t *page; size_t offset, size, stride; uint32_t w, h; } boot;

static dispatch_queue_t boot_queue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("boot screen", DISPATCH_QUEUE_SERIAL); });
    return q;
}

static void show_boot_until(unsigned picture) {  // on boot_queue
    static dispatch_source_t timer;
    if (timer) dispatch_source_cancel(timer);
    timer = nil;
    if (!boot.page || picture != gpu_pictures || configure(NULL, 0, boot.w, boot.h, KRUN_RESOURCE_FORMAT_B_G_R_X, NULL)) return;
    dispatch_source_t t = timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, boot_queue());
    dispatch_source_set_timer(t, DISPATCH_TIME_NOW, NSEC_PER_SEC / 30, NSEC_PER_MSEC);
    dispatch_source_set_event_handler(t, ^{
        if (picture == gpu_pictures) present_memory(0, boot.page, boot.size, boot.offset, boot.stride);
        else dispatch_source_cancel(t);
    });
    dispatch_resume(t);
}

static void show_boot(const uint8_t *px, uint32_t w, uint32_t h, uint32_t stride) {
    dispatch_sync(boot_queue(), ^{
        // The Mac's GPU takes whole pages.
        boot.page = (const uint8_t *)((uintptr_t)px & ~16383ul);
        boot.offset = px - boot.page; boot.stride = stride; boot.size = boot.offset + (size_t)stride * h;
        boot.w = w; boot.h = h;
        show_boot_until(gpu_pictures);
    });
}

static KrunResult configure_gpu(void *i, uint32_t s, uint32_t w, uint32_t h, uint32_t format, KrunError *err) {
    gpu_pictures++;
    return configure(i, s, w, h, format, err);
}

// The system that starts after the firmware may draw on the firmware's screen until it has a GPU driver. A driver that
// only changes the resolution has a picture again long before this shows.
static KrunResult disable_gpu(void *i, uint32_t s, KrunError *err) {
    unsigned picture = gpu_pictures;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), boot_queue(), ^{ show_boot_until(picture); });
    return KRUN_RESULT_SUCCESS;
}

static void set_cursor(uint32_t s, const uint8_t *px, uint32_t w, uint32_t h, uint32_t hx, uint32_t hy) {
    pthread_mutex_lock(&lock);
    pointer_pixels = px ? [NSData dataWithBytes:px length:(size_t)w * h * 4] : nil;
    pointer = (struct screen_message){screen_cursor, {(int)w, (int)h, (int)hx, (int)hy}, (uint32_t)pointer_pixels.length};
    tell(pointer, pointer_pixels.bytes);
    pthread_mutex_unlock(&lock);
}

// Input: a queue per device, with a pipe that's readable while it has events.
enum { ev_syn, ev_key, ev_rel, ev_abs };
struct device { bool is_pointer; KrunInputEvent q[4096]; unsigned r, w; int p[2]; pthread_mutex_t m; };
static struct device keyboard = {.m = PTHREAD_MUTEX_INITIALIZER}, mouse = {.is_pointer = true, .m = PTHREAD_MUTEX_INITIALIZER};
// Windows' driver takes a device that both points and moves for a touch screen, and Linux's Xorg ignores where one points.
// So the movement has a mouse of its own in Windows and systems from an ISO. Harbor's own have Wayland and one mouse, whose
// events stay in order: in Omarchy, the app sends how far the mouse went and then where it is each time.
// shortcut: with two, those may come in either order, delay the place if a pointer ends up beside the Mac's
static struct device moving = {.is_pointer = true, .m = PTHREAD_MUTEX_INITIALIZER};
static bool apart;

static void push(struct device *d, const KrunInputEvent *e, unsigned n) {
    pthread_mutex_lock(&d->m);
    if (4096 - (d->w - d->r) > n) {  // all of them and the end mark, or none
        for (unsigned k = 0; k < n; k++) d->q[d->w++ % 4096] = e[k];
        d->q[d->w++ % 4096] = (KrunInputEvent){ev_syn, 0, 0};
        write(d->p[1], "", 1);
    }
    pthread_mutex_unlock(&d->m);
}
#define PUSH(device, ...) do { KrunInputEvent e[] = {__VA_ARGS__}; push(device, e, sizeof e / sizeof *e); } while (0)

static KrunEventRx ready(void *i, KrunError *err) { return krun_event_rx_from_fd(((struct device *)i)->p[0], 0, 0); }
static KrunResult next_event(void *i, bool *some, KrunInputEvent *e, KrunError *err) {
    struct device *d = i;
    pthread_mutex_lock(&d->m);
    if ((*some = d->r != d->w)) *e = d->q[d->r++ % 4096];
    if (d->r == d->w) { char b[512]; while (read(d->p[0], b, sizeof b) > 0) {} }
    pthread_mutex_unlock(&d->m);
    return KRUN_RESULT_SUCCESS;
}
static KrunInputEventSource events(void *i, KrunError *err) {
    static const KrunInputEventSourceVtable v = KRUN_VTABLE(KrunInputEventSourceVtable, .notification_event = ready, .next_event = next_event);
    return krun_vtable_handle_new(KRUN_INPUT_EVENT_SOURCE_TYPE_TAG, &v, i);
}
static KrunResult device_name(void *i, KrunBytesMut b, uint8_t *n, KrunError *err) {
    *n = snprintf((char *)b.data, b.len, "Harbor %s", ((struct device *)i)->is_pointer ? "pointer" : "keyboard");
    return KRUN_RESULT_SUCCESS;
}
static KrunResult nothing(void *i, KrunBytesMut b, uint8_t *n, KrunError *err) { *n = 0; return KRUN_RESULT_SUCCESS; }
static KrunResult ids(void *i, KrunInputDeviceIds *d, KrunError *err) { *d = (KrunInputDeviceIds){6, 0x4842, ((struct device *)i)->is_pointer ? 2 : 1, 1}; return KRUN_RESULT_SUCCESS; }
static uint8_t codes(struct device *d, uint8_t type, uint8_t *b) {
    if (!d->is_pointer) {
        if (type != ev_key) return 0;
        memset(b, 0xff, 31); b[0] = 0xfe;  // every key code below 248
        return 31;
    }
    if (type == ev_key) { b[34] = 31; return 35; }            // BTN_LEFT, RIGHT, MIDDLE, SIDE, EXTRA
    if (d == &moving) { b[0] = 3; return type == ev_rel; }    // REL_X, REL_Y
    if (type == ev_rel && windows) { b[0] = 0x40; b[1] = 1; return 2; }  // wheels
    if (type == ev_rel) { b[0] = apart ? 0x40 : 0x43; b[1] = 0x19; return 2; }  // REL_X, REL_Y, wheels, and their high-resolution kind
    if (type == ev_abs) { b[0] = 3; return 1; }               // ABS_X, ABS_Y
    return 0;
}
static KrunResult capabilities(void *i, uint8_t type, KrunBytesMut b, uint8_t *n, KrunError *err) {
    memset(b.data, 0, b.len);
    *n = b.len < 35 ? 0 : codes(i, type, b.data);
    return KRUN_RESULT_SUCCESS;
}
static KrunResult axis(void *i, uint8_t a, KrunInputAbsInfo *x, KrunError *err) { *x = (KrunInputAbsInfo){0, 32767, 0, 0, 0}; return KRUN_RESULT_SUCCESS; }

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

// Windows' driver only knows whole notches of a wheel. This is for while vm/windows/smooth.ps1's program isn't there,
// which takes finer ones: before someone logs in, and in a Windows installed before Harbor had it.
static void scroll_notches(int right, int up) {
    static int rest[2];
    pthread_mutex_lock(&keys_lock);
    int x = (rest[0] += right) / 120, y = (rest[1] += up) / 120;
    rest[0] %= 120; rest[1] %= 120;
    if (x) PUSH(&mouse, {ev_rel, 6, x});
    if (y) PUSH(&mouse, {ev_rel, 8, y});
    pthread_mutex_unlock(&keys_lock);
}

static void handle(int from, struct screen_message m, void *payload) {
    switch (m.type) {
    case screen_show:
        if (m.size > 1024) break;
        pthread_mutex_lock(&lock);
        for (int k = 0; k < client_count; k++)
            if (clients[k] != from && !screen_send(clients[k], m, payload, false)) shutdown(clients[k], SHUT_RDWR);
        pthread_mutex_unlock(&lock);
        break;
    case screen_key: press(m.v[0], m.v[1]); break;
    case screen_release: release_keys(); break;
    case screen_move: PUSH(&mouse, {ev_abs, 0, MAX(0, MIN(32767, m.v[0]))}, {ev_abs, 1, MAX(0, MIN(32767, m.v[1]))}); break;
    case screen_nudge: PUSH(apart ? &moving : &mouse, {ev_rel, 0, m.v[0]}, {ev_rel, 1, m.v[1]}); break;
    case screen_button: click(m.v[0], m.v[1]); break;
    case screen_scroll:
        if (windows) { scroll_notches(m.v[0], m.v[1]); break; }
        if (m.v[0]) PUSH(&mouse, {ev_rel, 12, m.v[0]});
        if (m.v[1]) PUSH(&mouse, {ev_rel, 11, m.v[1]});
        break;
    case screen_size:
        if (m.v[0] >= 320 && m.v[1] >= 200 && m.v[0] <= screen_width_max && m.v[1] <= screen_width_max) resize(m.v[0], m.v[1]);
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
        screen_send(fd, (struct screen_message){screen_viewers, {client_count - 1}}, NULL, false);
        if (pool[0]) screen_send(fd, (struct screen_message){screen_surfaces, {(int)generation, width, height}}, NULL, false);
        if (pool[0] && cur >= 0) screen_send(fd, (struct screen_message){screen_frame, {(int)generation, cur}}, NULL, false);
        if (pointer.v[0]) screen_send(fd, pointer, pointer_pixels.bytes, false);
    }
    pthread_mutex_unlock(&lock);
    if (!room) { close(fd); return; }
    struct screen_message m;
    void *payload;
    while (screen_receive(fd, &m, &payload)) @autoreleasepool { handle(fd, m, payload); free(payload); }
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
    struct device *devices[] = {&keyboard, &mouse, &moving};
    for (int k = 0; k < 3; k++) {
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

static uint32_t one_display(void *i) { return 1; }
static uint64_t features(void *i) { return KRUN_DISPLAY_FEATURES_BASIC_FRAMEBUFFER; }
static KrunDisplayContext context(void *i, KrunError *err) {
    static const KrunDisplayContextVtable v = KRUN_VTABLE(KrunDisplayContextVtable, .display_info = display_info, .configure_scanout_frame = configure_gpu,
        .disable_scanout = disable_gpu, .alloc_frame = alloc_frame, .frame_buffer = frame_buffer, .present_frame = present, .release_frame = release_frame);
    return krun_vtable_handle_new(KRUN_DISPLAY_CONTEXT_TYPE_TAG, &v, NULL);
}

static void add_gpu(void *devices, bool direct3d) {
    krun_gpu_set_host_screen((struct host_screen){present_memory, release_memory, set_cursor});
    KrunError err = NULL;
    if (direct3d) {
        setenv("NPT_BACKEND", "dxmt", 1);  // what virglrenderer draws it with
        setenv("DXMT_LOG_PATH", "none", 0);  // vm.log has it; otherwise also a file in the current folder
    }
    KrunGpuDevice card = krun_gpu_device_new(direct3d ? KRUN_GPU_CAPSET_NEPTUNE : KRUN_GPU_CAPSET_VENUS, &err);
    check("gpu", err);
    // Only the 3D driver uses shared memory, which makes all of Windows' memory be mapped in 4 KiB pages.
    if (windows && !direct3d) krun_gpu_device_set_shm_size(card, 0);
    static const KrunDisplayBackendVtable display = KRUN_VTABLE(KrunDisplayBackendVtable, .max_displays = one_display, .features = features, .create_context = context);
    krun_gpu_device_set_display_backend(card, krun_vtable_handle_new(KRUN_DISPLAY_BACKEND_TYPE_TAG, &display, NULL));
    krun_device_manager_add(devices, card);
}

// Windows takes the window's size only when it's announced while its desktop is there, so not during its start.
static void fit_windows(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        pthread_mutex_lock(&lock);
        bool fits = width == monitor.width && height == monitor.height;
        pthread_mutex_unlock(&lock);
        if (gpu_pictures && !fits) krun_gpu_displays_changed();
        fit_windows();
    });
}

void screen_add_devices(void *devices, bool on, bool is_windows, bool firmware, bool direct3d, int w, int h, int dpi, int refresh) {
    monitor.width = w; monitor.height = h; monitor.dpi = dpi; monitor.refresh = refresh;
    windows = is_windows; apart = firmware;
    if (windows) fit_windows();
    krun_set_boot_screen(show_boot);
    if (on) add_gpu(devices, direct3d);
    else {
        // Something small in the card's place: Linux names its network card after its own, and a server's settings go by that name.
        KrunError err = NULL;
        KrunRngDevice filler = krun_rng_device_new(&err);
        check("random numbers", err);
        krun_device_manager_add(devices, filler);
    }
    static const KrunInputBackendVtable input = KRUN_VTABLE(KrunInputBackendVtable, .device_name = device_name, .serial_number = nothing, .device_ids = ids,
        .event_capabilities = capabilities, .abs_info = axis, .properties = nothing, .create_event_source = events);
    struct device *all[] = {&keyboard, &mouse, &moving};
    for (int k = 0; k < (apart ? 3 : 2); k++) krun_device_manager_add(devices, krun_input_device_new(krun_vtable_handle_new(KRUN_INPUT_BACKEND_TYPE_TAG, &input, all[k])));
}
