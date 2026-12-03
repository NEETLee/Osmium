#include "VideoReassembler.h"
#include "VideoKeyframeRepair.h"
#include "WanVideoPolicy.h"

#include <cassert>
#include <vector>

int main()
{
    using namespace osmium;
    mobile::VideoReassembler reassembler;
    mobile::AssembledVideoFrame assembled;
    constexpr size_t stride = 1152;
    const std::vector<uint8_t> frame(stride * 2 + 17, 42);
    proto::VideoChunkHeader chunk{};
    chunk.frameId = 1;
    chunk.totalChunks = 3;
    chunk.isKeyFrame = 1;
    chunk.chunkIndex = 0;
    assert(!reassembler.PushChunk(&chunk, frame.data(), stride, 1000, assembled));
    chunk.chunkIndex = 2;
    assert(!reassembler.PushChunk(&chunk, frame.data() + stride * 2, 17, 1000, assembled));

    proto::VideoKeyChunkNackPayload nack{};
    bool first = false;
    assert(reassembler.CollectKeyframeNack(1050, 186, nack, first) == 0);
    assert(reassembler.CollectKeyframeNack(1168, 186, nack, first) ==
           proto::kVideoKeyChunkNackHeaderSize + sizeof(uint16_t));
    assert(first && nack.frameId == 1 && nack.missingCount == 1 && nack.missingIndices[0] == 1);
    assert(reassembler.CollectKeyframeNack(1200, 186, nack, first) == 0);

    chunk.chunkIndex = 1;
    assert(reassembler.PushChunk(&chunk, frame.data() + stride, stride, 1400, assembled));
    assert(assembled.payload == frame);
    assert(reassembler.CollectKeyframeNack(1500, 186, nack, first) == 0);

    using namespace osmium::video;
    static_assert(SelectWanVideoProfile(kWanFullProfile, kWanStartBitrateKbps, false, 24000) == kWanFullProfile);
    static_assert(SelectWanVideoProfile(kWanFullProfile, 400, false, 24000) == 1);
    static_assert(SelectWanVideoProfile(kWanFullProfile, kWanMinBitrateKbps, false, 24000) == 0);
    static_assert(SelectWanVideoProfile(1, 500, true, 24000) == 1);
    static_assert(SelectWanVideoProfile(1, 600, false, 24000) == 1);
    static_assert(SelectWanVideoProfile(1, 600, true, 24000) == kWanFullProfile);
    static_assert(IncreaseWanBitrateKbps(kWanStartBitrateKbps, 24000, true) == 1000);
    static_assert(IncreaseWanBitrateKbps(16000, 20000, true) == 20000);
    static_assert(IncreaseWanBitrateKbps(800, 24000, false) == 1000);
    static_assert(IncreaseWanBitrateKbps(795, 900, false) == 900);
    static_assert(DecreaseWanBitrateKbps(kWanStartBitrateKbps, 55) == 275);
    static_assert(DecreaseWanBitrateKbps(240, 55) == kWanMinBitrateKbps);
    static_assert(WanPacingRateKbps(kWanMinBitrateKbps, 2) == 180);
    static_assert(WanPacingRateKbps(600, 2) == 600);
    static_assert(IsVideoReassemblyStalled(2200, 1000, 2190, 60));
    static_assert(!IsVideoReassemblyStalled(1700, 1000, 1690, 60));
    static_assert(!IsVideoReassemblyStalled(2200, 1000, 1000, 60));
    static_assert(!IsVideoReassemblyStalled(3500, 1000, 1100, 60));
    static_assert(!IsVideoReassemblyStalled(2200, 0, 2190, 60));

    // Reproduce a large keyframe on the 1.5 Mbps route with two lost chunks.
    reassembler.Reset();
    const std::vector<uint8_t> wanFrame(52 * 1024, 37);
    constexpr size_t wanStride = proto::kMaxWanCongestedVideoChunkPayload;
    chunk.frameId = 2;
    chunk.totalChunks = static_cast<uint16_t>((wanFrame.size() + wanStride - 1) / wanStride);
    WanPacketPacer pacer;
    const uint64_t startUs = 2000000;
    uint64_t sendUs = startUs;
    for (uint16_t i = 0; i < chunk.totalChunks; ++i)
    {
        const auto offset = i * wanStride;
        const auto size = (std::min)(wanStride, wanFrame.size() - offset);
        sendUs = pacer.ReadyAt(sendUs);
        pacer.ScheduleNext(sendUs, size + sizeof(chunk) + sizeof(proto::EncryptedFrameHeader) + 28,
                           WanPacingRateKbps(1500, 2));
        if (i == 1 || i == chunk.totalChunks - 1) continue;
        chunk.chunkIndex = i;
        assert(!reassembler.PushChunk(&chunk, wanFrame.data() + offset, size, sendUs / 1000, assembled));
    }
    assert(sendUs > startUs + 150000);
    const uint64_t repairMs = sendUs / 1000 + 90;
    assert(!reassembler.PurgeStale(repairMs, 30));
    assert(reassembler.CollectKeyframeNack(repairMs, 30, nack, first) ==
           proto::kVideoKeyChunkNackHeaderSize + 2 * sizeof(uint16_t));
    assert(first && nack.frameId == 2 && nack.missingCount == 2);
    assert(nack.missingIndices[0] == 1 && nack.missingIndices[1] == chunk.totalChunks - 1);
    const uint64_t lateRepairMs = startUs / 1000 + 510;
    assert(!reassembler.PurgeStale(lateRepairMs, 30));
    for (uint16_t i = 0; i < nack.missingCount; ++i)
    {
        chunk.chunkIndex = nack.missingIndices[i];
        const auto offset = chunk.chunkIndex * wanStride;
        const auto size = (std::min)(wanStride, wanFrame.size() - offset);
        assert(reassembler.PushChunk(&chunk, wanFrame.data() + offset, size, lateRepairMs, assembled)
               == (i == nack.missingCount - 1));
    }
    assert(assembled.payload == wanFrame);
    assert(KeyframeRepairDeadlineMs(2000, 2600, 2740, 30) == 2800);

    chunk.frameId = 3;
    chunk.chunkIndex = 0;
    assert(!reassembler.PushChunk(&chunk, wanFrame.data(), wanStride, 3000, assembled));
    assert(!reassembler.PushChunk(&chunk, wanFrame.data(), wanStride, 3490, assembled));
    assert(reassembler.PurgeStale(3501, 30));
}
