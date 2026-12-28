// Minimal DDC/CI volume wrapper built on the transport code from m1ddc
// (https://github.com/waydabber/m1ddc, MIT licensed; see LICENSE-m1ddc).

@import Foundation;
@import CoreGraphics;

#include "CDDC.h"
#include "avservice.h"
#include "i2c.h"
#include "ioregistry.h"

#include <string.h>

static IOAVServiceRef gService = NULL;
static UInt32 gChipAddress = DDC_CHIP_ADDRESS_DEFAULT;
static char gDisplayName[128] = {0};
static int gMaxVolume = 100;

static void resetCache(void) {
    if (gService != NULL) {
        CFRelease(gService);
        gService = NULL;
    }
    gChipAddress = DDC_CHIP_ADDRESS_DEFAULT;
    gDisplayName[0] = '\0';
    gMaxVolume = 100;
}

static void rememberName(NSString *name) {
    const char *utf8 = name.UTF8String ?: "";
    strlcpy(gDisplayName, utf8, sizeof(gDisplayName));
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

static BOOL selectDDCDisplay(const char *preferredName) {
    DisplayInfos displays[MAX_DISPLAYS];
    int count = getOnlineDisplayInfos(displays);
    NSString *wanted = preferredName ? [NSString stringWithUTF8String:preferredName] : nil;

    IOAVServiceRef fallbackService = NULL;
    UInt32 fallbackChip = DDC_CHIP_ADDRESS_DEFAULT;
    NSString *fallbackName = nil;
    int fallbackMax = 100;

    for (int i = 0; i < count; i++) {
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

        NSString *name = displays[i].productName ?: @"";
        BOOL matches = wanted != nil && [name caseInsensitiveCompare:wanted] == NSOrderedSame;
        if (matches) {
            if (fallbackService != NULL) {
                CFRelease(fallbackService);
            }
            gService = transport.service;
            gChipAddress = transport.chipAddress;
            rememberName(name);
            gMaxVolume = value.maxValue;
            return YES;
        }

        if (fallbackService == NULL) {
            fallbackService = transport.service;
            fallbackChip = transport.chipAddress;
            fallbackName = [name copy];
            fallbackMax = value.maxValue;
        } else {
            CFRelease(transport.service);
        }
    }

    if (fallbackService != NULL) {
        gService = fallbackService;
        gChipAddress = fallbackChip;
        rememberName(fallbackName);
        gMaxVolume = fallbackMax;
        return YES;
    }

    // Last resort: the legacy default AVService (works on the main display on
    // many Apple Silicon setups even when the display list is unavailable).
    IOAVServiceRef service = getDefaultDisplayAVService();
    if (service != NULL) {
        DDCTransport transport = {service, DDC_CHIP_ADDRESS_DEFAULT};
        DDCValue value = {-1, -1};
        if (readVCP(transport, VOLUME, &value) == DDC_REPLY_OK && value.maxValue > 0) {
            gService = service;
            gChipAddress = DDC_CHIP_ADDRESS_DEFAULT;
            gDisplayName[0] = '\0';
            gMaxVolume = value.maxValue;
            return YES;
        }
        CFRelease(service);
    }

    return NO;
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

    if (gService == NULL && !selectDDCDisplay(preferredName)) {
        return -2;
    }

    DDCTransport transport = {gService, gChipAddress};
    DDCValue volume = {-1, -1};
    DDCReplyStatus volumeStatus = readVCP(transport, VOLUME, &volume);
    if (volumeStatus != DDC_REPLY_OK || volume.curValue < 0 || volume.maxValue <= 0) {
        resetCache();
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

int ddc_volume_set(int value) {
    if (gService == NULL) {
        return -1;
    }
    if (value < 0) {
        value = 0;
    }
    if (gMaxVolume > 0 && value > gMaxVolume) {
        value = gMaxVolume;
    }

    DDCTransport transport = {gService, gChipAddress};
    DDCPacket packet = createDDCPacket(VOLUME);
    prepareDDCWrite(&packet, (UInt16)value);
    IOReturn err = performDDCWriteAtChipAddress(transport.service, transport.chipAddress, &packet);
    if (err != kIOReturnSuccess) {
        resetCache();
        return -2;
    }
    return 0;
}

int ddc_mute_set(int muted) {
    if (gService == NULL) {
        return -1;
    }

    DDCTransport transport = {gService, gChipAddress};
    DDCPacket packet = createDDCPacket(MUTE);
    prepareDDCWrite(&packet, muted ? 1 : 2);
    IOReturn err = performDDCWriteAtChipAddress(transport.service, transport.chipAddress, &packet);
    if (err != kIOReturnSuccess) {
        resetCache();
        return -2;
    }
    return 0;
}

void ddc_reset(void) {
    resetCache();
}
