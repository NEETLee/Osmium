#pragma once

#include "OsmiumCommon.h"
#include "OsmiumNative.h"
#include <atomic>
#include <mutex>
#include <set>
#include <string>
#include <thread>

namespace osmium
{
    class VirtualDisplayManager
    {
    public:
        static VirtualDisplayManager& Instance();

        bool IsDriverInstalled(bool* outIsRunning = nullptr);
        bool IsDriverReady(uint32_t* outActiveCount = nullptr);
        bool EnsureDriverInstalled();
        bool UninstallDriver();

        bool PlugDisplay(
            int width,
            int height,
            int refreshHz,
            int physicalWidthMm,
            int physicalHeightMm,
            OsmiumVirtualDisplayInfo& outInfo);

        bool UnplugDisplay(uint32_t slotId);
        void UnplugAll();

    private:
        VirtualDisplayManager() = default;
        ~VirtualDisplayManager();

        HANDLE OpenDeviceHandle();
        void EnsureHeartbeatStartedLocked();
        void StopHeartbeatThread();
        void HeartbeatLoop();

        bool ActivateAndLocateDisplay(
            LUID adapterLuid,
            UINT targetId,
            int width,
            int height,
            int refreshHz,
            OsmiumVirtualDisplayInfo& outInfo);

        std::mutex m_Mutex;
        std::set<uint32_t> m_ActiveSlots;
        std::atomic<bool> m_HeartbeatStop{false};
        HANDLE m_HeartbeatWakeEvent = nullptr;
        std::thread m_HeartbeatThread;
    };
}
