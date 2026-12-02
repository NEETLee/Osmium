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
    CHECK(ClassifyNat({Obs(0, 1, ip, 5000), {1, 1, 19302, ip, 5000}}).kind == NatKind::Unknown);

    auto cone = ClassifyNat({Obs(0, 1, ip, 5000), Obs(1, 2, ip, 5000), Obs(2, 3, ip, 5000)});
    CHECK(cone.kind == NatKind::Cone);
    CHECK(cone.basePort == 5000);

    auto inc = ClassifyNat({Obs(0, 1, ip, 5000), Obs(1, 2, ip, 5001), Obs(2, 3, ip, 5002)});
    CHECK(inc.kind == NatKind::SymEasy && inc.delta == 1 && inc.basePort == 5002);

    CHECK(ClassifyNat({Obs(0, 1, ip, 5000), Obs(2, 3, ip, 5004)}).kind == NatKind::SymHard);
    auto gap = ClassifyNat({Obs(0, 1, ip, 5000), Obs(2, 3, ip, 5004), Obs(3, 4, ip, 5006)});
    CHECK(gap.kind == NatKind::SymEasy && gap.delta == 2);

    auto dec = ClassifyNat({Obs(1, 2, ip, 7998), Obs(0, 1, ip, 8000), Obs(2, 3, ip, 7996)});
    CHECK(dec.kind == NatKind::SymEasy && dec.delta == -2 && dec.basePort == 7996);

    CHECK(ClassifyNat({Obs(0, 1, ip, 5000), Obs(1, 2, ip, 31000)}).kind == NatKind::SymHard);
    CHECK(ClassifyNat({Obs(0, 1, ip, 5000), Obs(1, 2, ip, 5001), Obs(2, 3, ip, 5016)}).kind == NatKind::SymHard);
    CHECK(ClassifyNat({Obs(0, 1, ip, 5000), Obs(1, 2, ip, 5003), Obs(2, 3, ip, 4999)}).kind == NatKind::SymHard);
    CHECK(ClassifyNat({Obs(0, 1, ip, 5000), Obs(1, 2, ip2, 5000)}).kind == NatKind::SymHard);
    CHECK(ClassifyNat({Obs(-1, 1, ip, 5000), Obs(-1, 2, ip, 5001)}).kind == NatKind::SymHard);

    CHECK(NatCandidatePort({Obs(0, 1, ip, 5000), Obs(1, 2, ip, 5001), Obs(2, 3, ip, 5002)}, 5000) == 5002);
    CHECK(NatCandidatePort({Obs(0, 1, ip, 5000), Obs(1, 2, ip, 5000)}, 5000) == 0);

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

    // A cone on either side receives the other side's first packet and answers it,
    // so the advertised endpoints are already enough: no sockets, no sweep.
    CHECK(PlanPunch(cone, NatKind::Cone, 0, 0).IsDefault());
    CHECK(PlanPunch(NatInfo{}, NatKind::Unknown, 0, 0).IsDefault());
    CHECK(PlanPunch(cone, NatKind::SymEasy, 2, 6000).IsDefault());
    CHECK(PlanPunch(cone, NatKind::SymHard, 0, 6000).IsDefault());
    CHECK(PlanPunch(inc, NatKind::Cone, 0, 0).IsDefault());
    CHECK(PlanPunch(NatInfo{NatKind::SymHard}, NatKind::Unknown, 0, 0).IsDefault());

    // Mapping NAT on both sides: cover the port space from every socket at once.
    auto hardHard = PlanPunch(NatInfo{NatKind::SymHard}, NatKind::SymHard, 0, 6000);
    CHECK(hardHard.extraSockets == kBlastSockets && hardHard.sweepPorts &&
          hardHard.sweepPortsPerSocket == kBlastPortsPerSocket);
    CHECK(hardHard.peerPorts.empty() && hardHard.minTimeoutMs >= 1500);

    // A predictable peer adds the predicted window on top of the sweep.
    auto hardEasy = PlanPunch(NatInfo{NatKind::SymHard}, NatKind::SymEasy, -1, 9000);
    CHECK(hardEasy.extraSockets == kBlastSockets && hardEasy.sweepPorts && hardEasy.sprayPeerPorts);
    CHECK(!hardEasy.peerPorts.empty() && hardEasy.peerPorts.front() == 8999);

    auto easyEasy = PlanPunch(inc, NatKind::SymEasy, 2, 6000);
    CHECK(easyEasy.sweepPorts && easyEasy.sprayPeerPorts);
    CHECK(!easyEasy.peerPorts.empty() && easyEasy.peerPorts.front() == 6001 && easyEasy.peerPorts.size() == 80);

    CHECK(PredictWindow(65530, 1, 96).size() == 5);
    CHECK(PredictWindow(1030, -1, 96).size() == 6);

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
    CHECK(seen.size() == 64512); // a full cycle visits every port exactly once

    CHECK(BlastProbesDue(0) == 1);
    CHECK(BlastProbesDue(kBlastSpreadMs / 2) == kBlastPortsPerSocket / 2 + 1);
    CHECK(BlastProbesDue(kBlastSpreadMs * 3) == kBlastPortsPerSocket);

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
