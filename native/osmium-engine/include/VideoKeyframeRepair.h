#pragma once

#include <algorithm>
#include <cstdint>

namespace osmium::video
{
    inline uint64_t KeyframeRepairTimeoutMs(uint64_t rttMs)
    {
        return (std::clamp)(rttMs * 4 + 350, uint64_t{500}, uint64_t{1400});
    }

    inline uint64_t KeyframeRepairDeadlineMs(uint64_t firstMs, uint64_t lastChunkMs,
                                            uint64_t lastNackMs, uint64_t rttMs)
    {
        const uint64_t base = firstMs + KeyframeRepairTimeoutMs(rttMs);
        const uint64_t grace = (std::clamp)(rttMs + 100, uint64_t{150}, uint64_t{400});
        // Give a recent repair a round trip to finish, with a fixed upper bound.
        const uint64_t latest = (std::min)(base + 300, firstMs + 1400);
        const uint64_t progress = (std::max)(lastChunkMs, lastNackMs);
        return (std::clamp)(progress + grace, base, latest);
    }
}
