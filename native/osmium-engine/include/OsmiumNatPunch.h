#pragma once

// Socket-free NAT classification and EasyTier-inspired punch planning shared by
// the Windows (OsmiumTransport) and Android/macOS (MobileTransport) transports.
//
// Wire compatibility:
// - Symmetric NAT is advertised as one extra candidate whose type is "nat-sh"
//   (hard) or "nat-s+N"/"nat-s-N" (predictable step N). Its ip/port is a second
//   mapped endpoint, so older peers simply punch one more address.
// - Cone or undetermined NATs advertise nothing extra, matching older peers.
// - PunchAck byte[7] carries optional flags (kPunchFlagNominate = 0x01) ignored
//   by older peers while allowing updated peers to agree on one exact path.

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <numeric>
#include <random>
#include <string>
#include <vector>

namespace osmium::natpunch
{
    constexpr uint8_t kPunchFlagNominate = 0x01;

    enum class NatKind : uint8_t
    {
        Unknown,
        Cone,
        SymEasy,
        SymHard
    };

    enum class NatFiltering : uint8_t
    {
        Unknown,
        FullCone,
        RestrictedCone,
        PortRestricted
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

    inline const char* NatFilteringName(NatFiltering f)
    {
        switch (f)
        {
        case NatFiltering::FullCone: return "full-cone";
        case NatFiltering::RestrictedCone: return "restricted-cone";
        case NatFiltering::PortRestricted: return "port-restricted";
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
        NatFiltering filtering = NatFiltering::Unknown;
        int delta = 0; // port step per new mapping (SymEasy only)
        uint32_t publicIp = 0; // host byte order
        uint16_t basePort = 0; // most recently allocated mapping
    };

    constexpr int kMaxEasyStep = 15;
    constexpr int kMaxEasySpan = 32;
    constexpr const char* kNatTypePrefix = "nat-s";

    inline NatInfo ClassifyNat(const std::vector<StunObservation>& raw, uint16_t extraBindPort = 0)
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

        // Group by mappedIp to stay immune to split-tunnel proxies / dual-WAN
        // (e.g. domestic STUN servers returning the real ISP IP while a foreign
        // STUN server traverses a proxy). If a single public IP has >=2 agreeing
        // STUN servers, classify using that dominant group.
        struct IpGroup
        {
            uint32_t ip = 0;
            int minSeq = 0x7fffffff;
            std::vector<StunObservation> items;
        };
        std::vector<IpGroup> groups;
        for (const auto& o : obs)
        {
            IpGroup* found = nullptr;
            for (auto& g : groups)
            {
                if (g.ip == o.mappedIp)
                {
                    found = &g;
                    break;
                }
            }
            if (!found)
            {
                groups.push_back(IpGroup{o.mappedIp, o.sendSeq >= 0 ? o.sendSeq : 0x7fffffff, {o}});
            }
            else
            {
                if (o.sendSeq >= 0 && o.sendSeq < found->minSeq) found->minSeq = o.sendSeq;
                found->items.push_back(o);
            }
        }

        const IpGroup* bestGroup = &groups.front();
        for (const auto& g : groups)
        {
            if (g.items.size() > bestGroup->items.size() ||
                (g.items.size() == bestGroup->items.size() && g.minSeq < bestGroup->minSeq))
            {
                bestGroup = &g;
            }
        }

        const std::vector<StunObservation>& active =
            (groups.size() == 1 || bestGroup->items.size() >= 2) ? bestGroup->items : obs;

        const StunObservation* latest = &active.front();
        for (const auto& o : active)
        {
            if (o.sendSeq > latest->sendSeq) latest = &o;
        }
        info.publicIp = latest->mappedIp;
        info.basePort = latest->mappedPort;
        if (obs.size() < 2) return info;

        // Multiple distinct public IPs with no IP backed by >=2 servers: rotating CGNAT IP pool.
        if (groups.size() > 1 && bestGroup->items.size() < 2)
        {
            info.kind = NatKind::SymHard;
            return info;
        }

        bool samePort = true;
        uint16_t minPort = active.front().mappedPort;
        uint16_t maxPort = active.front().mappedPort;
        for (const auto& o : active)
        {
            samePort &= (o.mappedPort == active.front().mappedPort);
            minPort = (std::min)(minPort, o.mappedPort);
            maxPort = (std::max)(maxPort, o.mappedPort);
        }
        if (samePort)
        {
            info.kind = NatKind::Cone;
            return info;
        }

        info.kind = NatKind::SymHard;

        // Check sendSeq-ordered monotonicity first.
        std::vector<StunObservation> seq;
        for (const auto& o : active)
        {
            if (o.sendSeq >= 0) seq.push_back(o);
        }
        std::sort(seq.begin(), seq.end(),
                  [](const StunObservation& a, const StunObservation& b) { return a.sendSeq < b.sendSeq; });

        int seqDelta = 0;
        bool seqMonotonic = false;
        if (seq.size() >= 2)
        {
            int sumPorts = 0, sumSeq = 0, sign = 0;
            bool ok = true;
            for (size_t i = 1; i < seq.size(); ++i)
            {
                const int dp = static_cast<int>(seq[i].mappedPort) - static_cast<int>(seq[i - 1].mappedPort);
                const int ds = seq[i].sendSeq - seq[i - 1].sendSeq;
                if (dp == 0 || ds <= 0 || std::abs(dp) > kMaxEasyStep * ds)
                {
                    ok = false;
                    break;
                }
                const int s = dp > 0 ? 1 : -1;
                if (sign != 0 && s != sign)
                {
                    ok = false;
                    break;
                }
                sign = s;
                sumPorts += dp;
                sumSeq += ds;
            }
            if (ok && sign != 0 && sumSeq > 0)
            {
                seqDelta = (sumPorts + sign * (sumSeq / 2)) / sumSeq;
                if (seqDelta == 0) seqDelta = sign;
                seqDelta = std::clamp(seqDelta, -kMaxEasyStep, kMaxEasyStep);
                seqMonotonic = true;
            }
        }

        // EasyTier-style extra-socket bind confirmation: even if concurrent STUN
        // packets arrived reordered, tightly clustered same-socket ports followed
        // by a nearby monotonic port on a brand-new socket prove Easy Symmetric NAT.
        if (extraBindPort != 0 && static_cast<int>(maxPort) - static_cast<int>(minPort) <= kMaxEasySpan)
        {
            if (extraBindPort > maxPort && static_cast<int>(extraBindPort - maxPort) < 100)
            {
                info.kind = NatKind::SymEasy;
                info.delta = (seqMonotonic && seqDelta > 0) ? seqDelta : 1;
                info.basePort = extraBindPort;
                return info;
            }
            if (extraBindPort < minPort && static_cast<int>(minPort - extraBindPort) < 100)
            {
                info.kind = NatKind::SymEasy;
                info.delta = (seqMonotonic && seqDelta < 0) ? seqDelta : -1;
                info.basePort = extraBindPort;
                return info;
            }
            // Extra socket jumped randomly (>100 ports or opposite direction): truly Hard Symmetric.
            return info;
        }

        if (seqMonotonic)
        {
            info.kind = NatKind::SymEasy;
            info.delta = seqDelta;
        }
        return info;
    }

