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

    // WAN keeps the user's resolution; bitrate alone adapts to the path.
    inline constexpr WanVideoProfile kWanVideoProfiles[] = {
        {0, 0, 0, 0},
    };
    inline constexpr int kWanFullProfile = 0;
    inline constexpr int kWanMinBitrateKbps = 500;
    inline constexpr int kWanStartBitrateKbps = 500;

    constexpr int DecreaseWanBitrateKbps(int bitrateKbps, int percent)
    {
        return (std::max)(kWanMinBitrateKbps, bitrateKbps * percent / 100);
    }

    // Startup (no congestion seen yet) doubles per step; after a cut it probes +25%.
    constexpr int IncreaseWanBitrateKbps(int bitrateKbps, int configuredBitrateKbps, bool startup)
    {
        const int stepKbps = startup ? bitrateKbps : std::clamp(bitrateKbps / 4, 60, 3000);
        return (std::min)(configuredBitrateKbps, bitrateKbps + stepKbps);
    }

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
