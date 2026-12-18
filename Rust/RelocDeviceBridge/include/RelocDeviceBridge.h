#ifndef RELOC_DEVICE_BRIDGE_H
#define RELOC_DEVICE_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*RLDevicePairingEvent)(const char *event_json, void *context);

/// Starts iOS 27 on-device Remote Pairing responder. Emits ready/connected/pin/completed/failed/cancelled JSON events.
uint64_t rl_device_pairing_start(const char *request_json, RLDevicePairingEvent callback, void *context);

/// Cancels an active on-device pairing session.
void rl_device_pairing_cancel(uint64_t handle);

typedef int32_t (*RLPoint)(void *, double *, double *, uint64_t);
void rl_dvt_standby(bool enabled);
bool rl_dvt_cached(void);
char *rl_dvt_run(const uint8_t *, size_t, RLPoint, void *, const char *, bool);
int32_t rl_dvt_stage(void);
/// Frees a C string allocated by this bridge.
void rl_string_free(char *value);

#ifdef __cplusplus
}
#endif

#endif
