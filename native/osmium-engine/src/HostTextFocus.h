#pragma once

#include "OsmiumCommon.h"
#include <atomic>
#include <condition_variable>
#include <functional>
#include <mutex>
#include <thread>

namespace osmium
{
    class HostTextFocus
    {
    public:
        struct State
        {
            bool active = false;
            bool hasRect = false;
            uint16_t serial = 0;
            float x = 0.0f;
            float y = 0.0f;
            float w = 0.0f;
            float h = 0.0f;
        };

        using Sink = std::function<void(const State&)>;

        HostTextFocus() = default;
        ~HostTextFocus();

        HostTextFocus(const HostTextFocus&) = delete;
        HostTextFocus& operator=(const HostTextFocus&) = delete;


        void Start(Sink sink);
        void RequestStop();
        void Stop();
        void SetDisplayRect(RECT rect);

    private:
        void Run();

        std::thread m_Thread;
        std::mutex m_ControlMutex;
        std::mutex m_Mutex;
        std::condition_variable m_Cv;
        bool m_Stop = false;
        RECT m_DisplayRect{0, 0, 1920, 1080};
        Sink m_Sink;
    };
}
