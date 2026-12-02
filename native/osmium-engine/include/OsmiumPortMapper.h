#pragma once

#include "OsmiumNatPunch.h"

#include <algorithm>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>

#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#else
#include <arpa/inet.h>
#include <cerrno>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>
#endif

namespace osmium::portmap
{
    struct PortMapResult
    {
        bool mapped = false;
        bool viaNatPmp = false;
        uint32_t externalIpHost = 0; 
        uint16_t externalPort = 0;
        uint16_t internalPort = 0;
        uint32_t gatewayIpHost = 0;
        std::string upnpHost;
        uint16_t upnpPort = 0;
        std::string upnpControlPath;
        std::string upnpServiceType;
    };

    namespace detail
    {
#ifdef _WIN32
        using SockFd = SOCKET;
        constexpr SockFd kInvalidSock = INVALID_SOCKET;
        inline void CloseSock(SockFd s) { if (s != INVALID_SOCKET) closesocket(s); }
        inline void SetNonBlock(SockFd s)
        {
            u_long nb = 1;
            ioctlsocket(s, FIONBIO, &nb);
        }
        inline int PollSingle(SockFd s, short events, int timeoutMs)
        {
            WSAPOLLFD pfd{};
            pfd.fd = s;
            pfd.events = events;
            return WSAPoll(&pfd, 1, timeoutMs);
        }
        constexpr short kPollRead = POLLRDNORM;
        constexpr short kPollWrite = POLLWRNORM;
#else
        using SockFd = int;
        constexpr SockFd kInvalidSock = -1;
        inline void CloseSock(SockFd s) { if (s >= 0) ::close(s); }
        inline void SetNonBlock(SockFd s)
        {
            int f = ::fcntl(s, F_GETFL, 0);
            if (f >= 0) ::fcntl(s, F_SETFL, f | O_NONBLOCK);
        }
        inline int PollSingle(SockFd s, short events, int timeoutMs)
        {
            pollfd pfd{};
            pfd.fd = s;
            pfd.events = events;
            return ::poll(&pfd, 1, timeoutMs);
        }
        constexpr short kPollRead = POLLIN;
        constexpr short kPollWrite = POLLOUT;
#endif

        inline uint64_t NowMs()
        {
            using namespace std::chrono;
            return static_cast<uint64_t>(duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count());
        }

        inline uint16_t ReadBE16(const uint8_t* p)
        {
            return static_cast<uint16_t>((static_cast<uint16_t>(p[0]) << 8) | p[1]);
        }

        inline uint32_t ReadBE32(const uint8_t* p)
        {
            return (static_cast<uint32_t>(p[0]) << 24) |
                   (static_cast<uint32_t>(p[1]) << 16) |
                   (static_cast<uint32_t>(p[2]) << 8) |
                   static_cast<uint32_t>(p[3]);
        }

        inline void WriteBE16(uint8_t* p, uint16_t v)
        {
            p[0] = static_cast<uint8_t>((v >> 8) & 0xFF);
            p[1] = static_cast<uint8_t>(v & 0xFF);
        }

        inline void WriteBE32(uint8_t* p, uint32_t v)
        {
            p[0] = static_cast<uint8_t>((v >> 24) & 0xFF);
            p[1] = static_cast<uint8_t>((v >> 16) & 0xFF);
            p[2] = static_cast<uint8_t>((v >> 8) & 0xFF);
            p[3] = static_cast<uint8_t>(v & 0xFF);
        }

        inline std::string IPv4ToString(uint32_t ipHost)
        {
            char buf[INET_ADDRSTRLEN]{};
            in_addr a{};
            a.s_addr = htonl(ipHost);
            inet_ntop(AF_INET, &a, buf, sizeof(buf));
            return std::string(buf);
        }

        inline bool IsPrivateLanIPv4Str(const std::string& ipStr, uint32_t& outHostIp)
        {
            in_addr a{};
            if (inet_pton(AF_INET, ipStr.c_str(), &a) != 1) return false;
            const uint32_t h = ntohl(a.s_addr);
            if (natpunch::ClassifyIPv4(h) != natpunch::IPv4Class::Lan) return false;
            outHostIp = h;
            return true;
        }

