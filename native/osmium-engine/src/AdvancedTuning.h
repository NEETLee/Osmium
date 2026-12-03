#pragma once

#include <atomic>
#include <cstdint>

namespace osmium
{
    struct AdvancedTuningState
    {
        std::atomic<int32_t> kcpIntervalMs{10};
        std::atomic<int32_t> kcpMinRtoMs{20};
        std::atomic<int32_t> kcpWndSize{128};
        std::atomic<int32_t> swapChainBufferCount{2};
        std::atomic<int32_t> presentSyncMode{0};
        std::atomic<int32_t> swDecodeThreads{4};
        std::atomic<int32_t> hostGpuZeroCopyEncode{1};
        std::atomic<int32_t> hostFecMode{0};
        std::atomic<int32_t> hostCaptureMode{0};
    };

    inline AdvancedTuningState& GetAdvancedTuning()
    {
        static AdvancedTuningState s_State;
        return s_State;
    }
}
