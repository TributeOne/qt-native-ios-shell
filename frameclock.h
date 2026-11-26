#pragma once

#include <QAbstractAnimation>
#include <QElapsedTimer>
#include <QList>
#include <QPointer>
#include <functional>

// One clock for all Flutter-style animations (FlutterScroller's flings, CupertinoNavigator's
// page transitions), like Flutter's SchedulerBinding with its frame time stamp.
//
// It ticks once per frame from Qt Quick's animation driver: that call sits at the right
// place in the render loop (the changes land in the next synced frame) and happens right
// after the render thread synced, so it is tied to the display's vsync. The time comes from
// QElapsedTimer::nsecsElapsed(), sampled once at the start of each tick, so every consumer
// sees the same sub-millisecond frame time. (The animation driver's own time is whole
// milliseconds, truncated from its vsync prediction, which jitters by up to 1 ms.)
//
// Like a Flutter Ticker, a consumer that subscribes during a tick gets its first call in the
// next frame; frameTime() then is the time to use as its start (Ticker.start takes
// currentFrameTimeStamp inside a frame).
class FrameClock : public QAbstractAnimation
{
public:
    using Callback = std::function<void(double frameTimeMs)>;

    static FrameClock *instance();

    // calls `tick` once per frame with the frame time in ms until unsubscribed; one
    // subscription per owner, subscribing again replaces the callback
    void subscribe(QObject *owner, Callback tick);
    void unsubscribe(QObject *owner);
    bool isSubscribed(QObject *owner) const;

    // inside a tick: the current frame's time (ms, any origin); outside: the last frame's
    bool inFrame() const { return m_inFrame; }
    double frameTime() const { return m_frameTime; }

    int duration() const override { return -1; }

protected:
    void updateCurrentTime(int ms) override;

private:
    FrameClock();
    struct Subscriber {
        QPointer<QObject> owner;
        Callback tick;
        quint64 serial; // subscribers newer than the running tick wait for the next frame
    };
    QList<Subscriber> m_subscribers;
    QElapsedTimer m_timer;
    quint64 m_serial = 0;
    double m_frameTime = 0;
    bool m_inFrame = false;
    bool m_starting = false;
};
