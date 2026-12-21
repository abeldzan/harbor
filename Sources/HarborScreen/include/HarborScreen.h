// A Linux desktop's screen between its VM (harbor-desktop) and the app: messages over a Unix socket, and the surfaces
// the frames are drawn into, which go as Mach ports so that no other program can look them up.
#pragma once
#include <IOSurface/IOSurfaceRef.h>
#include <stdbool.h>
#include <stdint.h>

enum {
    // From the VM. v:
    screen_surfaces = 1,  // generation, width, height: frames are now drawn into other surfaces (see screen_fetch)
    screen_frame = 2,     // generation, index: this surface holds the newest frame
    screen_cursor = 3,    // width, height, hot x, hot y, and BGRA premultiplied pixels; no pixels hide the pointer
    screen_viewers = 4,   // how many others are connected, as the app's windows that show it: first, to each one that connects
    // From the app. v:
    screen_key = 16,      // Linux key code, down
    screen_move = 17,     // x, y, from 0 to 32767 across the screen
    screen_button = 18,   // 0 left, 1 right, 2 middle, 3 back, 4 forward; down
    screen_scroll = 19,   // right, up, in 120ths of a wheel's notch
    screen_size = 20,     // width, height in pixels: the size Linux's screen should have
    screen_release = 21,  // every key that's down goes up (the app lost the focus)
    screen_nudge = 22,    // right, down, in points: how far the mouse went, for a program that holds the pointer
    // Both ways: one message of the SPICE agent's protocol, which is how the clipboard is shared.
    screen_agent = 32,
    // From one app to the others (the VM passes it on): what an AI agent is about to do, for them to show. Action
    // (screen_show_*), x, y from 0 to 32767 (or -1: where it was), and for a drag where it ends (x << 16 | y), for a
    // scroll which way (0 up, 1 down, 2 left, 3 right). In UTF-8, what it's for, a line feed, and the detail: the keys,
    // what it types, or the keys held with a click.
    screen_show = 33,
};
enum {
    screen_show_move, screen_show_click, screen_show_double, screen_show_right, screen_show_middle,
    screen_show_drag, screen_show_scroll, screen_show_type, screen_show_key,
};
enum { screen_surface_count = 4, screen_payload_max = 65 << 20, screen_width_max = 4095 };

#pragma clang assume_nonnull begin
struct screen_message {
    uint32_t type;
    int32_t v[4];
    uint32_t size;  // of the payload that follows
};

int screen_listen(const char *path);   // a socket only this user can connect to, or -1
int screen_connect(const char *path);  // or -1
/// False when the other side is gone, or (with wait false) when it stopped reading.
bool screen_send(int fd, struct screen_message m, const void *_Nullable payload, bool wait);
/// Waits for a message; *payload is malloc'ed, or NULL without one. False at the end.
bool screen_receive(int fd, struct screen_message *m, void *_Nullable *_Nonnull payload);

/// Answers screen_fetch from other programs of this user, on a thread of its own. The block fills in the surfaces
/// (retained) and returns their generation.
bool screen_serve(const char *name, uint32_t (^surfaces)(IOSurfaceRef _Nullable out[_Nonnull screen_surface_count]));
/// The surfaces of the desktop with this name (retained), and their generation; false if there are none.
bool screen_fetch(const char *name, uint32_t *generation, IOSurfaceRef _Nullable out[_Nonnull screen_surface_count]);
#pragma clang assume_nonnull end
