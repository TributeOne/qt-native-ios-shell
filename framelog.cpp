#include "framelog.h"

#include <QAbstractAnimation>
#include <QCoreApplication>
#include <QDebug>
#include <QStringList>

#include <algorithm>
#include <cmath>
#include <deque>

namespace {

// gap that ends an episode, and the shortest episode that counts
constexpr double kGapMs = 50.0;
constexpr size_t kMinFrames = 3;
constexpr double kSlowMs = 12.0;
// a longer episode (autoscroll) is logged in parts of this length, since the app is usually
// ended by a signal, which logs nothing more
constexpr double kPartMs = 2000.0;

constexpr int kRouteActivities = FrameLog::Push | FrameLog::Pop | FrameLog::BackSwipe | FrameLog::Settle;
constexpr int kPlayerActivities = FrameLog::PlayerOpen | FrameLog::PlayerClose | FrameLog::PlayerCancel;

// one clock for all windows (ms), so frames and animation steps compare
QElapsedTimer &logClock()
{
    static QElapsedTimer c;
    if (!c.isValid())
        c.start();
    return c;
}
double nowMs() { return logClock().nsecsElapsed() / 1e6; }

double g_lastNote = -1e9; // GUI thread: the last note's time

// GUI thread: the page change being timed (FrameLog::navStart), NaN: not reached yet
struct NavTiming {
    QString what;
    const void *navigator = nullptr;
    double request = qQNaN(), call = qQNaN(), startX = qQNaN(), moved = qQNaN();
};
NavTiming g_nav;

double percentile(const std::vector<double> &sorted, double p)
{
    if (sorted.empty())
        return 0.0;
    const size_t i = size_t(std::ceil(p * double(sorted.size())));
    return sorted[std::clamp<size_t>(i, 1, sorted.size()) - 1];
}

// "median/p95/max" of the values that are not NaN, empty if none
QString spread(std::vector<double> values)
{
    values.erase(std::remove_if(values.begin(), values.end(), [](double v) { return std::isnan(v); }),
                 values.end());
    if (values.empty())
        return {};
    std::sort(values.begin(), values.end());
    return QStringLiteral("%1/%2/%3")
            .arg(percentile(values, 0.5), 0, 'f', 2)
            .arg(percentile(values, 0.95), 0, 'f', 2)
            .arg(values.back(), 0, 'f', 2);
}

QString activityNames(int flags)
{
    static const std::pair<int, const char *> names[] = {
        { FrameLog::Drag, "drag" },           { FrameLog::Fling, "fling" },
        { FrameLog::Push, "push" },           { FrameLog::Pop, "pop" },
        { FrameLog::BackSwipe, "backswipe" }, { FrameLog::Settle, "settle" },
        { FrameLog::Autoscroll, "autoscroll" }, { FrameLog::PlayerOpen, "open" },
        { FrameLog::PlayerClose, "close" },   { FrameLog::PlayerCancel, "cancel" },
    };
    QStringList out;
    for (const auto &[flag, name] : names)
        if (flags & flag)
            out << QString::fromLatin1(name);
    return out.isEmpty() ? QStringLiteral("other") : out.join(u'+');
}

// Steps of Qt Quick's animation driver (the unified animation timer), recorded while the
// player window is shown. A running animation keeps the driver going anyway (the player's
// test animation), so the probe adds no frames of its own then.
class AnimProbe : public QAbstractAnimation
{
public:
    int duration() const override { return -1; }
    std::deque<double> steps;

protected:
    void updateCurrentTime(int) override
    {
        steps.push_back(nowMs());
        while (steps.size() > 4096)
            steps.pop_front();
    }
};

AnimProbe *g_probe = nullptr;

} // namespace

// One window's episodes (what FrameLog did for its single window before).
class FrameLogTracker : public QObject
{
public:
    FrameLogTracker(FrameLog *log, const QString &name) : QObject(log), m_log(log), m_name(name)
    {
        m_gapTimer.setSingleShot(true);
        connect(&m_gapTimer, &QTimer::timeout, this, [this] { checkGap(); });
    }

    // one frame's steps on the render thread (ms on logClock(); NaN: not seen)
    struct Steps {
        double frameBegin, syncStart, syncEnd, renderStart, renderEnd, animating, mainLate;
    };

    QPointer<QQuickWindow> window;
    int activities = 0; // noted since the episode started (GUI thread)