    // Port for the advertised "nat-s*" candidate: the latest mapping on targetIp
    // (if non-zero) that differs from srflxPort, so the signaling server's ip:port
    // de-duplication keeps both srflx and nat-s*.
    inline uint16_t NatCandidatePort(const std::vector<StunObservation>& obs, uint16_t srflxPort,
                                     uint32_t targetIp = 0, uint16_t preferredPort = 0)
    {
        if (preferredPort != 0 && preferredPort != srflxPort) return preferredPort;
        int bestSeq = -2;
        uint16_t port = 0;
        for (const auto& o : obs)
        {
            if (o.mappedPort == 0 || o.mappedPort == srflxPort) continue;
            if (targetIp != 0 && o.mappedIp != targetIp) continue;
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

    enum class PunchMode : uint8_t
    {
        Standard,           // Cone/Unknown <-> Cone/Unknown
        SymToCone_SymSide,  // Local=Sym, Peer=Cone/Unknown: open N sockets -> peer's fixed srflx
        SymToCone_ConeSide, // Local=Cone/Unknown, Peer=Sym: 1 socket -> predicted + prioritized sweep
        BothEasySym,        // Local=SymEasy, Peer=SymEasy: EasyTier multi-socket anchor collision
        SymToSymHard        // SymEasy<->SymHard or SymHard<->SymHard: router-safe prioritized sweep
    };

    inline const char* PunchModeName(PunchMode mode)
    {
        switch (mode)
        {
        case PunchMode::SymToCone_SymSide: return "sym->cone(sym)";
        case PunchMode::SymToCone_ConeSide: return "sym->cone(cone)";
        case PunchMode::BothEasySym: return "easy-sym<->easy-sym";
        case PunchMode::SymToSymHard: return "sym<->sym-hard";
        default: return "standard";
        }
    }

    struct PunchPlan
    {
        PunchMode mode = PunchMode::Standard;
        int extraSockets = 0;           // extra local UDP sockets, each gets its own NAT mapping
        bool sweepPorts = false;        // probe shuffled/prioritized ports on peer's public IP
        int sweepPortsPerSocket = 0;    // how many ports each active socket probes per attempt
        int sweepSpreadMs = 1800;       // pacing window for sweep probes
        int sweepDelayMs = 0;           // delay before starting sweep (e.g. let predicted window run first)
        bool sprayPeerPorts = false;    // spray predicted window peerPorts on peer's public IP
        std::vector<uint16_t> peerPorts;
        std::vector<uint16_t> anchorWave0; // BothEasySym deterministic wave 0 target ports
        std::vector<uint16_t> anchorWave1; // BothEasySym deterministic wave 1 target ports
        int anchorWave1DelayMs = 350;
        int minTimeoutMs = 0;

        bool IsDefault() const { return mode == PunchMode::Standard; }
    };

    constexpr int kSprayIntervalMs = 140;

    // EasyTier-inspired NAT traversal budgets (tuned for high collision probability
    // WITHOUT overflowing home router / CGNAT conntrack tables):
    // - SymToCone_SymSide: 96 extra sockets (+1 main = 97) sending ONLY to peer's
    //   fixed srflx port => only 97 NAT entries total.
    // - SymToCone_ConeSide: 1 socket sending to 1,800 prioritized ports per attempt
    //   => 93.3% 1-attempt / 99.55% 2-attempt hit rate on full 64k space, >99.9% on
    //   ephemeral/PBA ranges, at a gentle ~1,000 pps (~24 KB/s).
    // - BothEasySym: 80 extra sockets targeting parity-safe deterministic anchors
    //   (81-324 NAT entries in Waves 0-1), falling back to a gentle sweep in Wave 2.
    // - SymToSymHard: 64 extra sockets x 48 prioritized ports (~3,120 flows, safe for
    //   home routers and CGNAT PBA blocks).
    constexpr int kSymToConeSockets = 96;
    constexpr int kSymToConeSweepPorts = 1800;
    constexpr int kSymToConeSweepSpreadMs = 1800;

    constexpr int kBothEasySymSockets = 84;
    constexpr int kBothEasySymFallbackPortsPerSocket = 28;
    constexpr int kBothEasySymFallbackSpreadMs = 1400;

    constexpr int kHardSymSockets = 64;
    constexpr int kHardSymPortsPerSocket = 52;
    constexpr int kHardSymSpreadMs = 1800;

    // Legacy constants kept for compatibility with callers/tests.
    constexpr int kBlastSockets = kSymToConeSockets;
    constexpr int kBlastPortsPerSocket = kHardSymPortsPerSocket;
    constexpr int kBlastSpreadMs = kHardSymSpreadMs;

    inline std::vector<uint16_t> PredictWindow(uint16_t base, int delta, int maxPorts, int backMargin = 0)
    {
        std::vector<uint16_t> out;
        if (base == 0 || delta == 0 || maxPorts <= 0) return out;
        const int sign = delta > 0 ? 1 : -1;
        const int step = std::abs(delta);
        const int span = (std::min)(maxPorts, (std::max)(step * 40, 120));

        // Probe multiples of step first so the exact stride hits immediately,
        // then fill intermediate offsets to survive minor background traffic drift.
        if (step > 1)
        {
            for (int k = step; k <= span; k += step)
            {
                const int p = static_cast<int>(base) + sign * k;
                if (p < 1024 || p > 65535) break;
                out.push_back(static_cast<uint16_t>(p));
            }
            for (int k = 1; k <= span; ++k)
            {
                if ((k % step) == 0) continue;
                const int p = static_cast<int>(base) + sign * k;
                if (p < 1024 || p > 65535) break;
                out.push_back(static_cast<uint16_t>(p));
            }
        }
        else
        {
            for (int k = 1; k <= span; ++k)
            {
                const int p = static_cast<int>(base) + sign * k;
                if (p < 1024 || p > 65535) break;
                out.push_back(static_cast<uint16_t>(p));
            }
        }

        for (int b = 1; b <= backMargin; ++b)
        {
            const int p = static_cast<int>(base) - sign * b;
            if (p < 1024 || p > 65535) break;
            out.push_back(static_cast<uint16_t>(p));
        }
        return out;
    }

    // EasyTier BothEasySym deterministic anchor target: emit exactly ONE port per wave
    // so every local socket allocates strictly one mapping per wave with zero stride gaps
    // on delta = ±2/±3/±4 NATs (sending >1 port per socket multiplies stride by N and skips
    // (N-1)/N of valid external ports!).
    inline std::vector<uint16_t> BuildEasySymAnchorBand(uint16_t base, int delta, int stepOffset)
    {
        std::vector<uint16_t> out;
        if (base == 0 || delta == 0) return out;
        const int clampedDelta = std::clamp(delta, -kMaxEasyStep, kMaxEasyStep);
        const int target = std::clamp(static_cast<int>(base) + stepOffset * clampedDelta, 1024, 65535);
        out.push_back(static_cast<uint16_t>(target));
        return out;
    }

    // Full EasyTier NAT traversal strategy matrix:
    // - Cone/Unknown <-> Cone/Unknown: Standard (zero extra sockets).
    // - Sym <-> Cone/Unknown:
    //     * Sym side opens 96 extra sockets (+ main = 97) sending ONLY to Cone's srflx.
    //     * Cone side stays on its single m_Sock4 (preserving its srflx port!) and
    //       sprays peer's predicted window (if SymEasy) + prioritized birthday sweep.
    //     (Note: Cone does not emit nat-s*, so Sym sees peerKind==Unknown -> automatic
    //      complementary role selection with 100% wire compatibility!)
    // - SymEasy <-> SymEasy:
    //     * EasyTier BothEasySym: 80 sockets targeting parity-safe deterministic anchors
    //       in Waves 0-1, plus controlled fallback sweep in Wave 2.
    // - SymHard <-> SymEasy / SymHard <-> SymHard:
    //     * Router-safe 64 sockets x 48 prioritized sweep ports (PBA -> ephemeral -> full).
    inline PunchPlan PlanPunch(const NatInfo& local, NatKind peerKind, int peerDelta, uint16_t peerBasePort)
    {
        auto isSym = [](NatKind k) { return k == NatKind::SymEasy || k == NatKind::SymHard; };
        const bool localSym = isSym(local.kind);
        const bool peerSym = isSym(peerKind);

        PunchPlan plan;
        if (!localSym && !peerSym)
        {
            return plan; // Standard
        }

        if (localSym && !peerSym)
        {
            // EasyTier SymToCone (Symmetric client side):
            // Open many local sockets so we hold ~97 live mappings aimed at peer's
            // single fixed Cone port; peer's Cone socket sprays ports to hit any of them.
            plan.mode = PunchMode::SymToCone_SymSide;
            plan.extraSockets = kSymToConeSockets;
            plan.sweepPorts = false;
            plan.minTimeoutMs = 2400;
            return plan;
        }

        if (!localSym && peerSym)
        {
            // EasyTier SymToCone (Cone server side):
            // MUST stay on m_Sock4 (extraSockets = 0) so our Cone NAT keeps the exact
            // external port peer's 97 sockets are punching!
            plan.mode = PunchMode::SymToCone_ConeSide;
            plan.extraSockets = 0;
            plan.sweepPorts = true;
            plan.sweepPortsPerSocket = kSymToConeSweepPorts;
            plan.sweepSpreadMs = kSymToConeSweepSpreadMs;
            if (peerKind == NatKind::SymEasy && peerDelta != 0 && peerBasePort != 0)
            {
                plan.peerPorts = PredictWindow(peerBasePort, peerDelta, 320, 16);
                plan.sprayPeerPorts = true;
                plan.sweepDelayMs = 350;
            }
            else if (local.filtering == NatFiltering::FullCone ||
                     local.filtering == NatFiltering::RestrictedCone)
            {
                // Full/Address-Restricted Cone accepts peer's first packet directly in 1 RTT.
                plan.sweepDelayMs = 120;
            }
            plan.minTimeoutMs = 2400;
            return plan;
        }

        // Both sides are Symmetric.
        if (local.kind == NatKind::SymEasy && peerKind == NatKind::SymEasy &&
            peerDelta != 0 && peerBasePort != 0)
        {
            // Wave 0 (+45*delta, 85 sockets) guarantees collision for any drift in [0..41]
            // with only ~87 NAT entries. Wave 1 (+165*delta at 300ms) guarantees collision
            // for any asymmetric drift pair (driftA, driftB) in [0..75] x [0..75] (~172 entries).
            plan.mode = PunchMode::BothEasySym;
            plan.extraSockets = kBothEasySymSockets;
            plan.anchorWave0 = BuildEasySymAnchorBand(peerBasePort, peerDelta, 45);
            plan.anchorWave1 = BuildEasySymAnchorBand(peerBasePort, peerDelta, 165);
            plan.anchorWave1DelayMs = 300;
            plan.peerPorts = PredictWindow(peerBasePort, peerDelta, 160, 8);
            plan.sweepPorts = true;
            plan.sweepDelayMs = 700;
            plan.sweepPortsPerSocket = kBothEasySymFallbackPortsPerSocket;
            plan.sweepSpreadMs = kBothEasySymFallbackSpreadMs;
            plan.minTimeoutMs = 2400;
            return plan;
        }

        plan.mode = PunchMode::SymToSymHard;
        plan.extraSockets = kHardSymSockets;
        plan.sweepPorts = true;
        plan.sweepPortsPerSocket = kHardSymPortsPerSocket;
        plan.sweepSpreadMs = kHardSymSpreadMs;
        if (peerKind == NatKind::SymEasy && peerDelta != 0 && peerBasePort != 0)
        {
            plan.peerPorts = PredictWindow(peerBasePort, peerDelta, 160, 8);
            plan.sprayPeerPorts = true;
            plan.sweepDelayMs = 250;
        }
        plan.minTimeoutMs = 2400;
        return plan;
    }

    // Prioritized shuffled sweep over the full non-privileged port space [1024..65535].
    // Every port in [1024..65535] appears exactly once per cycle, ordered so high-probability
    // real-world NAT port pools are probed first:
    //   Tier A: CGNAT Port Block Allocation (PBA) window if two observed peer ports lie within 4096.
    //   Tier B: IANA/Windows/macOS/BSD ephemeral range [49152..65535] if observed ports fall inside.
    //   Tier C: Linux/OpenWrt/Android ephemeral range [32768..60999] if observed ports fall inside.
    //   Tier D: All remaining ports in [1024..65535].
    class PortSweep
    {
    public:
        PortSweep(uint16_t hintPort1 = 0, uint16_t hintPort2 = 0)
        {
            constexpr uint16_t kMinPort = 1024;
            constexpr uint16_t kMaxPort = 65535;
            constexpr size_t kTotalPorts = kMaxPort - kMinPort + 1;

            std::random_device rd;
            std::mt19937 rng((static_cast<uint32_t>(rd()) << 1) ^ static_cast<uint32_t>(rd()));

            auto validHint = [](uint16_t p) { return p >= kMinPort; };
            const bool hasH1 = validHint(hintPort1);
            const bool hasH2 = validHint(hintPort2);

            if (!hasH1 && !hasH2)
            {
                m_Ports.resize(kTotalPorts);
                std::iota(m_Ports.begin(), m_Ports.end(), kMinPort);
                std::shuffle(m_Ports.begin(), m_Ports.end(), rng);
                m_Cursor = rng() % m_Ports.size();
                return;
            }

            std::vector<uint8_t> used(kTotalPorts, 0);
            m_Ports.reserve(kTotalPorts);
            auto appendRange = [&](uint16_t lo, uint16_t hi)
            {
                if (lo < kMinPort) lo = kMinPort;
                if (hi > kMaxPort) hi = kMaxPort;
                if (lo > hi) return;
                std::vector<uint16_t> chunk;
                chunk.reserve(static_cast<size_t>(hi - lo + 1));
                for (uint32_t p = lo; p <= hi; ++p)
                {
                    if (!used[p - kMinPort])
                    {
                        used[p - kMinPort] = 1;
                        chunk.push_back(static_cast<uint16_t>(p));
                    }
                }
                std::shuffle(chunk.begin(), chunk.end(), rng);
                m_Ports.insert(m_Ports.end(), chunk.begin(), chunk.end());
            };

            // Tier A: Carrier CGNAT Port Block Allocation (PBA) cluster.
            // Probe power-of-2 aligned 1024-port and 4096-port blocks first (100% density for
            // RFC 6431/7422 CGNAT PBA) before expanding to ±2048 for unaligned clusters.
            if (hasH1 && hasH2)
            {
                const int diff = std::abs(static_cast<int>(hintPort1) - static_cast<int>(hintPort2));
                if (diff <= 1024 && (hintPort1 >> 10) == (hintPort2 >> 10))
                {
                    const uint16_t blkLo = static_cast<uint16_t>(hintPort1 & ~1023u);
                    appendRange(blkLo, static_cast<uint16_t>(blkLo + 1023u));
                }
                if (diff <= 4096 && (hintPort1 >> 12) == (hintPort2 >> 12))
                {
                    const uint16_t blkLo = static_cast<uint16_t>(hintPort1 & ~4095u);
                    appendRange(blkLo, static_cast<uint16_t>(blkLo + 4095u));
                }
                if (diff <= 4096)
                {
                    const int lo = (std::max)(static_cast<int>(kMinPort),
                                              static_cast<int>((std::min)(hintPort1, hintPort2)) - 2048);
                    const int hi = (std::min)(static_cast<int>(kMaxPort),
                                              static_cast<int>((std::max)(hintPort1, hintPort2)) + 2048);
                    appendRange(static_cast<uint16_t>(lo), static_cast<uint16_t>(hi));
                }
            }
            else if (hasH1 && !hasH2)
            {
                const int lo = (std::max)(static_cast<int>(kMinPort), static_cast<int>(hintPort1) - 1024);
                const int hi = (std::min)(static_cast<int>(kMaxPort), static_cast<int>(hintPort1) + 1024);
                appendRange(static_cast<uint16_t>(lo), static_cast<uint16_t>(hi));
            }

            auto allHintsIn = [&](uint16_t lo, uint16_t hi)
            {
                if (hasH1 && (hintPort1 < lo || hintPort1 > hi)) return false;
                if (hasH2 && (hintPort2 < lo || hintPort2 > hi)) return false;
                return hasH1 || hasH2;
            };

            // Tier B: IANA / Windows / macOS / BSD ephemeral range.
            if (allHintsIn(49152, 65535))
            {
                appendRange(49152, 65535);
            }
            // Tier C: Linux / OpenWrt / Android ephemeral range.
            if (allHintsIn(32768, 60999))
            {
                appendRange(32768, 60999);
            }
            // Tier D: Remaining ports in [1024..65535].
            appendRange(kMinPort, kMaxPort);
            m_Cursor = 0;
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

    // Ports each socket owes at `elapsedMs` into a sweep window (linear ramp, capped).
    inline int SweepProbesDue(uint64_t elapsedMs, int totalPorts, int spreadMs)
    {
        if (totalPorts <= 0) return 0;
        if (spreadMs <= 0 || elapsedMs >= static_cast<uint64_t>(spreadMs)) return totalPorts;
        return (std::min)(totalPorts,
                          static_cast<int>(static_cast<int64_t>(totalPorts) * static_cast<int64_t>(elapsedMs) /
                                           spreadMs) + 1);
    }

    inline int BlastProbesDue(uint64_t elapsedMs)
    {
        return SweepProbesDue(elapsedMs, kBlastPortsPerSocket, kBlastSpreadMs);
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

    inline bool IsSameSubnet24(uint32_t ipAHost, uint32_t ipBHost)
    {
        return ClassifyIPv4(ipAHost) == IPv4Class::Lan &&
               ClassifyIPv4(ipBHost) == IPv4Class::Lan &&
               (ipAHost & 0xFFFFFF00U) == (ipBHost & 0xFFFFFF00U);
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

    // Local TUN proxy adapters (Clash/Mihomo/sing-box/v2ray) carry fake/local tunnel IPs
    // (like fdfe:dcba:9876::1 or 198.18.0.1), never peer-to-peer mesh routes.
    inline bool IsLocalProxyAdapterText(const char* text)
    {
        const std::string lower = ToLowerAscii(text);
        if (lower.empty()) return false;
        static constexpr const char* kProxyTokens[] = {
            "clash", "mihomo", "metacube", "sing-box", "singbox", "v2ray", "xray",
            "shadowrocket", "nekoray", "nekobox", "hiddify", "v2tun", "tun2socks"
        };
        for (const char* tok : kProxyTokens)
        {
            if (lower.find(tok) != std::string::npos) return true;
        }
        return false;
    }

    // Host-only hypervisor / container virtual switches should be deprioritized behind
    // physical LAN NICs and public srflx candidates so they never crowd out real routes.
    inline bool IsHypervisorVirtualAdapterText(const char* text)
    {
        const std::string lower = ToLowerAscii(text);
        if (lower.empty()) return false;
        static constexpr const char* kVirtTokens[] = {
            "vethernet", "hyper-v", "wsl", "default switch", "vmware", "vmnet",
            "virtualbox", "vbox", "host-only", "docker", "npcap", "bluetooth",
            "teredo", "isatap", "km-test"
        };
        for (const char* tok : kVirtTokens)
        {
            if (lower.find(tok) != std::string::npos) return true;
        }
        return false;
    }

    inline bool IsVirtualMeshInterfaceName(const char* ifName)
    {
        const std::string lower = ToLowerAscii(ifName);
        if (lower.empty()) return false;
        if (IsLocalProxyAdapterText(lower.c_str())) return false;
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
        if (IsLocalProxyAdapterText(lower.c_str())) return false;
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
