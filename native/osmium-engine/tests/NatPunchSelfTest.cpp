// Build: cl /nologo /O2 /std:c++20 /EHsc /I..\include NatPunchSelfTest.cpp
#include "OsmiumNatPunch.h"

#include <cstdio>
#include <set>

using namespace osmium::natpunch;

static int g_Failures = 0;

#define CHECK(cond)                                                           \
    do                                                                        \
    {                                                                         \
        if (!(cond))                                                          \
        {                                                                     \
            std::printf("FAIL %s:%d  %s\n", __FILE__, __LINE__, #cond);      \
            ++g_Failures;                                                     \
        }                                                                     \
    } while (0)

static StunObservation Obs(int seq, uint32_t server, uint32_t ip, uint16_t port)
{
    return StunObservation{seq, server, 3478, ip, port};
}

int main()
{
    const uint32_t ip = 0x01020304, ip2 = 0x01020305;

    CHECK(ClassifyNat({}).kind == NatKind::Unknown);
    CHECK(ClassifyNat({Obs(0, 1, ip, 5000)}).kind == NatKind::Unknown);
    CHECK(ClassifyNat({Obs(0, 1, ip, 5000), Obs(1, 1, ip, 6000)}).kind == NatKind::Unknown); // same server twice

    auto cone = ClassifyNat({Obs(0, 1, ip, 5000), Obs(1, 2, ip, 5000), Obs(2, 3, ip, 5000)});
    CHECK(cone.kind == NatKind::Cone);
    CHECK(cone.basePort == 5000);

    auto inc = ClassifyNat({Obs(0, 1, ip, 5000), Obs(1, 2, ip, 5001), Obs(2, 3, ip, 5002)});
    CHECK(inc.kind == NatKind::SymEasy && inc.delta == 1 && inc.basePort == 5002);

    auto gap = ClassifyNat({Obs(0, 1, ip, 5000), Obs(2, 3, ip, 5004)}); // middle server silent
    CHECK(gap.kind == NatKind::SymEasy && gap.delta == 2);

    auto dec = ClassifyNat({Obs(1, 2, ip, 7998), Obs(0, 1, ip, 8000)});
    CHECK(dec.kind == NatKind::SymEasy && dec.delta == -2 && dec.basePort == 7998);

    CHECK(ClassifyNat({Obs(0, 1, ip, 5000), Obs(1, 2, ip, 31000)}).kind == NatKind::SymHard);
    CHECK(ClassifyNat({Obs(0, 1, ip, 5000), Obs(1, 2, ip, 5003), Obs(2, 3, ip, 4999)}).kind == NatKind::SymHard);
    CHECK(ClassifyNat({Obs(0, 1, ip, 5000), Obs(1, 2, ip2, 5000)}).kind == NatKind::SymHard);
    CHECK(ClassifyNat({Obs(-1, 1, ip, 5000), Obs(-1, 2, ip, 5001)}).kind == NatKind::SymHard);

    // Split-tunnel proxy tolerance: 2 domestic STUN servers agree on real ISP IP while 1 foreign
    // STUN server returns a proxy IP -> classify using the dominant agreeing IP (Cone, not SymHard).
    auto splitCone = ClassifyNat({Obs(0, 1, ip, 5000), Obs(1, 2, ip, 5000), Obs(2, 3, ip2, 41234)});
    CHECK(splitCone.kind == NatKind::Cone && splitCone.publicIp == ip && splitCone.basePort == 5000);

    // EasyTier extra_bind_test confirmation: reordered same-socket replies inside kMaxEasySpan
    // confirmed by a nearby fresh socket port -> SymEasy with freshest basePort.
    auto reorderedEasy = ClassifyNat({Obs(0, 1, ip, 5000), Obs(1, 2, ip, 5003), Obs(2, 3, ip, 5001)}, 5006);
    CHECK(reorderedEasy.kind == NatKind::SymEasy && reorderedEasy.delta == 1 && reorderedEasy.basePort == 5006);
    auto reorderedDec = ClassifyNat({Obs(0, 1, ip, 5003), Obs(1, 2, ip, 5000)}, 4996);
    CHECK(reorderedDec.kind == NatKind::SymEasy && reorderedDec.delta == -3 && reorderedDec.basePort == 4996);
    auto jumpedHard = ClassifyNat({Obs(0, 1, ip, 5000), Obs(1, 2, ip, 5001)}, 31000);
    CHECK(jumpedHard.kind == NatKind::SymHard);

    CHECK(NatCandidatePort({Obs(0, 1, ip, 5000), Obs(1, 2, ip, 5001), Obs(2, 3, ip, 5002)}, 5000) == 5002);
    CHECK(NatCandidatePort({Obs(0, 1, ip, 5000), Obs(1, 2, ip, 5000)}, 5000) == 0);
    CHECK(NatCandidatePort({Obs(0, 1, ip, 5000), Obs(1, 2, ip, 5001)}, 5000, ip, 5006) == 5006);

    NatKind k{};
    int d = 0;
    CHECK(EncodeNatType(cone).empty());
    CHECK(EncodeNatType(inc) == "nat-s+1");
    CHECK(EncodeNatType(dec) == "nat-s-2");
    CHECK(EncodeNatType(NatInfo{NatKind::SymHard}) == "nat-sh");
    CHECK(DecodeNatType("nat-s+1", k, d) && k == NatKind::SymEasy && d == 1);
    CHECK(DecodeNatType("nat-s-2", k, d) && k == NatKind::SymEasy && d == -2);
    CHECK(DecodeNatType("nat-sh", k, d) && k == NatKind::SymHard);
    CHECK(!DecodeNatType("srflx", k, d));
    CHECK(!DecodeNatType("nat-s+0", k, d));
    CHECK(!DecodeNatType("nat-s+99", k, d));
    CHECK(!DecodeNatType("nat-s+1x", k, d));
    CHECK(EncodeNatType(inc).size() <= 24); // server truncates candidate types at 24 chars

    // Cone/Unknown <-> Cone/Unknown needs no symmetric plan.
    CHECK(PlanPunch(cone, NatKind::Cone, 0, 0).IsDefault());
    CHECK(PlanPunch(NatInfo{}, NatKind::Unknown, 0, 0).IsDefault());

    // EasyTier SymToCone:
    // - Cone/Unknown facing Sym stays on m_Sock4 (0 extra sockets) and sprays predicted/random ports.
    auto coneVsEasy = PlanPunch(cone, NatKind::SymEasy, 2, 6000);
    CHECK(coneVsEasy.mode == PunchMode::SymToCone_ConeSide && coneVsEasy.extraSockets == 0 &&
          coneVsEasy.sprayPeerPorts && !coneVsEasy.peerPorts.empty() && coneVsEasy.sweepPorts &&
          coneVsEasy.sweepDelayMs > 0);
    auto coneVsHard = PlanPunch(cone, NatKind::SymHard, 0, 6000);
    CHECK(coneVsHard.mode == PunchMode::SymToCone_ConeSide && coneVsHard.extraSockets == 0 &&
          !coneVsHard.sprayPeerPorts && coneVsHard.sweepPorts &&
          coneVsHard.sweepPortsPerSocket == kSymToConeSweepPorts);
    NatInfo fullCone = cone;
    fullCone.filtering = NatFiltering::FullCone;
    CHECK(PlanPunch(fullCone, NatKind::SymHard, 0, 6000).sweepDelayMs > 0);

    // - Sym facing Cone/Unknown opens extra sockets sending ONLY to Cone's fixed srflx (no sweep).
    auto symVsCone = PlanPunch(inc, NatKind::Cone, 0, 0);
    CHECK(symVsCone.mode == PunchMode::SymToCone_SymSide && symVsCone.extraSockets == kSymToConeSockets &&
          !symVsCone.sweepPorts);
    auto hardVsUnknown = PlanPunch(NatInfo{NatKind::SymHard}, NatKind::Unknown, 0, 0);
    CHECK(hardVsUnknown.mode == PunchMode::SymToCone_SymSide && hardVsUnknown.extraSockets == kSymToConeSockets &&
          !hardVsUnknown.sweepPorts);

    // EasyTier BothEasySym: single-port deterministic anchors (zero stride gaps on delta=±2..±4) + fallback sweep.
    auto easyEasy = PlanPunch(inc, NatKind::SymEasy, 2, 6000);
    CHECK(easyEasy.mode == PunchMode::BothEasySym && easyEasy.extraSockets == kBothEasySymSockets);
    CHECK(easyEasy.anchorWave0.size() == 1 && easyEasy.anchorWave0.front() == 6090);
    CHECK(easyEasy.anchorWave1.size() == 1 && easyEasy.anchorWave1.front() == 6330);
    CHECK(easyEasy.sweepPorts && easyEasy.sweepDelayMs > easyEasy.anchorWave1DelayMs);

    // SymHard <-> SymHard / SymEasy: router-safe socket & sweep budget.
    auto hardHard = PlanPunch(NatInfo{NatKind::SymHard}, NatKind::SymHard, 0, 6000);
    CHECK(hardHard.mode == PunchMode::SymToSymHard && hardHard.extraSockets == kHardSymSockets &&
          hardHard.sweepPorts && hardHard.sweepPortsPerSocket == kHardSymPortsPerSocket);
    CHECK(hardHard.peerPorts.empty() && hardHard.minTimeoutMs >= 2000);

    auto hardEasy = PlanPunch(NatInfo{NatKind::SymHard}, NatKind::SymEasy, -1, 9000);
    CHECK(hardEasy.mode == PunchMode::SymToSymHard && hardEasy.extraSockets == kHardSymSockets &&
          hardEasy.sweepPorts && hardEasy.sprayPeerPorts);
    CHECK(!hardEasy.peerPorts.empty() && hardEasy.peerPorts.front() == 8999);

    CHECK(PredictWindow(65530, 1, 96).size() == 5);
    CHECK(PredictWindow(1030, -1, 96).size() == 6);

    // Full-space sweep visits every port in [1024..65535] exactly once.
    PortSweep sweep;
    std::set<uint16_t> seen;
    std::vector<uint16_t> batch;
    for (int i = 0; i < 64512 / 512; ++i)
    {
        sweep.Take(512, batch);
        for (uint16_t p : batch)
        {
            CHECK(p >= 1024);
            seen.insert(p);
        }
    }
    CHECK(seen.size() == 64512);

    // Prioritized CGNAT PBA sweep probes the aligned 4096 block [24576..28671] first
    // and still visits all 64,512 ports exactly once.
    PortSweep pbaSweep(25100, 26000);
    pbaSweep.Take(512, batch);
    for (uint16_t p : batch)
    {
        CHECK(p >= 24576 && p <= 28671);
    }
    PortSweep pba1kSweep(25100, 25500);
    std::vector<uint16_t> batch1k;
    pba1kSweep.Take(512, batch1k);
    for (uint16_t p : batch1k)
    {
        CHECK(p >= 24576 && p <= 25599);
    }
    std::set<uint16_t> seenPba(batch.begin(), batch.end());
    for (int i = 1; i < 64512 / 512; ++i)
    {
        pbaSweep.Take(512, batch);
        seenPba.insert(batch.begin(), batch.end());
    }
    CHECK(seenPba.size() == 64512);

    CHECK(BlastProbesDue(0) == 1);
    CHECK(BlastProbesDue(kBlastSpreadMs / 2) == kBlastPortsPerSocket / 2 + 1);
    CHECK(BlastProbesDue(kBlastSpreadMs * 3) == kBlastPortsPerSocket);
    CHECK(SweepProbesDue(0, 1800, 1800) == 1);
    CHECK(SweepProbesDue(900, 1800, 1800) == 901);
    CHECK(SweepProbesDue(2000, 1800, 1800) == 1800);

    // Local proxy TUN vs hypervisor virtual switch vs real virtual mesh helpers.
    CHECK(IsLocalProxyAdapterText("FlClash"));
    CHECK(IsLocalProxyAdapterText("Mihomo Meta"));
    CHECK(!IsVirtualMeshAdapterText("FlClash Wintun"));
    CHECK(IsHypervisorVirtualAdapterText("vEthernet (WSL (Hyper-V firewall))"));
    CHECK(IsHypervisorVirtualAdapterText("VMware Network Adapter VMnet8"));
    CHECK(!IsHypervisorVirtualAdapterText("Intel(R) Ethernet Controller"));
    CHECK(IsSameSubnet24((192U << 24) | (168U << 16) | (1U << 8) | 9U,
                         (192U << 24) | (168U << 16) | (1U << 8) | 25U));
    CHECK(!IsSameSubnet24((192U << 24) | (168U << 16) | (1U << 8) | 9U,
                          (192U << 24) | (168U << 16) | (2U << 8) | 25U));

    // Virtual mesh IPv4 (Tailscale 100.64/10) vs carrier CGNAT filtering.
    const uint32_t tailscaleIp = (100U << 24) | (101U << 16) | (102U << 8) | 103U;
    const uint32_t lanIp = (192U << 24) | (168U << 16) | (1U << 8) | 10U;
    const uint32_t pubIp = (8U << 24) | (8U << 16) | (8U << 8) | 8U;
    const uint32_t benchIp = (198U << 24) | (18U << 16) | (0U << 8) | 1U;
    CHECK(ClassifyIPv4(tailscaleIp) == IPv4Class::SharedCgnat);
    CHECK(!IsValidStunMappedIPv4(tailscaleIp));
    CHECK(IsValidStunMappedIPv4(pubIp));
    CHECK(ClassifyIPv4(benchIp) == IPv4Class::Invalid);

    const char* localType = nullptr;
    int tier = 0;
    CHECK(!ClassifyLocalIPv4Candidate(tailscaleIp, false, localType, tier)); // physical/WWAN CGNAT skipped
    CHECK(ClassifyLocalIPv4Candidate(tailscaleIp, true, localType, tier) && std::string(localType) == "vpn4" &&
          tier == 4);
    CHECK(ClassifyLocalIPv4Candidate(lanIp, false, localType, tier) && std::string(localType) == "lan4" && tier == 1);
    CHECK(ClassifyLocalIPv4Candidate(lanIp, true, localType, tier) && std::string(localType) == "vpn4" && tier == 4);
    CHECK(ClassifyLocalIPv4Candidate(pubIp, false, localType, tier) && std::string(localType) == "pub4" && tier == 3);
    CHECK(!ClassifyLocalIPv4Candidate(pubIp, true, localType, tier));

    CHECK(ClassifyPeerIPv4Candidate(tailscaleIp, "vpn4", tier) && tier == 4);
    CHECK(!ClassifyPeerIPv4Candidate(tailscaleIp, "srflx", tier));
    CHECK(!ClassifyPeerIPv4Candidate(tailscaleIp, "lan4", tier));
    CHECK(ClassifyPeerIPv4Candidate(lanIp, "lan4", tier) && tier == 1);
    CHECK(ClassifyPeerIPv4Candidate(lanIp, "vpn4", tier) && tier == 4);
    CHECK(ClassifyIncomingIPv4Tier(tailscaleIp) == 4);
    CHECK(ClassifyIncomingIPv4Tier(lanIp) == 1);
    CHECK(ClassifyIncomingIPv4Tier(pubIp) == 3);

    CHECK(IsVirtualMeshInterfaceName("tun0"));
    CHECK(IsVirtualMeshInterfaceName("utun4"));
    CHECK(IsVirtualMeshInterfaceName("tailscale0"));
    CHECK(IsVirtualMeshInterfaceName("wg0"));
    CHECK(!IsVirtualMeshInterfaceName("rmnet_data0"));
    CHECK(!IsVirtualMeshInterfaceName("wlan0"));
    CHECK(IsVirtualMeshAdapterText("Tailscale Tunnel"));
    CHECK(IsVirtualMeshAdapterText("Wintun Userspace Tunnel"));
    CHECK(!IsVirtualMeshAdapterText("Intel(R) Wi-Fi 6 AX200"));

    // IPv6 ULA virtual mesh (Tailscale fd7a:115c:a1e0::1) vs public IPv6 vs link-local
    const uint8_t tailscaleV6[16] = {0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1};
    const uint8_t pubV6[16] = {0x24, 0x0e, 0x01, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1};
    const uint8_t linkLocalV6[16] = {0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1};
    CHECK(IsUniqueLocalIPv6Bytes(tailscaleV6));
    CHECK(!IsPublicDynamicIPv6Bytes(tailscaleV6));
    CHECK(IsPublicDynamicIPv6Bytes(pubV6));
    CHECK(!ClassifyLocalIPv6Candidate(tailscaleV6, false, localType, tier));
    CHECK(ClassifyLocalIPv6Candidate(tailscaleV6, true, localType, tier) && std::string(localType) == "vpn6" &&
          tier == 4);
    CHECK(ClassifyLocalIPv6Candidate(pubV6, false, localType, tier) && std::string(localType) == "pub6" && tier == 2);
    CHECK(!ClassifyLocalIPv6Candidate(pubV6, true, localType, tier));
    CHECK(!ClassifyLocalIPv6Candidate(linkLocalV6, true, localType, tier));
    CHECK(ClassifyPeerIPv6Candidate(tailscaleV6, "vpn6", localType, tier) && std::string(localType) == "vpn6" &&
          tier == 4);
    CHECK(!ClassifyPeerIPv6Candidate(tailscaleV6, "pub6", localType, tier));
    CHECK(ClassifyPeerIPv6Candidate(pubV6, "pub6", localType, tier) && std::string(localType) == "pub6" && tier == 2);
    CHECK(ClassifyIncomingIPv6Tier(tailscaleV6) == 4);
    CHECK(ClassifyIncomingIPv6Tier(pubV6) == 2);

    std::printf(g_Failures == 0 ? "NatPunchSelfTest: all passed\n" : "NatPunchSelfTest: %d failure(s)\n",
                g_Failures);
    return g_Failures == 0 ? 0 : 1;
}