    void setWindow(QQuickWindow *w)
    {
        for (const QMetaObject::Connection &c : std::as_const(m_connections))
            QObject::disconnect(c);
        m_connections.clear();
        if (!m_times.empty())
            closeEpisode(false);
        window = w;
        if (!w)
            return;
        // direct: on the threaded render loop these run on the render thread (afterAnimating
        // on the GUI thread); the times are taken there and each frame is handed to the GUI
        // thread after its swap
        const auto on = [&](auto signal, auto slot) {
            m_connections << connect(w, signal, this, slot, Qt::DirectConnection);
        };
        on(&QQuickWindow::afterAnimating, [this] {
            m_animating = nowMs();
            m_mainLate = frameLogLinkLatenessMs();
        });
        on(&QQuickWindow::beforeFrameBegin, [this] {
            const double nan = qQNaN();
            m_steps = { nowMs(), nan, nan, nan, nan, nan, nan };
        });
        on(&QQuickWindow::beforeSynchronizing, [this] {
            m_steps.syncStart = nowMs();
            // the GUI thread waits for the sync now, so its last values belong to this frame
            m_steps.animating = m_animating.exchange(qQNaN());
            m_steps.mainLate = m_mainLate.exchange(qQNaN());
        });
        on(&QQuickWindow::afterSynchronizing, [this] { m_steps.syncEnd = nowMs(); });
        on(&QQuickWindow::beforeRendering, [this] { m_steps.renderStart = nowMs(); });
        on(&QQuickWindow::afterRendering, [this] { m_steps.renderEnd = nowMs(); });
        on(&QQuickWindow::frameSwapped, [this] {
            const double t = nowMs();
            const Steps steps = m_steps;
            QMetaObject::invokeMethod(this, [this, t, steps] { onFrame(t, steps); }, Qt::QueuedConnection);
        });
    }

    void onFrame(double t, const Steps &steps)
    {
        if (!m_platformStarted) {
            // the display links exist by the first frame
            m_platformStarted = true;
            frameLogPlatformStart(m_name);
        }
        if (!m_times.empty() && t - m_times.back() > kGapMs)
            closeEpisode(false);
        else if (!m_times.empty() && t - m_times.front() >= kPartMs)
            closeEpisode(true);
        if (m_times.empty()) {
            // notes long before the first frame belonged to nothing that rendered
            if (nowMs() - g_lastNote > 2 * kGapMs)
                activities = 0;
            m_lastShown = t;
        }
        if (m_log->autoscrollOn() && m_name == QLatin1String("main"))
            activities |= FrameLog::Autoscroll;
        if (!std::isnan(g_nav.moved) && steps.syncStart >= g_nav.moved && m_name == QLatin1String("main"))
            logNav(t);
        m_times.push_back(t);
        m_frameSteps.push_back(steps);
        const double link = frameLogLinkPeriodMs();
        if (!std::isnan(link))
            m_linkPeriods.push_back(link);
        if (m_times.size() >= kMinFrames && t - m_lastShown >= 250.0) {
            m_lastShown = t;
            m_log->reportFps(this, int(std::lround((m_times.size() - 1) * 1000.0 / (t - m_times.front()))));
        }
        m_gapTimer.start(int(kGapMs) + 10);
    }

    // the first frame synced after the page moved (see FrameLog::navStart)
    void logNav(double swapped)
    {
        if (m_log->logging()) {
            qInfo().noquote() << QStringLiteral("nav: %1 request->call=%2ms call->moved=%3ms moved->swapped=%4ms total=%5ms")
                                         .arg(g_nav.what)
                                         .arg(g_nav.call - g_nav.request, 0, 'f', 1)
                                         .arg(g_nav.moved - g_nav.call, 0, 'f', 1)
                                         .arg(swapped - g_nav.moved, 0, 'f', 1)
                                         .arg(swapped - g_nav.request, 0, 'f', 1);
        }
        g_nav = {};
    }

    // the timer runs on arrival times, the gap is measured on the frames' time stamps
    void checkGap()
    {
        if (m_times.empty())
            return;
        const double since = nowMs() - m_times.back();
        if (since > kGapMs)
            closeEpisode(false);
        else
            m_gapTimer.start(int(kGapMs - since) + 1);
    }

    // a mark: the running episode ends here, the next one starts with `next`
    void split(int next)
    {
        if (!m_times.empty())
            closeEpisode(false);
        activities = next;
    }

