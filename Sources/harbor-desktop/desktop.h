#pragma once
#import <Foundation/Foundation.h>
#include "HarborScreen.h"

// screen.m: what Linux draws, for the app to show, and the app's input. vm.m: the VM itself.
bool screen_start(const char *name, const char *socket_path);
int screen_add_devices(int ctx, int width, int height, int dpi, int refresh);  // 0, or a libkrun error
/// The console port of Linux's SPICE agent: ends of pipes for libkrun.
bool agent_start(int *guest_reads, int *guest_writes);
void agent_send(NSData *message);              // from the app
void screen_agent_message(NSData *message);    // to the app
