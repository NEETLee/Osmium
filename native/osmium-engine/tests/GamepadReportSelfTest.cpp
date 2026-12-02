// Build: cl /nologo /O2 /std:c++20 /EHsc /I..\src /I..\include GamepadReportSelfTest.cpp
#include "UsbIpVirtualDevices.h"

#include <cstdio>
#include <cstdint>

static int g_Failures = 0;

#define CHECK(cond)                                                          \
    do                                                                       \
    {                                                                        \
        if (!(cond))                                                         \
        {                                                                    \
            std::printf("FAIL %s:%d  %s\n", __FILE__, __LINE__, #cond);      \
            ++g_Failures;                                                    \
        }                                                                    \
    } while (0)

static int16_t ReadLe16(const uint8_t* p)
{
    return static_cast<int16_t>(static_cast<uint16_t>(p[0]) | (static_cast<uint16_t>(p[1]) << 8));
}

int main()
{
    using namespace osmium;

    uint8_t out[20]{};
    VirtualGamepadReport neutral{};
    PackXusbInputReport(neutral, out);
    CHECK(out[0] == 0x00 && out[1] == 0x14);
    for (int i = 2; i < 20; ++i) CHECK(out[i] == 0);

    VirtualGamepadReport rpt{};
    rpt.buttonsMask = 0x1001; // A (0x1000) + DPAD_UP (0x0001)
    rpt.leftTrigger = 200;
    rpt.rightTrigger = 255;
    rpt.leftThumbX = 12345;
    rpt.leftThumbY = -32768; // SDL full up -> XInput full up (+32767, no signed overflow)
    rpt.rightThumbX = -10000;
    rpt.rightThumbY = 16000; // SDL down -> XInput down (-16000)

    PackXusbInputReport(rpt, out);
    CHECK(out[0] == 0x00 && out[1] == 0x14);
    CHECK(out[2] == 0x01 && out[3] == 0x10);
    CHECK(out[4] == 200 && out[5] == 255);
    CHECK(ReadLe16(out + 6) == 12345);
    CHECK(ReadLe16(out + 8) == 32767);
    CHECK(ReadLe16(out + 10) == -10000);
    CHECK(ReadLe16(out + 12) == -16000);
    for (int i = 14; i < 20; ++i) CHECK(out[i] == 0);

    uint16_t motors = 0;
    const uint8_t rumble[] = {0, 8, 0, 0xA3, 0x47, 0, 0, 0};
    const uint8_t led[] = {1, 3, 2};
    const uint8_t stop[] = {0, 8, 0, 0, 0, 0, 0, 0};
    CHECK(DecodeXusbRumbleReport(rumble, sizeof(rumble), motors) && motors == 0x47A3);
    CHECK(!DecodeXusbRumbleReport(led, sizeof(led), motors) && motors == 0x47A3);
    CHECK(DecodeXusbRumbleReport(stop, sizeof(stop), motors) && motors == 0);

    std::printf(g_Failures == 0 ? "GamepadReportSelfTest: all passed\n" : "GamepadReportSelfTest: %d failure(s)\n",
                g_Failures);
    return g_Failures == 0 ? 0 : 1;
}
