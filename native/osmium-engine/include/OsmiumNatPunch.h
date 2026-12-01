#pragma once

// Socket-free NAT classification and punch planning shared by the Windows
// (OsmiumTransport) and Android/macOS (MobileTransport) transports.
//
// Wire compatibility: a symmetric NAT is advertised as one extra candidate whose
// type is "nat-sh" (hard) or "nat-s+N"/"nat-s-N" (predictable step N). Its ip/port
// is a second mapped endpoint, so older peers simply punch one more address.
// Cone or undetermined NATs advertise nothing, which is also what old peers send.

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <numeric>
#include <random>
#include <string>
#include <vector>

namespace osmium::natpunch
{
    enum class NatKind : uint8_t
    {
        Unknown,
        Cone,
        SymEasy,
        SymHard
    };

    inline const char* NatKindName(NatKind k)
    {
        switch (k)
        {
        case NatKind::Cone: return "cone";
        case NatKind::SymEasy: return "sym-easy";
        case NatKind::SymHard: return "sym-hard";
        default: return "unknown";
        }
    }

    struct StunObservation
    {
        int sendSeq = -1; // order of the first request sent to this server; -1 if unknown
        uint32_t serverIp = 0; // host byte order
        uint16_t serverPort = 0;
        uint32_t mappedIp = 0; // host byte order
        uint16_t mappedPort = 0;
    };

    struct NatInfo
    {
        NatKind kind = NatKind::Unknown;
        int delta = 0; // port step per new mapping (SymEasy only)
        uint32_t publicIp = 0;
        uint16_t basePort = 0; // most recently allocated mapping
    };

    constexpr int kMaxEasyStep = 15;
    constexpr const char* kNatTypePrefix = "nat-s";

    inline NatInfo ClassifyNat(const std::vector<StunObservation>& raw)
    {
        std::vector<StunObservation> obs;
        for (const auto& o : raw)
        {
            if (o.mappedPort == 0) continue;
            bool dup = false;
            for (const auto& e : obs)
            {
                if (e.serverIp == o.serverIp && e.serverPort == o.serverPort)
                {
                    dup = true;
                    break;
                }
            }
            if (!dup) obs.push_back(o);
        }

        NatInfo info;
        if (obs.empty()) return info;
        const StunObservation* latest = &obs.front();
        for (const auto& o : obs)
        {
            if (o.sendSeq > latest->sendSeq) latest = &o;
        }
        info.publicIp = latest->mappedIp;
        info.basePort = latest->mappedPort;
        if (obs.size() < 2) return info;

        bool sameIp = true, samePort = true;
        for (const auto& o : obs)
        {
            sameIp &= o.mappedIp == obs.front().mappedIp;
            samePort &= o.mappedPort == obs.front().mappedPort;
        }
        if (sameIp && samePort)
        {
            info.kind = NatKind::Cone;
            return info;
        }
        info.kind = NatKind::SymHard;
        if (!sameIp) return info;

        std::vector<StunObservation> seq;
        for (const auto& o : obs)
        {
            if (o.sendSeq >= 0) seq.push_back(o);
        }
        std::sort(seq.begin(), seq.end(),
                  [](const StunObservation& a, const StunObservation& b) { return a.sendSeq < b.sendSeq; });
        if (seq.size() < 2) return info;

        int sumPorts = 0, sumSeq = 0, sign = 0;
        for (size_t i = 1; i < seq.size(); ++i)
        {
            const int dp = static_cast<int>(seq[i].mappedPort) - static_cast<int>(seq[i - 1].mappedPort);
            const int ds = seq[i].sendSeq - seq[i - 1].sendSeq;
            if (dp == 0 || ds <= 0 || std::abs(dp) > kMaxEasyStep * ds) return info;
            const int s = dp > 0 ? 1 : -1;
            if (sign != 0 && s != sign) return info;
            sign = s;
            sumPorts += dp;
            sumSeq += ds;
        }
        int delta = (sumPorts + sign * (sumSeq / 2)) / sumSeq;
        if (delta == 0) delta = sign;
        info.kind = NatKind::SymEasy;
        info.delta = delta;
        return info;
    }