        inline bool ParseHttpUrl(const std::string& url, std::string& outHost, uint16_t& outPort, std::string& outPath)
        {
            std::string trimmed = url;
            while (!trimmed.empty() && (trimmed.front() == ' ' || trimmed.front() == '\t')) trimmed.erase(trimmed.begin());
            while (!trimmed.empty() && (trimmed.back() == ' ' || trimmed.back() == '\t' || trimmed.back() == '\r' || trimmed.back() == '\n'))
                trimmed.pop_back();

            const std::string low = natpunch::ToLowerAscii(trimmed.c_str());
            if (low.rfind("http://", 0) != 0) return false;
            std::string rest = trimmed.substr(7);
            size_t slash = rest.find('/');
            std::string hostPort = (slash == std::string::npos) ? rest : rest.substr(0, slash);
            outPath = (slash == std::string::npos) ? "/" : rest.substr(slash);

            size_t colon = hostPort.find(':');
            if (colon == std::string::npos)
            {
                outHost = hostPort;
                outPort = 80;
            }
            else
            {
                outHost = hostPort.substr(0, colon);
                const long p = std::strtol(hostPort.substr(colon + 1).c_str(), nullptr, 10);
                if (p <= 0 || p > 65535) return false;
                outPort = static_cast<uint16_t>(p);
            }
            uint32_t dummyIp = 0;
            return IsPrivateLanIPv4Str(outHost, dummyIp);
        }

        inline bool HttpExchange(const std::string& host, uint16_t port, const std::string& request,
                                 uint64_t deadlineMs, std::string& outResponse, size_t maxBytes = 65536)
        {
            outResponse.clear();
            uint64_t now = NowMs();
            if (now >= deadlineMs) return false;

            sockaddr_in sa{};
            sa.sin_family = AF_INET;
            sa.sin_port = htons(port);
            if (inet_pton(AF_INET, host.c_str(), &sa.sin_addr) != 1) return false;

            SockFd s = ::socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
            if (s == kInvalidSock) return false;
            SetNonBlock(s);
#ifdef SO_NOSIGPIPE
            int noSigPipe = 1;
            setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, sizeof(noSigPipe));
#endif

            int rc = ::connect(s, reinterpret_cast<const sockaddr*>(&sa), sizeof(sa));
            if (rc != 0)
            {
                now = NowMs();
                if (now >= deadlineMs) { CloseSock(s); return false; }
                int rem = static_cast<int>((std::min<uint64_t>)(deadlineMs - now, 120ULL));
                if (PollSingle(s, kPollWrite, rem) <= 0) { CloseSock(s); return false; }
                int soErr = 0;
#ifdef _WIN32
                int errLen = sizeof(soErr);
                getsockopt(s, SOL_SOCKET, SO_ERROR, reinterpret_cast<char*>(&soErr), &errLen);
#else
                socklen_t errLen = sizeof(soErr);
                getsockopt(s, SOL_SOCKET, SO_ERROR, &soErr, &errLen);
#endif
                if (soErr != 0) { CloseSock(s); return false; }
            }

            int sendFlags = 0;
#ifdef MSG_NOSIGNAL
            sendFlags = MSG_NOSIGNAL;
#endif
            size_t totalSent = 0;
            while (totalSent < request.size())
            {
                now = NowMs();
                if (now >= deadlineMs) { CloseSock(s); return false; }
                int sent = static_cast<int>(::send(s, request.data() + totalSent,
                                                   static_cast<int>(request.size() - totalSent), sendFlags));
                if (sent > 0)
                {
                    totalSent += static_cast<size_t>(sent);
                }
                else
                {
                    int rem = static_cast<int>((std::min<uint64_t>)(deadlineMs - now, 50ULL));
                    if (PollSingle(s, kPollWrite, rem) <= 0) { CloseSock(s); return false; }
                }
            }

            char buf[4096];
            while (outResponse.size() < maxBytes)
            {
                now = NowMs();
                if (now >= deadlineMs) break;
                int rem = static_cast<int>((std::min<uint64_t>)(deadlineMs - now, 60ULL));
                int pr = PollSingle(s, kPollRead, rem);
                if (pr <= 0) break;
                int n = static_cast<int>(::recv(s, buf, sizeof(buf), 0));
                if (n <= 0) break;
                const size_t take = (std::min)(static_cast<size_t>(n), maxBytes - outResponse.size());
                outResponse.append(buf, take);
            }

            CloseSock(s);
            return !outResponse.empty();
        }

