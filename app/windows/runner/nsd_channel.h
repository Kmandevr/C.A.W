// The `caw/nsd` method channel on Windows (see nsd_channel.cpp): LAN session advertising and discovery over
// the Win32 DNS-SD API, with the same calls and callbacks as Android's LanDiscovery.kt.
#ifndef RUNNER_NSD_CHANNEL_H_
#define RUNNER_NSD_CHANNEL_H_

#include <flutter/binary_messenger.h>
#include <windows.h>

// Registers the channel on |messenger|. DNS-SD callbacks arrive on system threads and are handed to the
// platform thread through window messages posted to |window|, which must pass them to HandleNsdMessage.
void RegisterNsdChannel(flutter::BinaryMessenger* messenger, HWND window);

// Cancels any browse, withdraws any advertisement and drops the channel (the window's OnDestroy).
void UnregisterNsdChannel();

// Handles this channel's window messages (its wake-up and its timer); true when |message| was one of them.
bool HandleNsdMessage(UINT message, WPARAM wparam);

#endif  // RUNNER_NSD_CHANNEL_H_