    void closeEpisode(bool part)
    {
        m_gapTimer.stop();
        const std::vector<double> times = std::move(m_times);
        std::vector<double> links = std::move(m_linkPeriods);
        const std::vector<Steps> steps = std::move(m_frameSteps);
        m_times.clear();
        m_linkPeriods.clear();
        m_frameSteps.clear();
        const int acts = activities;
        activities = 0;
        // a part: the next one starts at its last frame, so no interval is lost
        const int partNumber = part || m_part > 0 ? ++m_part : 0;
        if (part) {
            m_times.push_back(times.back());
            m_frameSteps.push_back(steps.back());
            m_lastShown = times.back();
            activities = acts & ~kPlayerActivities; // a transition does not last 2 s
        } else {
            m_part = 0;
        }
        if (times.size() < kMinFrames)
            return;

        std::vector<double> intervals;
        intervals.reserve(times.size() - 1);
        for (size_t i = 1; i < times.size(); ++i)
            intervals.push_back(times[i] - times[i - 1]);
        std::sort(intervals.begin(), intervals.end());
        const double dur = times.back() - times.front();
        const double fps = dur > 0 ? intervals.size() * 1000.0 / dur : 0.0;
        m_log->reportFps(this, int(std::lround(fps)));
        if (!m_log->logging())
            return;
        const QString tag = (acts & kRouteActivities) ? QStringLiteral("[route] ")
                : (acts & kPlayerActivities)          ? QStringLiteral("[player] ")
                                                      : QString();
        const QString names = activityNames(acts);
        const auto slow = std::count_if(intervals.begin(), intervals.end(), [](double d) { return d > kSlowMs; });
        QString line = QStringLiteral("frames: %1%2 n=%3 dur=%4ms fps=%5 median=%6ms p95=%7ms max=%8ms slow(>12ms)=%9")
                               .arg(tag, names)
                               .arg(times.size())
                               .arg(dur, 0, 'f', 1)
                               .arg(fps, 0, 'f', 1)
                               .arg(percentile(intervals, 0.5), 0, 'f', 2)
                               .arg(percentile(intervals, 0.95), 0, 'f', 2)
                               .arg(intervals.back(), 0, 'f', 2)
                               .arg(slow);
        const QString chrome = m_log->chrome();
        line += QStringLiteral(" chrome=%1 window=%2").arg(chrome.isEmpty() ? QStringLiteral("?") : chrome, m_name);
        if (partNumber > 0)
            line += QStringLiteral(" part=%1%2").arg(partNumber).arg(part ? "" : " (end)");
        if (!links.empty()) {
            std::sort(links.begin(), links.end());
            line += QStringLiteral(" link=%1ms").arg(percentile(links, 0.5), 0, 'f', 2);
        }
        if (g_probe) {
            // animation driver steps during this episode
            std::vector<double> anim;
            double last = qQNaN();
            for (double s : g_probe->steps) {
                if (s < times.front() - 10.0 || s > times.back())
                    continue;
                if (!std::isnan(last))
                    anim.push_back(s - last);
                last = s;
            }
            const QString text = spread(anim);
            if (!text.isEmpty())
                line += QStringLiteral(" anim=%1ms(%2)").arg(text).arg(anim.size() + 1);
        }
        qInfo().noquote() << line;

        // the phases of each frame (see the header)
        std::vector<double> sync, render, swap, begin, polish, mainLate;
        for (size_t i = 0; i < steps.size(); ++i) {
            const Steps &s = steps[i];
            sync.push_back(s.syncEnd - s.syncStart);
            render.push_back(s.renderEnd - s.renderStart);
            swap.push_back(times[i] - s.renderEnd);
            // beginFrame lies between beforeFrameBegin and whichever step comes next
            double next = qQNaN();
            for (double v : { s.syncStart, s.renderStart })
                if (v >= s.frameBegin && (std::isnan(next) || v < next))
                    next = v;
            begin.push_back(next - s.frameBegin);
            polish.push_back(s.syncStart - s.animating);
            mainLate.push_back(s.mainLate);
        }
        QString phases = QStringLiteral("phases: %1%2 window=%3").arg(tag, names, m_name);
        const std::pair<const char *, std::vector<double> *> columns[] = {
            { "sync", &sync }, { "render", &render }, { "swap", &swap },
            { "begin", &begin }, { "polish", &polish }, { "mainLate", &mainLate },
        };
        for (const auto &[name, values] : columns) {
            const QString text = spread(*values);
            if (!text.isEmpty())
                phases += QStringLiteral(" %1=%2").arg(QLatin1String(name), text);
        }
        qInfo().noquote() << phases;
    }

private:
    FrameLog *m_log;
    QString m_name;
    QList<QMetaObject::Connection> m_connections;
    Steps m_steps {};                            // render thread: the frame being made
    std::atomic<double> m_animating { qQNaN() }; // GUI thread: last afterAnimating
    std::atomic<double> m_mainLate { qQNaN() };
    QTimer m_gapTimer;
    bool m_platformStarted = false;
    int m_part = 0; // parts of the running episode logged so far

