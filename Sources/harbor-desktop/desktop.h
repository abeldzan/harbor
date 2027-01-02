#pragma once
#import <Foundation/Foundation.h>
#include <libkrun.h>
#include "HarborScreen.h"

// screen.m: what Linux draws, for the app to show, and the app's input. vm.m: the VM itself.
bool screen_start(const char *name, const char *socket_path);
/// `devices` is either kind of device manager. `on`: it has a graphics card. `direct3d`: Windows has Harbor's GPU driver.
void screen_add_devices(void *devices, bool on, bool windows, bool firmware, bool direct3d, int width, int height, int dpi, int refresh);
void video_start(void);  // video.m: decodes and encodes Linux's video
/// The console port of Linux's SPICE agent: ends of pipes for libkrun.
bool agent_start(int *guest_reads, int *guest_writes);
void agent_send(NSData *message);              // from the app
void screen_agent_message(NSData *message);    // to the app
/// Ends the process if the last libkrun call, which was about `what`, failed.
void check(const char *what, KrunError err);

// What vm/desktop/libkrun.patch adds to libkrun (see host_screen.rs there).
struct host_screen {
    /// Shows a frame from memory Linux drew in, which may change once this returns. The same address is the same memory
    /// until release_memory. False if it can't: libkrun then copies the frame.
    bool (*present_memory)(uint32_t screen, const uint8_t *memory, size_t size, size_t offset, size_t stride);
    void (*release_memory)(const uint8_t *memory);
    /// Premultiplied BGRA pixels, or NULL to hide the pointer.
    void (*set_cursor)(uint32_t screen, const uint8_t *pixels, uint32_t width, uint32_t height, uint32_t hot_x, uint32_t hot_y);
};
bool krun_gpu_set_host_screen(struct host_screen screen);  // before the VM starts
// Video for the Mac's media engine (see host_video.rs there). `submit` gets what Linux's driver sent, with the memory it's about.
struct memory { uint8_t *at; size_t size; };
struct host_video {
    void (*submit)(uint32_t context, const struct memory *memory, size_t count, const uint8_t *command, size_t size);
    void (*release_memory)(const uint8_t *memory);  // it goes away: returns once nothing uses it
    void (*end_context)(uint32_t context);
};
bool krun_gpu_set_host_video(struct host_video video);     // before the VM starts
bool krun_gpu_displays_changed(void);                      // Linux asks for display_info again
// The balloon of a system that doesn't give memory back by itself: how many pages of 4 KiB the guest should give back, and what it says, by VIRTIO_BALLOON_S_* tag
// (UINT64_MAX for none) with the pages it had given then. Both false until its driver starts.
bool krun_balloon_set_target(uint32_t pages);
bool krun_balloon_stats(uint64_t *stats, size_t count, uint32_t *pages);
void krun_balloon_deflate_on_oom(void);  // before its device is made: Linux takes pages back rather than stop programs
void *krun_snd_device_new(KrunError *err);
// A shared folder of links, each of which the guest sees as what it points to.
KrunResult krun_fs_device_set_root_links(KrunFsDevice handle, bool root_links, KrunError *err);
void *krun_hda_device_new(KrunError *err);  // an Intel HD Audio card, which Windows has a driver for
// The same for a machine with UEFI firmware, which starts Windows: its flash, and the screen it draws on, which is
// memory that lasts as long as the VM.
void *krun_pci_device_manager_new(void);
void krun_gpu_is_vga(void);  // before the GPU is made: Linux takes the firmware's screen away for its driver
void krun_payload_set_firmware_vars(KrunPayload payload, KrunPath path);
bool krun_press_power_button(void);  // Windows shuts down
bool krun_set_boot_screen(void (*show)(const uint8_t *pixels, uint32_t width, uint32_t height, uint32_t stride));  // before the VM starts
