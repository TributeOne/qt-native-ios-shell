#pragma once

#include <QElapsedTimer>
#include <QList>
#include <QObject>
#include <QPointer>
#include <QQuickWindow>
#include <QString>
#include <QTimer>
#include <QtQml/qqmlregistration.h>
#include <atomic>
#include <vector>

class FrameLogTracker;

// Frame interval measurement per episode: a run of presented frames without a gap of more
// than 50 ms. The app renders nothing while idle, so a frames-per-second window mixes a
// 500 ms push with idle time; an episode measures only the frames that ran.
//
// Each measured window has its own episodes: `window` (the main window, "main") and
// `playerWindow` (the full player's second Qt window on iOS, "nowplaying"; see
// NativeChrome). Activities (note()) go to every window's running episode. A player state
// change (mark()) ends every window's running episode at that point, so the open and close
// transitions are episodes of their own.
//
// Source: QQuickWindow::frameSwapped, connected directly, so on the threaded render loop
// the time stamp is taken on the render thread right after the frame was handed to the
// swap chain (Metal: the command buffer with presentDrawable committed). That is the last
// point Qt sees of a frame, the closest to what reaches the screen; afterRendering comes
// before the swap, and FrameClock ticks only while a fling or a transition subscribes (not
// for drags, autoscroll or the edge blur), and at the animation step, not at presentation.
//
// At the end of each episode (with --frame-log or --debug) one line:
//   frames: [tag] <activities> n=.. dur=..ms fps=.. median=..ms p95=..ms max=..ms
//           slow(>12ms)=.. chrome=native|qml window=main|nowplaying [link=..ms] [anim=..]
// fps = (n - 1) / dur (n frames, n - 1 intervals); activities are what ran during it
// (note()), joined with "+". link (iOS): median period of the CADisplayLink that fired last,
// read at each frame, i.e. the rate iOS granted Qt's display link at that moment. anim
// (while the player window is shown): median/p95/max ms between two steps of Qt Quick's
// animation driver; vsync-driven it matches the frames (8.33 at 120 Hz), with a system
// timer (Qt does that as soon as two windows are exposed) it runs on its own period.
// Episodes with push, pop, backswipe or settle are tagged "[route]", with a player open,
// close or cancel "[player]".
// A second line per episode gives the phases of its frames (median/p95/max in ms):
//   phases: [tag] <activities> sync=.. render=.. swap=.. begin=.. polish=.. [mainLate=..]
// sync: beforeSynchronizing to afterSynchronizing (the GUI thread waits meanwhile); render:
// beforeRendering to afterRendering (recording and submitting the frame); swap:
// afterRendering to frameSwapped (endFrame: commit and present); begin: beforeFrameBegin to
// the frame's next step (beginFrame, on Metal mostly waiting for a free drawable, i.e. for
// the GPU and the compositor); polish: afterAnimating (GUI thread) to beforeSynchronizing
// (polish and the hand-over to the render thread). mainLate (iOS): how long after the
// display link's vsync time stamp the GUI (= main) thread got to advance Qt's animations,
// i.e. main thread time spent elsewhere first (UIKit, Core Animation commits, Qt events).
// An episode longer than 2 s (autoscroll) is logged in parts, each line with part=<k>, the
// last one with part=<k> (end); the app is usually ended by a signal, which logs nothing.
// `fps` (`playerFps`) is the same value for the window's last episode, or for the running
// one (updated every 250 ms). Episodes of fewer than 3 frames are ignored (the pill's own
// update after an episode renders one frame).
class FrameLog : public QObject
{
    Q_OBJECT
    QML_ELEMENT
    QML_SINGLETON
    Q_PROPERTY(QQuickWindow *window READ window WRITE setWindow NOTIFY windowChanged)
    Q_PROPERTY(QQuickWindow *playerWindow READ playerWindow WRITE setPlayerWindow NOTIFY playerWindowChanged)
    Q_PROPERTY(QString chrome MEMBER m_chrome NOTIFY chromeChanged)
    Q_PROPERTY(bool autoscroll MEMBER m_autoscroll NOTIFY autoscrollChanged)
    Q_PROPERTY(int fps READ fps NOTIFY fpsChanged)
    Q_PROPERTY(int playerFps READ playerFps NOTIFY playerFpsChanged)

public:
    enum Activity {
        Drag = 1 << 0,
        Fling = 1 << 1,
        Push = 1 << 2,
        Pop = 1 << 3,
        BackSwipe = 1 << 4,
        Settle = 1 << 5,
        Autoscroll = 1 << 6,
        PlayerOpen = 1 << 7,   // the full player's open transition
        PlayerClose = 1 << 8,  // its close transition (also an interactive dismissal)
        PlayerCancel = 1 << 9, // a dismissal given up: the card goes back up
    };

