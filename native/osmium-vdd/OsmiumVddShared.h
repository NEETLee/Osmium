#pragma once

#include <stdint.h>

#ifndef CTL_CODE
#include <winioctl.h>
#endif

static const GUID GUID_DEVINTERFACE_OSMIUM_VDD = {
    0x8f6e4a21, 0x7c3b, 0x4b9e, {0x9a, 0x1f, 0x2e, 0x5c, 0x7d, 0x8b, 0x1a, 0x04}
};

#define OSMIUM_VDD_HARDWARE_ID L"ROOT\\OSMIUM\\VDD"
#define OSMIUM_VDD_INF_NAME L"OsmiumVdd.inf"
#define OSMIUM_VDD_DRIVER_VERSION 0x00010000U
#define OSMIUM_VDD_MAX_MONITORS 8U

#define IOCTL_OSMIUM_VDD_PLUG_MONITOR \
    CTL_CODE(FILE_DEVICE_UNKNOWN, 0x801, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define IOCTL_OSMIUM_VDD_UNPLUG_MONITOR \
    CTL_CODE(FILE_DEVICE_UNKNOWN, 0x802, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define IOCTL_OSMIUM_VDD_UNPLUG_ALL \
    CTL_CODE(FILE_DEVICE_UNKNOWN, 0x803, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define IOCTL_OSMIUM_VDD_HEARTBEAT \
    CTL_CODE(FILE_DEVICE_UNKNOWN, 0x804, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define IOCTL_OSMIUM_VDD_QUERY_STATUS \
    CTL_CODE(FILE_DEVICE_UNKNOWN, 0x805, METHOD_BUFFERED, FILE_ANY_ACCESS)

#pragma pack(push, 8)

typedef struct OsmiumVddPlugRequest
{
    uint32_t structSize;
    uint32_t width;
    uint32_t height;
    uint32_t refreshHz;
    uint32_t physicalWidthMm;
    uint32_t physicalHeightMm;
    uint32_t leaseMs;
    uint32_t reserved;
} OsmiumVddPlugRequest;

typedef struct OsmiumVddPlugResponse
{
    uint32_t structSize;
    uint32_t slotId;
    uint32_t adapterLuidLow;
    int32_t adapterLuidHigh;
    uint32_t targetId;
    uint32_t activeCount;
} OsmiumVddPlugResponse;

typedef struct OsmiumVddUnplugRequest
{
    uint32_t structSize;
    uint32_t slotId;
} OsmiumVddUnplugRequest;

typedef struct OsmiumVddHeartbeatRequest
{
    uint32_t structSize;
    uint32_t slotMask;
    uint32_t leaseMs;
    uint32_t reserved;
} OsmiumVddHeartbeatRequest;

typedef struct OsmiumVddStatusResponse
{
    uint32_t structSize;
    uint32_t driverVersion;
    uint32_t adapterReady;
    uint32_t maxMonitors;
    uint32_t activeSlotMask;
    uint32_t activeCount;
} OsmiumVddStatusResponse;

#pragma pack(pop)