    // the running episode
    std::vector<double> m_times; // frame time stamps, ms
    std::vector<double> m_linkPeriods;
    std::vector<Steps> m_frameSteps;
    double m_lastShown = 0; // when `fps` was last updated during the episode
};

namespace {
QList<FrameLogTracker *> g_trackers;
}

FrameLog::FrameLog(QObject *parent) : QObject(parent)
{
    logClock();
    const QStringList args = QCoreApplication::arguments();
    m_logging = args.contains(QStringLiteral("--frame-log")) || args.contains(QStringLiteral("--debug"));
    m_main = new FrameLogTracker(this, QStringLiteral("main"));
    m_player = new FrameLogTracker(this, QStringLiteral("nowplaying"));
    g_trackers << m_main << m_player;
    connect(qApp, &QCoreApplication::aboutToQuit, this, [this] {
        m_main->split(0);
        m_player->split(0);
    });
}

FrameLog::~FrameLog()
{
    g_trackers.removeAll(m_main);
    g_trackers.removeAll(m_player);
    delete g_probe;
    g_probe = nullptr;
}

void FrameLog::note(Activity activity)
{
    g_lastNote = nowMs();
    for (FrameLogTracker *t : std::as_const(g_trackers))
        t->activities |= activity;
}

void FrameLog::mark(int activities)
{
    g_lastNote = nowMs();
    for (FrameLogTracker *t : std::as_const(g_trackers))
        t->split(activities);
}

void FrameLog::markPlayer(const QString &state, const QString &previous)
{
    if (state == QLatin1String("opening"))
        mark(previous == QLatin1String("closing") ? PlayerCancel : PlayerOpen);
    else if (state == QLatin1String("closing"))
        mark(PlayerClose);
    else
        mark(0);
}

void FrameLog::markPlayerState(const QString &state)
{
    markPlayer(state, m_lastPlayerState);
    m_lastPlayerState = state;
}

void FrameLog::navStart(const QString &what)
{
    g_nav = {};
    g_nav.what = what;
    g_nav.request = nowMs();
}

void FrameLog::navCall(const void *navigator)
{
    if (std::isnan(g_nav.request) || !std::isnan(g_nav.call))
        return;
    g_nav.navigator = navigator;
    g_nav.call = nowMs();
}

void FrameLog::navLayout(const void *navigator, double x)
{
    if (navigator != g_nav.navigator || std::isnan(g_nav.call) || !std::isnan(g_nav.moved))
        return;
    if (std::isnan(g_nav.startX))
        g_nav.startX = x; // the first layout after the call: the top page's start
    else if (std::abs(x - g_nav.startX) > 0.5)
        g_nav.moved = nowMs();
}

QQuickWindow *FrameLog::window() const { return m_main->window; }

void FrameLog::setWindow(QQuickWindow *window)
{
    if (window == m_main->window)
        return;
    m_main->setWindow(window);
    emit windowChanged();
}

QQuickWindow *FrameLog::playerWindow() const { return m_player->window; }

void FrameLog::setPlayerWindow(QQuickWindow *window)
{
    if (window == m_player->window)
        return;
    QObject::disconnect(m_playerVisible);
    m_player->setWindow(window);
    if (window)
        m_playerVisible = connect(window, &QWindow::visibleChanged, this, &FrameLog::updateAnimProbe);
    updateAnimProbe();
    emit playerWindowChanged();
}

// the animation driver probe runs while the player window is shown
void FrameLog::updateAnimProbe()
{
    const bool on = m_logging && m_player->window && m_player->window->isVisible();
    if (on && !g_probe)
        g_probe = new AnimProbe;
    if (!g_probe)
        return;
    if (on && g_probe->state() != QAbstractAnimation::Running)
        g_probe->start();
    else if (!on && g_probe->state() == QAbstractAnimation::Running)
        g_probe->stop();
}

void FrameLog::reportFps(FrameLogTracker *tracker, int fps)
{
    if (tracker == m_main && fps != m_fps) {
        m_fps = fps;
        emit fpsChanged();
    } else if (tracker == m_player && fps != m_playerFps) {
        m_playerFps = fps;
        emit playerFpsChanged();
    }
}

#ifndef Q_OS_IOS
void frameLogPlatformStart(const QString &) {}
void frameLogLogLinks(const QString &) {}
double frameLogLinkPeriodMs() { return qQNaN(); }
double frameLogLinkLatenessMs() { return qQNaN(); }
#endif
