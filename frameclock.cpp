#include "frameclock.h"

FrameClock::FrameClock()
{
    m_timer.start();
}

FrameClock *FrameClock::instance()
{
    static FrameClock *clock = new FrameClock; // lives as long as the app
    return clock;
}

void FrameClock::subscribe(QObject *owner, Callback tick)
{
    for (Subscriber &s : m_subscribers) {
        if (s.owner == owner) {
            s.tick = std::move(tick);
            return;
        }
    }
    m_subscribers.append({ owner, std::move(tick), ++m_serial });
    if (state() != Running) {
        // start() reports time 0 right away, outside a frame; that call is not a tick
        m_starting = true;
        start();
        m_starting = false;
    }
}

void FrameClock::unsubscribe(QObject *owner)
{
    for (qsizetype i = 0; i < m_subscribers.size(); ++i) {
        if (m_subscribers[i].owner == owner) {
            m_subscribers.removeAt(i);
            break;
        }
    }
    // inside a tick the loop stops the clock when it is done
    if (m_subscribers.isEmpty() && !m_inFrame)
        stop();
}

bool FrameClock::isSubscribed(QObject *owner) const
{
    for (const Subscriber &s : m_subscribers)
        if (s.owner == owner)
            return true;
    return false;
}

void FrameClock::updateCurrentTime(int)
{
    if (m_starting || m_inFrame)
        return;
    m_frameTime = m_timer.nsecsElapsed() / 1e6;
    m_inFrame = true;
    const quint64 last = m_serial;
    // callbacks may subscribe and unsubscribe; walk a copy, skip the ones gone meanwhile
    const QList<Subscriber> subscribers = m_subscribers;
    for (const Subscriber &s : subscribers) {
        if (s.serial > last || !s.owner)
            continue;
        bool still = false;
        for (const Subscriber &c : std::as_const(m_subscribers))
            still |= c.serial == s.serial;
        if (still)
            s.tick(m_frameTime);
    }
    m_inFrame = false;
    m_subscribers.removeIf([](const Subscriber &s) { return !s.owner; });
    if (m_subscribers.isEmpty())
        stop();
}
