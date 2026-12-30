// Minimal DDC/CI volume wrapper built on the transport code from m1ddc
// (https://github.com/waydabber/m1ddc, MIT licensed; see LICENSE-m1ddc).

@import Foundation;
@import CoreGraphics;

#include "CDDC.h"
#include "avservice.h"
#include "i2c.h"
#include "ioregistry.h"

#include <pthread.h>
#include <string.h>

static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static IOAVServiceRef gService = NULL;
static UInt32 gChipAddress = DDC_CHIP_ADDRESS_DEFAULT;
static char gDisplayName[128] = {0};
static char gPreferredName[128] = {0};
static int gMaxVolume = 100;

static void resetCacheLocked(void) {
    if (gService != NULL) {
        CFRelease(gService);
        gService = NULL;
    }
    gChipAddress = DDC_CHIP_ADDRESS_DEFAULT;
    gDisplayName[0] = '\0';
    gPreferredName[0] = '\0';
    gMaxVolume = 100;
}

static void rememberString(char *dst, size_t size, NSString *value) {
    const char *utf8 = value.UTF8String ?: "";
    strlcpy(dst, utf8, size);
}

static DDCReplyStatus readVCP(DDCTransport transport, UInt8 code, DDCValue *outValue) {
    DDCPacket packet = createDDCPacket(code);
    prepareDDCRead(&packet);

    for (int attempt = 1; attempt <= DDC_READ_ATTEMPTS; ++attempt) {
        if (attempt > 1) {
            usleep(DDC_RETRY_WAIT);
        }
        IOReturn err = performDDCWriteAtChipAddress(transport.service, transport.chipAddress, &packet);
        if (err != kIOReturnSuccess) {
            continue;
        }

        DDCPacket readPacket = {};
        readPacket.inputAddr = packet.inputAddr;
        err = performDDCReadAtChipAddress(transport.service, transport.chipAddress, &readPacket);
        if (err != kIOReturnSuccess) {
            continue;
        }

        DDCReplyStatus reply = checkDDCReplyWithInputAddress(readPacket.data, packet.data[2], packet.inputAddr);
        if (reply == DDC_REPLY_OK) {
            *outValue = convertI2CtoDDC((char *)readPacket.data);
            return DDC_REPLY_OK;
        }
        if (reply == DDC_REPLY_UNSUPPORTED) {
            return DDC_REPLY_UNSUPPORTED;
        }
    }
    return DDC_REPLY_INVALID;
}

typedef struct {
    IOAVServiceRef service;
    UInt32 chipAddress;
    int maxVolume;
    NSString *name; // non-owning; valid while the display list is alive
} DDCCandidate;

static BOOL selectDDCDisplay(const char *preferredName) {
    DisplayInfos displays[MAX_DISPLAYS];
    memset(displays, 0, sizeof(displays));
    int count = getOnlineDisplayInfos(displays);

    NSString *wanted = (preferredName != NULL && preferredName[0] != '\0')
        ? [NSString stringWithUTF8String:preferredName]
        : nil;

    DDCCandidate candidates[MAX_DISPLAYS];
    int candidateCount = 0;
    for (int i = 0; i < count && candidateCount < MAX_DISPLAYS; i++) {
        DDCTransport transport = getDisplayDDCTransport(&displays[i]);
        if (transport.service == NULL) {
            continue;
        }

        DDCValue value = {-1, -1};
        DDCReplyStatus status = readVCP(transport, VOLUME, &value);
        if (status != DDC_REPLY_OK || value.curValue < 0 || value.maxValue <= 0) {
            CFRelease(transport.service);
            continue;
        }

        candidates[candidateCount].service = transport.service;
        candidates[candidateCount].chipAddress = transport.chipAddress;
        candidates[candidateCount].maxVolume = value.maxValue;
        candidates[candidateCount].name = displays[i].productName ?: @"";
        candidateCount++;
    }

    int chosen = -1;
    if (wanted != nil && wanted.length > 0) {
        for (int i = 0; i < candidateCount && chosen < 0; i++) {
            if ([candidates[i].name caseInsensitiveCompare:wanted] == NSOrderedSame) {
                chosen = i;
            }
        }
        // CoreAudio sometimes decorates the device name, so try a looser
        // substring match before giving up on the preferred output.
        for (int i = 0; i < candidateCount && chosen < 0; i++) {
            NSString *name = candidates[i].name;
            if (name.length > 0 &&
                ([name rangeOfString:wanted options:NSCaseInsensitiveSearch].location != NSNotFound ||
                 [wanted rangeOfString:name options:NSCaseInsensitiveSearch].location != NSNotFound)) {
                chosen = i;
            }
        }
        // With a single DDC-capable display there is no ambiguity even if its
        // name differs from the audio device name.
        if (chosen < 0 && candidateCount == 1) {
            chosen = 0;
        }
    } else if (candidateCount > 0) {
        chosen = 0;
    }

    BOOL selected = NO;
    if (chosen >= 0) {
        gService = candidates[chosen].service;
        gChipAddress = candidates[chosen].chipAddress;
        gMaxVolume = candidates[chosen].maxVolume;
        rememberString(gDisplayName, sizeof(gDisplayName), candidates[chosen].name);
        selected = YES;
    }
    for (int i = 0; i < candidateCount; i++) {
        if (i != chosen) {
            CFRelease(candidates[i].service);
        }
    }
    releaseDisplayInfos(displays, count);

    if (selected) {
        rememberString(gPreferredName, sizeof(gPreferredName), wanted ?: @"");
        return YES;
    }

    // Last resort: the legacy default AVService (works on the main display on
    // many Apple Silicon setups even when the display list is unavailable).
    // Only used when no specific output was requested: driving the default
    // transport for a mismatched output would control the wrong monitor.
    if (wanted == nil || wanted.length == 0) {
        IOAVServiceRef service = getDefaultDisplayAVService();
        if (service != NULL) {
            DDCTransport transport = {service, DDC_CHIP_ADDRESS_DEFAULT};
            DDCValue value = {-1, -1};
            if (readVCP(transport, VOLUME, &value) == DDC_REPLY_OK && value.maxValue > 0) {
                gService = service;
                gChipAddress = DDC_CHIP_ADDRESS_DEFAULT;
                gDisplayName[0] = '\0';
                gPreferredName[0] = '\0';
                gMaxVolume = value.maxValue;
                return YES;
            }
            CFRelease(service);
        }
    }
    return NO;
}