    explicit FrameLog(QObject *parent = nullptr);
    ~FrameLog() override;

    // what is running now; called by FlutterScroller and CupertinoNavigator per step
    static void note(Activity activity);
    // ends every window's running episode now; the next ones start with `activities`
    static void mark(int activities);
    // player state "opening", "open", "closing", "closed" (after "closing": "opening" is a
    // cancel) as a mark(); for the QML overlay (NativeChrome calls it for the native card)
    Q_INVOKABLE void markPlayerState(const QString &state);
    static void markPlayer(const QString &state, const QString &previous);
    // Time from a page change request to its first moving frame, which the episodes leave
    // out (an episode starts with its first frame): QML calls navStart where the request
    // begins (openSong: before the song change), the navigator navCall when it pushes or pops
    // and navLayout each time it writes its top page's x. The main window's first frame
    // synced after that x moved logs (with --frame-log) one line:
    //   nav: <what> request->call=..ms call->moved=..ms moved->swapped=..ms total=..ms
    // request->call: main thread work before the push (the song change); call->moved: until
    // the route's ticker moved the page (creating the page, then the ticker starts in the
    // frame after the call and moves it in the one after that); moved->swapped: that
    // frame's sync, render and swap.
    Q_INVOKABLE void navStart(const QString &what);
    static void navCall(const void *navigator);
    static void navLayout(const void *navigator, double x);

    QQuickWindow *window() const;
    void setWindow(QQuickWindow *window);
    QQuickWindow *playerWindow() const;
    void setPlayerWindow(QQuickWindow *window);
    int fps() const { return m_fps; }
    int playerFps() const { return m_playerFps; }

    // for the trackers
    bool logging() const { return m_logging; }
    QString chrome() const { return m_chrome; }
    bool autoscrollOn() const { return m_autoscroll; }
    void reportFps(FrameLogTracker *tracker, int fps);

signals:
    void windowChanged();
    void playerWindowChanged();
    void chromeChanged();
    void autoscrollChanged();
    void fpsChanged();
    void playerFpsChanged();

private:
    void updateAnimProbe();

    FrameLogTracker *m_main = nullptr;
    FrameLogTracker *m_player = nullptr;
    QString m_chrome;
    bool m_autoscroll = false;
    bool m_logging = false;
    int m_fps = 0;
    int m_playerFps = 0;
    QString m_lastPlayerState = QStringLiteral("closed");
    QMetaObject::Connection m_playerVisible;
};

// platform part (framelog_ios.mm; no-ops elsewhere in framelog.cpp)
// at a window's first frame: thermal state, Low Power Mode, the screen's maximum frame
// rate (first window only) and the display links' preferredFrameRateRange; then thermal and
// power state changes
void frameLogPlatformStart(const QString &window);
// the display links and their ranges again, e.g. after the player opened
void frameLogLogLinks(const QString &reason);
// period (ms) of the CADisplayLink that fired last, NaN where there is none
double frameLogLinkPeriodMs();
// on the GUI thread: ms since that link's vsync time stamp, NaN where there is none
double frameLogLinkLatenessMs();