        inline std::string ExtractXmlTag(const std::string& xml, size_t startPos, size_t endPos, const char* tagName)
        {
            const std::string openTag = std::string("<") + tagName;
            const std::string closeTag = std::string("</") + tagName + ">";
            const std::string lowXml = natpunch::ToLowerAscii(xml.substr(startPos, endPos - startPos).c_str());
            const std::string lowOpen = natpunch::ToLowerAscii(openTag.c_str());
            const std::string lowClose = natpunch::ToLowerAscii(closeTag.c_str());

            size_t o = lowXml.find(lowOpen);
            if (o == std::string::npos) return {};
            size_t gt = lowXml.find('>', o + lowOpen.size());
            if (gt == std::string::npos) return {};
            size_t c = lowXml.find(lowClose, gt + 1);
            if (c == std::string::npos || c <= gt + 1) return {};
            std::string val = xml.substr(startPos + gt + 1, c - (gt + 1));
            while (!val.empty() && (val.front() == ' ' || val.front() == '\t' || val.front() == '\r' || val.front() == '\n'))
                val.erase(val.begin());
            while (!val.empty() && (val.back() == ' ' || val.back() == '\t' || val.back() == '\r' || val.back() == '\n'))
                val.pop_back();
            return val;
        }

        inline bool ParseIgdControlService(const std::string& xml, std::string& outServiceType, std::string& outControlPath)
        {
            static constexpr const char* kCandidates[] = {
                "urn:schemas-upnp-org:service:WANIPConnection:2",
                "urn:schemas-upnp-org:service:WANIPConnection:1",
                "urn:schemas-upnp-org:service:WANPPPConnection:1"
            };
            const std::string lowXml = natpunch::ToLowerAscii(xml.c_str());
            for (const char* targetSvc : kCandidates)
            {
                const std::string lowSvc = natpunch::ToLowerAscii(targetSvc);
                size_t pos = lowXml.find(lowSvc);
                if (pos == std::string::npos) continue;
                size_t svcStart = lowXml.rfind("<service", pos);
                size_t svcEnd = lowXml.find("</service>", pos);
                if (svcStart == std::string::npos || svcEnd == std::string::npos || svcEnd <= svcStart) continue;
                std::string ctrl = ExtractXmlTag(xml, svcStart, svcEnd, "controlURL");
                if (ctrl.empty()) continue;
                if (ctrl.rfind("http://", 0) == 0 || ctrl.rfind("HTTP://", 0) == 0)
                {
                    std::string h, p;
                    uint16_t pt = 80;
                    if (ParseHttpUrl(ctrl, h, pt, p)) ctrl = p;
                }
                else if (ctrl.front() != '/')
                {
                    ctrl = "/" + ctrl;
                }
                outServiceType = targetSvc;
                outControlPath = ctrl;
                return true;
            }
            return false;
        }

