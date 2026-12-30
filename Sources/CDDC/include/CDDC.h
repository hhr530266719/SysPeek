#ifndef SYSPEEK_CDDC_H
#define SYSPEEK_CDDC_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Reads volume/mute state from a DDC/CI-capable external display.
///
/// `preferredName` may be NULL or the name of the current CoreAudio output
/// device (used to pick the matching display when several are attached).
/// Returns 0 on success, a negative value on failure. Calls are serialised
/// internally; they are still slow (I2C), so callers should not run them on
/// the main thread.
int ddc_volume_read(const char *preferredName,
                    int *outValue,
                    int *outMax,
                    int *outMuted,
                    char *outDisplayName,
                    size_t outDisplayNameSize);

/// Writes the display's volume VCP control (0x62). Returns 0 on success.
int ddc_volume_set(int value);

/// Writes the display's mute VCP control (0x8D): 1 = muted, 2 = unmuted.
int ddc_mute_set(int muted);

/// Forgets the cached display transport (call when the display disappears).
void ddc_reset(void);

#ifdef __cplusplus
}
#endif

#endif