    // Port for the advertised "nat-s*" candidate: the latest mapping that differs from
    // the srflx port, so the signaling server's ip:port de-duplication keeps both.
    inline uint16_t NatCandidatePort(const std::vector<StunObservation>& obs, uint16_t srflxPort)
    {
        int bestSeq = -2;
        uint16_t port = 0;
        for (const auto& o : obs)
        {
            if (o.mappedPort == 0 || o.mappedPort == srflxPort) continue;
            if (o.sendSeq > bestSeq)
            {
                bestSeq = o.sendSeq;
                port = o.mappedPort;
            }
        }
        return port;
    }

    inline std::string EncodeNatType(const NatInfo& info)
    {
        if (info.kind == NatKind::SymHard) return "nat-sh";
        if (info.kind != NatKind::SymEasy) return {};
        char buf[16];
        std::snprintf(buf, sizeof(buf), "nat-s%+d", info.delta);
        return buf;
    }

    inline bool DecodeNatType(const std::string& type, NatKind& kind, int& delta)
    {
        if (type.rfind(kNatTypePrefix, 0) != 0) return false;
        const std::string rest = type.substr(5);
        if (rest == "h")
        {
            kind = NatKind::SymHard;
            delta = 0;
            return true;
        }
        if (rest.size() < 2 || (rest[0] != '+' && rest[0] != '-')) return false;
        char* end = nullptr;
        const long d = std::strtol(rest.c_str(), &end, 10);
        if (!end || *end != '\0' || d == 0 || std::labs(d) > kMaxEasyStep) return false;
        kind = NatKind::SymEasy;
        delta = static_cast<int>(d);
        return true;
    }

    struct PunchPlan
    {
        int extraSockets = 0; // extra local sockets, each gets its own NAT mapping
        bool sweepPorts = false; // every socket sprays shuffled random ports on the peer's public IP
        int sweepPortsPerSocket = 0; // how many ports each socket covers per attempt
        bool sprayPeerPorts = false; // every socket also hits the predicted window
        std::vector<uint16_t> peerPorts; // predicted ports on the peer's public IP
        int minTimeoutMs = 0;

        bool IsDefault() const { return extraSockets == 0 && !sweepPorts && peerPorts.empty(); }
    };

    constexpr int kSprayIntervalMs = 100;

    // Probability comes from breadth, not patience: N sockets that each cover K
    // ports on the peer hit with roughly N*N*K*K/65536^2, so widening the blast
    // beats retrying over a longer window. Every socket therefore starts at t=0.
    constexpr int kBlastSockets = 96;
    // 96 * 672 is exactly the 64,512 ports in 1024-65535. A NAT cannot hold more
    // simultaneous mappings than that, so anything beyond one full pass is a
    // repeat of a port already in use and buys no extra collision chance.
    constexpr int kBlastPortsPerSocket = 672;
    constexpr int kBlastSpreadMs = 1200;

    inline std::vector<uint16_t> PredictWindow(uint16_t base, int delta, int maxPorts)
    {
        std::vector<uint16_t> out;
        if (base == 0 || delta == 0) return out;
        const int sign = delta > 0 ? 1 : -1;
        const int span = std::min(maxPorts, std::abs(delta) * 40);
        for (int k = 1; k <= span; ++k)
        {
            const int p = static_cast<int>(base) + sign * k;
            if (p < 1024 || p > 65535) break;
            out.push_back(static_cast<uint16_t>(p));
        }
        return out;
    }

    // Unknown is treated as cone on both sides: that matches what a peer infers
    // from a candidate list without a "nat-s*" entry.
    //
    // Cone on either side needs no plan: whoever sits behind the cone receives the
    // other side's first packet and answers it, so the advertised endpoints are
    // already enough. Only a mapping NAT on *both* sides has to be brute forced.
    inline PunchPlan PlanPunch(const NatInfo& local, NatKind peerKind, int peerDelta, uint16_t peerBasePort)
    {
        auto isSym = [](NatKind k) { return k == NatKind::SymEasy || k == NatKind::SymHard; };
        PunchPlan plan;
        if (!isSym(local.kind) || !isSym(peerKind)) return plan;

        plan.extraSockets = kBlastSockets;
        plan.sweepPorts = true;
        plan.sweepPortsPerSocket = kBlastPortsPerSocket;
        if (peerKind == NatKind::SymEasy && peerDelta != 0 && peerBasePort != 0)
        {
            // The peer allocates ports predictably: spray that window too instead of
            // relying on the sweep alone.
            plan.peerPorts = PredictWindow(peerBasePort, peerDelta, kMaxEasyStep * 40);
            plan.sprayPeerPorts = true;
        }
        plan.minTimeoutMs = 1600;
        return plan;
    }