        inline bool TryNatPmpMap(uint32_t gatewayIpHost, uint16_t internalPort, uint16_t desiredExternalPort,
                                 uint32_t lifetimeSec, uint64_t deadlineMs, PortMapResult& out)
        {
            if (gatewayIpHost == 0 || internalPort == 0) return false;
            if (natpunch::ClassifyIPv4(gatewayIpHost) != natpunch::IPv4Class::Lan) return false;
            uint64_t now = NowMs();
            if (now >= deadlineMs) return false;

            SockFd s = ::socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
            if (s == kInvalidSock) return false;
            SetNonBlock(s);

            sockaddr_in gw{};
            gw.sin_family = AF_INET;
            gw.sin_addr.s_addr = htonl(gatewayIpHost);
            gw.sin_port = htons(5351);

            uint8_t extReq[2] = {0x00, 0x00};
            uint8_t mapReq[12]{};
            mapReq[0] = 0x00; 
            mapReq[1] = 0x01; 
            WriteBE16(mapReq + 4, internalPort);
            WriteBE16(mapReq + 6, desiredExternalPort);
            WriteBE32(mapReq + 8, lifetimeSec);

            ::sendto(s, reinterpret_cast<const char*>(extReq), sizeof(extReq), 0,
                     reinterpret_cast<const sockaddr*>(&gw), sizeof(gw));
            ::sendto(s, reinterpret_cast<const char*>(mapReq), sizeof(mapReq), 0,
                     reinterpret_cast<const sockaddr*>(&gw), sizeof(gw));

            uint32_t extIp = 0;
            uint16_t mappedPort = 0;
            const uint64_t pmpDeadline = (std::min<uint64_t>)(deadlineMs, now + 55ULL);
            while (NowMs() < pmpDeadline)
            {
                const int rem = static_cast<int>(pmpDeadline - NowMs());
                if (rem <= 0) break;
                if (PollSingle(s, kPollRead, rem) <= 0) break;
                uint8_t resp[64]{};
                sockaddr_in from{};
#ifdef _WIN32
                int fromLen = sizeof(from);
#else
                socklen_t fromLen = sizeof(from);
#endif
                int n = static_cast<int>(::recvfrom(s, reinterpret_cast<char*>(resp), sizeof(resp), 0,
                                                    reinterpret_cast<sockaddr*>(&from), &fromLen));
                if (n < 12 || from.sin_addr.s_addr != gw.sin_addr.s_addr) continue;
                if (resp[0] != 0x00) continue;
                const uint16_t resultCode = ReadBE16(resp + 2);
                if (resultCode != 0) continue;
                if (resp[1] == 0x80 && n >= 12)
                {
                    extIp = ReadBE32(resp + 8);
                }
                else if (resp[1] == 0x81 && n >= 16)
                {
                    mappedPort = ReadBE16(resp + 10);
                }
                if (mappedPort != 0 && extIp != 0) break;
            }
            CloseSock(s);

            if (mappedPort == 0) return false;
            out.mapped = true;
            out.viaNatPmp = true;
            out.externalIpHost = extIp;
            out.externalPort = mappedPort;
            out.internalPort = internalPort;
            out.gatewayIpHost = gatewayIpHost;
            return true;
        }