static int readVolumeLocked(const char *preferredName,
                            int *outValue,
                            int *outMax,
                            int *outMuted,
                            char *outDisplayName,
                            size_t outDisplayNameSize) {
    const char *wanted = preferredName != NULL ? preferredName : "";
    if (gService != NULL && strncmp(gPreferredName, wanted, sizeof(gPreferredName)) != 0) {
        // Output device changed: the cached transport may belong to another display.
        resetCacheLocked();
    }
    if (gService == NULL && !selectDDCDisplay(wanted)) {
        return -2;
    }

    DDCTransport transport = {gService, gChipAddress};
    DDCValue volume = {-1, -1};
    DDCReplyStatus volumeStatus = readVCP(transport, VOLUME, &volume);
    if (volumeStatus != DDC_REPLY_OK || volume.curValue < 0 || volume.maxValue <= 0) {
        resetCacheLocked();
        return -3;
    }

    DDCValue mute = {-1, -1};
    DDCReplyStatus muteStatus = readVCP(transport, MUTE, &mute);
    BOOL muted = (muteStatus == DDC_REPLY_OK && mute.curValue == 1);

    gMaxVolume = volume.maxValue;
    *outValue = volume.curValue;
    *outMax = volume.maxValue;
    *outMuted = muted ? 1 : 0;
    if (outDisplayName != NULL && outDisplayNameSize > 0) {
        strlcpy(outDisplayName, gDisplayName, outDisplayNameSize);
    }
    return 0;
}

int ddc_volume_read(const char *preferredName,
                    int *outValue,
                    int *outMax,
                    int *outMuted,
                    char *outDisplayName,
                    size_t outDisplayNameSize) {
    if (outValue == NULL || outMax == NULL || outMuted == NULL) {
        return -1;
    }

    pthread_mutex_lock(&gLock);
    int result = readVolumeLocked(preferredName, outValue, outMax, outMuted, outDisplayName, outDisplayNameSize);
    pthread_mutex_unlock(&gLock);
    return result;
}

int ddc_volume_set(int value) {
    pthread_mutex_lock(&gLock);
    int result = 0;
    if (gService == NULL) {
        result = -1;
    } else {
        if (value < 0) {
            value = 0;
        }
        if (gMaxVolume > 0 && value > gMaxVolume) {
            value = gMaxVolume;
        }

        DDCTransport transport = {gService, gChipAddress};
        DDCPacket packet = createDDCPacket(VOLUME);
        prepareDDCWrite(&packet, (UInt16)value);
        if (performDDCWriteAtChipAddress(transport.service, transport.chipAddress, &packet) != kIOReturnSuccess) {
            resetCacheLocked();
            result = -2;
        }
    }
    pthread_mutex_unlock(&gLock);
    return result;
}

int ddc_mute_set(int muted) {
    pthread_mutex_lock(&gLock);
    int result = 0;
    if (gService == NULL) {
        result = -1;
    } else {
        DDCTransport transport = {gService, gChipAddress};
        DDCPacket packet = createDDCPacket(MUTE);
        prepareDDCWrite(&packet, muted ? 1 : 2);
        if (performDDCWriteAtChipAddress(transport.service, transport.chipAddress, &packet) != kIOReturnSuccess) {
            resetCacheLocked();
            result = -2;
        }
    }
    pthread_mutex_unlock(&gLock);
    return result;
}

void ddc_reset(void) {
    pthread_mutex_lock(&gLock);
    resetCacheLocked();
    pthread_mutex_unlock(&gLock);
}