    // Shuffled sweep over the non-privileged port space. Kept across attempts so a retry
    // probes fresh ports instead of repeating the first slice.
    class PortSweep
    {
    public:
        PortSweep()
        {
            m_Ports.resize(65535 - 1024 + 1);
            std::iota(m_Ports.begin(), m_Ports.end(), static_cast<uint16_t>(1024));
            std::random_device rd;
            std::mt19937 rng((static_cast<uint32_t>(rd()) << 1) ^ static_cast<uint32_t>(rd()));
            std::shuffle(m_Ports.begin(), m_Ports.end(), rng);
            m_Cursor = rng() % m_Ports.size();
        }

        void Take(size_t n, std::vector<uint16_t>& out)
        {
            out.clear();
            for (size_t i = 0; i < n; ++i)
            {
                out.push_back(m_Ports[m_Cursor]);
                m_Cursor = (m_Cursor + 1) % m_Ports.size();
            }
        }

    private:
        std::vector<uint16_t> m_Ports;
        size_t m_Cursor = 0;
    };

    // Ports each socket owes at `elapsedMs` into an attempt (linear ramp, capped).
    inline int BlastProbesDue(uint64_t elapsedMs)
    {
        if (elapsedMs >= static_cast<uint64_t>(kBlastSpreadMs)) return kBlastPortsPerSocket;
        return static_cast<int>(static_cast<int64_t>(kBlastPortsPerSocket) * static_cast<int64_t>(elapsedMs) /
                                kBlastSpreadMs) + 1;
    }

    enum class IPv4Class : uint8_t
    {
        Invalid,
        Loopback,
        Lan,
        SharedCgnat,
        Public
    };

    inline IPv4Class ClassifyIPv4(uint32_t ipHost)
    {
        if ((ipHost >> 24) == 0 || ipHost >= 0xE0000000U) return IPv4Class::Invalid;
        if ((ipHost >> 24) == 127) return IPv4Class::Loopback;
        if ((ipHost & 0xFFC00000U) == 0x64400000U) return IPv4Class::SharedCgnat; // 100.64.0.0/10 (RFC 6598 / Tailscale)
        if ((ipHost >> 16) == 0xA9FEU) return IPv4Class::Invalid;                 // 169.254.0.0/16
        if ((ipHost & 0xFFFE0000U) == 0xC6120000U) return IPv4Class::Invalid;     // 198.18.0.0/15
        if ((ipHost & 0xFFFFFF00U) == 0xC0000000U ||
            (ipHost & 0xFFFFFF00U) == 0xC0000200U ||
            (ipHost & 0xFFFFFF00U) == 0xC6336400U ||
            (ipHost & 0xFFFFFF00U) == 0xCB007100U)
        {
            return IPv4Class::Invalid;
        }
        if ((ipHost >> 24) == 10 ||
            (ipHost & 0xFFF00000U) == 0xAC100000U ||
            (ipHost >> 16) == 0xC0A8U)
        {
            return IPv4Class::Lan;
        }
        return IPv4Class::Public;
    }

    // STUN reflexive addresses inside 100.64/10 are carrier CGNAT, not reachable overlay peers.
    inline bool IsValidStunMappedIPv4(uint32_t ipHost)
    {
        const IPv4Class cls = ClassifyIPv4(ipHost);
        return cls != IPv4Class::Invalid && cls != IPv4Class::SharedCgnat;
    }

    inline std::string ToLowerAscii(const char* text)
    {
        std::string out;
        if (!text) return out;
        for (const unsigned char* p = reinterpret_cast<const unsigned char*>(text); *p; ++p)
        {
            const unsigned char c = *p;
            out.push_back((c >= 'A' && c <= 'Z') ? static_cast<char>(c - 'A' + 'a') : static_cast<char>(c));
        }
        return out;
    }

    inline bool IsVirtualMeshInterfaceName(const char* ifName)
    {
        const std::string lower = ToLowerAscii(ifName);
        if (lower.empty()) return false;
        static constexpr const char* kPrefixes[] = {
            "tun", "utun", "tap", "wg", "tailscale", "zerotier", "zt", "easytier", "nebula", "headscale"
        };
        for (const char* prefix : kPrefixes)
        {
            if (lower.rfind(prefix, 0) == 0) return true;
        }
        return false;
    }