        inline bool TryUpnpIgdMap(uint32_t localLanIpHost, uint32_t gatewayIpHost, uint16_t internalPort,
                                  uint16_t desiredExternalPort, uint32_t lifetimeSec,
                                  uint64_t deadlineMs, PortMapResult& out)
        {
            if (localLanIpHost == 0 || internalPort == 0) return false;
            if (natpunch::ClassifyIPv4(localLanIpHost) != natpunch::IPv4Class::Lan) return false;
            uint64_t now = NowMs();
            if (now >= deadlineMs) return false;

            SockFd s = ::socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
            if (s == kInvalidSock) return false;
            SetNonBlock(s);

            sockaddr_in bindAddr{};
            bindAddr.sin_family = AF_INET;
            bindAddr.sin_addr.s_addr = htonl(localLanIpHost);
            bindAddr.sin_port = 0;
            ::bind(s, reinterpret_cast<const sockaddr*>(&bindAddr), sizeof(bindAddr));

            static constexpr const char* kSearchTargets[] = {
                "urn:schemas-upnp-org:device:InternetGatewayDevice:1",
                "urn:schemas-upnp-org:service:WANIPConnection:1"
            };
            sockaddr_in mcast{};
            mcast.sin_family = AF_INET;
            inet_pton(AF_INET, "239.255.255.250", &mcast.sin_addr);
            mcast.sin_port = htons(1900);

            sockaddr_in gw1900{};
            gw1900.sin_family = AF_INET;
            gw1900.sin_addr.s_addr = htonl(gatewayIpHost);
            gw1900.sin_port = htons(1900);

            for (const char* st : kSearchTargets)
            {
                char req[256];
                int len = std::snprintf(
                    req, sizeof(req),
                    "M-SEARCH * HTTP/1.1\r\n"
                    "HOST: 239.255.255.250:1900\r\n"
                    "MAN: \"ssdp:discover\"\r\n"
                    "MX: 1\r\n"
                    "ST: %s\r\n\r\n",
                    st);
                if (len <= 0) continue;
                ::sendto(s, req, len, 0, reinterpret_cast<const sockaddr*>(&mcast), sizeof(mcast));
                if (gatewayIpHost != 0 && natpunch::ClassifyIPv4(gatewayIpHost) == natpunch::IPv4Class::Lan)
                {
                    ::sendto(s, req, len, 0, reinterpret_cast<const sockaddr*>(&gw1900), sizeof(gw1900));
                }
            }

            std::string locationUrl;
            const uint64_t ssdpDeadline = (std::min<uint64_t>)(deadlineMs, now + 95ULL);
            while (NowMs() < ssdpDeadline && locationUrl.empty())
            {
                int rem = static_cast<int>(ssdpDeadline - NowMs());
                if (rem <= 0) break;
                if (PollSingle(s, kPollRead, rem) <= 0) break;
                char buf[2048]{};
                sockaddr_in from{};
#ifdef _WIN32
                int fromLen = sizeof(from);
#else
                socklen_t fromLen = sizeof(from);
#endif
                int n = static_cast<int>(::recvfrom(s, buf, sizeof(buf) - 1, 0,
                                                    reinterpret_cast<sockaddr*>(&from), &fromLen));
                if (n <= 0) continue;
                if (natpunch::ClassifyIPv4(ntohl(from.sin_addr.s_addr)) != natpunch::IPv4Class::Lan) continue;
                std::string resp(buf, static_cast<size_t>(n));
                std::string low = natpunch::ToLowerAscii(resp.c_str());
                size_t locPos = low.find("\nlocation:");
                if (locPos == std::string::npos && low.rfind("location:", 0) == 0) locPos = 0;
                else if (locPos != std::string::npos) locPos += 1;
                if (locPos != std::string::npos)
                {
                    size_t valStart = locPos + 9;
                    size_t lineEnd = resp.find('\n', valStart);
                    locationUrl = (lineEnd == std::string::npos)
                                      ? resp.substr(valStart)
                                      : resp.substr(valStart, lineEnd - valStart);
                }
            }
            CloseSock(s);

            if (locationUrl.empty()) return false;
            std::string igdHost, descPath;
            uint16_t igdPort = 80;
            if (!ParseHttpUrl(locationUrl, igdHost, igdPort, descPath)) return false;

            std::string getReq =
                "GET " + descPath + " HTTP/1.1\r\n"
                "Host: " + igdHost + ":" + std::to_string(igdPort) + "\r\n"
                "Connection: close\r\n\r\n";
            std::string descResp;
            if (!HttpExchange(igdHost, igdPort, getReq, deadlineMs, descResp)) return false;

            std::string svcType, ctrlPath;
            if (!ParseIgdControlService(descResp, svcType, ctrlPath)) return false;

            const std::string lanStr = IPv4ToString(localLanIpHost);
            std::string soapBody =
                "<?xml version=\"1.0\"?>"
                "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" "
                "s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\">"
                "<s:Body>"
                "<u:AddPortMapping xmlns:u=\"" + svcType + "\">"
                "<NewRemoteHost></NewRemoteHost>"
                "<NewExternalPort>" + std::to_string(desiredExternalPort) + "</NewExternalPort>"
                "<NewProtocol>UDP</NewProtocol>"
                "<NewInternalPort>" + std::to_string(internalPort) + "</NewInternalPort>"
                "<NewInternalClient>" + lanStr + "</NewInternalClient>"
                "<NewEnabled>1</NewEnabled>"
                "<NewPortMappingDescription>Osmium</NewPortMappingDescription>"
                "<NewLeaseDuration>" + std::to_string(lifetimeSec) + "</NewLeaseDuration>"
                "</u:AddPortMapping>"
                "</s:Body></s:Envelope>";

            std::string postReq =
                "POST " + ctrlPath + " HTTP/1.1\r\n"
                "Host: " + igdHost + ":" + std::to_string(igdPort) + "\r\n"
                "Content-Type: text/xml; charset=\"utf-8\"\r\n"
                "SOAPACTION: \"" + svcType + "#AddPortMapping\"\r\n"
                "Content-Length: " + std::to_string(soapBody.size()) + "\r\n"
                "Connection: close\r\n\r\n" + soapBody;

            std::string mapResp;
            if (!HttpExchange(igdHost, igdPort, postReq, deadlineMs, mapResp, 8192)) return false;
            if (mapResp.find(" 200 ") == std::string::npos) return false;

            
            uint32_t extIpHost = 0;
            if (NowMs() + 40ULL < deadlineMs)
            {
                std::string ipBody =
                    "<?xml version=\"1.0\"?>"
                    "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" "
                    "s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\">"
                    "<s:Body>"
                    "<u:GetExternalIPAddress xmlns:u=\"" + svcType + "\"/>"
                    "</s:Body></s:Envelope>";
                std::string ipReq =
                    "POST " + ctrlPath + " HTTP/1.1\r\n"
                    "Host: " + igdHost + ":" + std::to_string(igdPort) + "\r\n"
                    "Content-Type: text/xml; charset=\"utf-8\"\r\n"
                    "SOAPACTION: \"" + svcType + "#GetExternalIPAddress\"\r\n"
                    "Content-Length: " + std::to_string(ipBody.size()) + "\r\n"
                    "Connection: close\r\n\r\n" + ipBody;
                std::string ipResp;
                if (HttpExchange(igdHost, igdPort, ipReq, deadlineMs, ipResp, 8192))
                {
                    std::string extStr = ExtractXmlTag(ipResp, 0, ipResp.size(), "NewExternalIPAddress");
                    in_addr a{};
                    if (!extStr.empty() && inet_pton(AF_INET, extStr.c_str(), &a) == 1)
                    {
                        extIpHost = ntohl(a.s_addr);
                    }
                }
            }

            out.mapped = true;
            out.viaNatPmp = false;
            out.externalIpHost = extIpHost;
            out.externalPort = desiredExternalPort;
            out.internalPort = internalPort;
            out.gatewayIpHost = gatewayIpHost;
            out.upnpHost = igdHost;
            out.upnpPort = igdPort;
            out.upnpControlPath = ctrlPath;
            out.upnpServiceType = svcType;
            return true;
        }
    } 

    inline PortMapResult TryMapUdp(uint32_t localLanIpHost, uint32_t gatewayIpHost, uint16_t internalPort,
                                   uint32_t lifetimeSec = 3600, uint64_t timeoutMs = 220)
    {
        PortMapResult res;
        if (localLanIpHost == 0 || internalPort == 0) return res;
        const uint64_t deadlineMs = detail::NowMs() + timeoutMs;

        if (gatewayIpHost != 0 &&
            detail::TryNatPmpMap(gatewayIpHost, internalPort, internalPort, lifetimeSec, deadlineMs, res))
        {
            return res;
        }
        detail::TryUpnpIgdMap(localLanIpHost, gatewayIpHost, internalPort, internalPort, lifetimeSec, deadlineMs, res);
        return res;
    }

    inline void UnmapUdp(const PortMapResult& res)
    {
        if (!res.mapped || res.externalPort == 0) return;
        if (res.viaNatPmp && res.gatewayIpHost != 0)
        {
            detail::SockFd s = ::socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
            if (s == detail::kInvalidSock) return;
            sockaddr_in gw{};
            gw.sin_family = AF_INET;
            gw.sin_addr.s_addr = htonl(res.gatewayIpHost);
            gw.sin_port = htons(5351);
            uint8_t delReq[12]{};
            delReq[0] = 0x00;
            delReq[1] = 0x01;
            detail::WriteBE16(delReq + 4, res.internalPort);
            ::sendto(s, reinterpret_cast<const char*>(delReq), sizeof(delReq), 0,
                     reinterpret_cast<const sockaddr*>(&gw), sizeof(gw));
            detail::CloseSock(s);
            return;
        }
        if (!res.upnpHost.empty() && !res.upnpControlPath.empty() && !res.upnpServiceType.empty())
        {
            std::string soapBody =
                "<?xml version=\"1.0\"?>"
                "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" "
                "s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\">"
                "<s:Body>"
                "<u:DeletePortMapping xmlns:u=\"" + res.upnpServiceType + "\">"
                "<NewRemoteHost></NewRemoteHost>"
                "<NewExternalPort>" + std::to_string(res.externalPort) + "</NewExternalPort>"
                "<NewProtocol>UDP</NewProtocol>"
                "</u:DeletePortMapping>"
                "</s:Body></s:Envelope>";
            std::string postReq =
                "POST " + res.upnpControlPath + " HTTP/1.1\r\n"
                "Host: " + res.upnpHost + ":" + std::to_string(res.upnpPort) + "\r\n"
                "Content-Type: text/xml; charset=\"utf-8\"\r\n"
                "SOAPACTION: \"" + res.upnpServiceType + "#DeletePortMapping\"\r\n"
                "Content-Length: " + std::to_string(soapBody.size()) + "\r\n"
                "Connection: close\r\n\r\n" + soapBody;
            std::string ignored;
            detail::HttpExchange(res.upnpHost, res.upnpPort, postReq, detail::NowMs() + 45ULL, ignored, 1024);
        }
    }
} 
