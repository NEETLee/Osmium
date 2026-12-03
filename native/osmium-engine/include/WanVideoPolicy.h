#pragma once

#include <algorithm>
#include <cstdint>

namespace osmium::video
{
    struct WanVideoProfile
    {
        int maxBitrateKbps;
        int width;
        int height;
        int fps;
    };

    inline constexpr WanVideoProfile kWanVideoProfiles[] = {
        {2500, 854, 480, 30},
        {5000, 1280, 720, 45},
        {12000, 1920, 1080, 60},
        {0, 0, 0, 0},
    };
    inline constexpr int kWanFullProfile = 3;

    constexpr int SelectWanVideoProfile(int current, int bitrateKbps, bool allowIncrease,
                                        int configuredBitrateKbps)
    {
        while (current > 0 && bitrateKbps <= kWanVideoProfiles[current - 1].maxBitrateKbps)
            --current;
        while (allowIncrease && current < kWanFullProfile &&
               bitrateKbps > kWanVideoProfiles[current].maxBitrateKbps &&
               (bitrateKbps >= configuredBitrateKbps ||
                bitrateKbps > kWanVideoProfiles[current].maxBitrateKbps * 5 / 4))
            ++current;
        return current;
    }

    constexpr uint64_t WanPacingRateKbps(int bitrateKbps, int congestionLevel)
    {
        const auto rateKbps = static_cast<uint64_t>((std::max)(600, bitrateKbps));
        if (congestionLevel >= 2) return rateKbps;
        if (congestionLevel == 1) return rateKbps * 12 / 10;
        return rateKbps * 15 / 10;
    }

    struct WanPacketPacer
    {
        uint64_t nextSendUs = 0;

        constexpr uint64_t ReadyAt(uint64_t nowUs) const
        {
            return (std::max)(nowUs, nextSendUs);
        }

        constexpr void ScheduleNext(uint64_t nowUs, uint64_t wireBytes, uint64_t rateKbps)
        {
            const uint64_t spacingUs = (wireBytes * 8000 + rateKbps - 1) / rateKbps;
            nextSendUs = nowUs + (std::max)(uint64_t{80}, spacingUs);
        }
    };
}