    inline bool IsVirtualMeshAdapterText(const char* text)
    {
        const std::string lower = ToLowerAscii(text);
        if (lower.empty()) return false;
        static constexpr const char* kTokens[] = {
            "tailscale", "wireguard", "wintun", "zerotier", "easytier", "nebula", "headscale"
        };
        for (const char* tok : kTokens)
        {
            if (lower.find(tok) != std::string::npos) return true;
        }
        return false;
    }

    inline bool ClassifyLocalIPv4Candidate(uint32_t ipHost, bool isVirtualMesh, const char*& outType, int& outTier)
    {
        const IPv4Class cls = ClassifyIPv4(ipHost);
        if (cls == IPv4Class::Invalid || cls == IPv4Class::Loopback) return false;
        if (cls == IPv4Class::SharedCgnat)
        {
            if (!isVirtualMesh) return false;
            outType = "vpn4";
            outTier = 4;
            return true;
        }
        if (cls == IPv4Class::Lan)
        {
            outType = isVirtualMesh ? "vpn4" : "lan4";
            outTier = isVirtualMesh ? 4 : 1;
            return true;
        }
        if (isVirtualMesh) return false;
        outType = "pub4";
        outTier = 3;
        return true;
    }

    inline bool ClassifyPeerIPv4Candidate(uint32_t ipHost, const std::string& candType, int& outTier)
    {
        const IPv4Class cls = ClassifyIPv4(ipHost);
        if (cls == IPv4Class::Invalid) return false;
        if (cls == IPv4Class::SharedCgnat)
        {
            if (candType != "vpn4") return false;
            outTier = 4;
            return true;
        }
        if (cls == IPv4Class::Loopback)
        {
            outTier = 1;
            return true;
        }
        if (cls == IPv4Class::Lan)
        {
            outTier = (candType == "vpn4") ? 4 : 1;
            return true;
        }
        outTier = 3;
        return true;
    }

    inline int ClassifyIncomingIPv4Tier(uint32_t ipHost)
    {
        const IPv4Class cls = ClassifyIPv4(ipHost);
        if (cls == IPv4Class::Lan || cls == IPv4Class::Loopback) return 1;
        if (cls == IPv4Class::SharedCgnat) return 4;
        return 3;
    }

    inline bool IsPublicDynamicIPv6Bytes(const uint8_t b[16])
    {
        if (!b) return false;
        if ((b[0] & 0xE0) != 0x20) return false;
        if (b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x00 && b[3] == 0x00) return false; // Teredo
        if (b[0] == 0x20 && b[1] == 0x02) return false; // 6to4
        if (b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x0D && b[3] == 0xB8) return false; // Documentation
        return true;
    }

    inline bool IsUniqueLocalIPv6Bytes(const uint8_t b[16])
    {
        // RFC 4193 fc00::/7 (covers Tailscale fd7a:115c:a1e0::/48, ZeroTier, WireGuard ULA)
        return b && ((b[0] & 0xFE) == 0xFC);
    }

    inline bool ClassifyLocalIPv6Candidate(const uint8_t b[16], bool isVirtualMesh, const char*& outType, int& outTier)
    {
        if (IsPublicDynamicIPv6Bytes(b))
        {
            if (isVirtualMesh) return false;
            outType = "pub6";
            outTier = 2;
            return true;
        }
        if (IsUniqueLocalIPv6Bytes(b) && isVirtualMesh)
        {
            outType = "vpn6";
            outTier = 4;
            return true;
        }
        return false;
    }

    inline bool ClassifyPeerIPv6Candidate(const uint8_t b[16], const std::string& candType, const char*& outType,
                                          int& outTier)
    {
        if (IsPublicDynamicIPv6Bytes(b))
        {
            outType = "pub6";
            outTier = 2;
            return true;
        }
        if (IsUniqueLocalIPv6Bytes(b) && candType == "vpn6")
        {
            outType = "vpn6";
            outTier = 4;
            return true;
        }
        return false;
    }

    inline int ClassifyIncomingIPv6Tier(const uint8_t b[16])
    {
        return IsUniqueLocalIPv6Bytes(b) ? 4 : 2;
    }
}
