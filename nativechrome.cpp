#include "nativechrome.h"
#include "framelog.h"

#include <QCoreApplication>
#include <QDir>
#include <QImage>
#include <QQmlEngine>
#include <QQmlError>
#include <QStandardPaths>
#include <QTimer>
#include <QTouchEvent>

#include <memory>

namespace {

// --debug: the player window's touches, to see whether UIKit's dismissal cancels them
class TouchLogger : public QObject
{
public:
    using QObject::QObject;

protected:
    bool eventFilter(QObject *watched, QEvent *event) override
    {
        switch (event->type()) {
        case QEvent::TouchBegin:
            m_moves = 0;
            log("begin", event);
            break;
        case QEvent::TouchUpdate:
            ++m_moves;
            break;
        case QEvent::TouchEnd:
            log("end", event);
            break;
        case QEvent::TouchCancel:
            qInfo("NowPlaying touch cancel after %d moves", m_moves);
            break;
        default:
            break;
        }
        return QObject::eventFilter(watched, event);
    }

private:
    void log(const char *what, QEvent *event)
    {
        const auto *touch = static_cast<QTouchEvent *>(event);
        const QPointF p = touch->points().isEmpty() ? QPointF() : touch->points().first().position();
        qInfo("NowPlaying touch %s at %.0f,%.0f after %d moves", what, p.x(), p.y(), m_moves);
    }
    int m_moves = 0;
};

} // namespace

NativeChrome::NativeChrome(QObject *parent) : QObject(parent)
{
    platformInit();
}

NativeChrome::~NativeChrome()
{
    platformDestroy();
}

void NativeChrome::setEnabled(bool enabled)
{
    if (enabled == m_enabled || (enabled && !available()))
        return;
    m_enabled = enabled;
    if (enabled) {
        // the Qt view only sits in a UIWindow once the window is shown; retry until then
        m_installTries = 0;
        const auto tryInstall = [this](auto &&self) -> void {
            if (!m_enabled || platformInstall())
                return;
            if (++m_installTries < 100)
                QTimer::singleShot(50, this, [self] { self(self); });
            else
                qWarning("NativeChrome: no UIWindow for the Qt view, giving up");
        };
        tryInstall(tryInstall);
    } else {
        platformUninstall();
        updateInsets(0, 0);
        updateSearchText(QString());
    }
    emit enabledChanged();
}

void NativeChrome::setCurrentTab(int tab)
{
    if (tab == m_currentTab)
        return;
    m_currentTab = tab;
    platformSelectTab(tab);
    emit currentTabChanged();
}

void NativeChrome::push(const QString &title)
{
    ++m_pushCalls;
    platformPush(title);
}

void NativeChrome::pop(int tab)
{
    ++m_popCalls;
    platformPop(tab);
}

void NativeChrome::setTransition(int tab, qreal top, qreal below, int routes, bool running)
{
    if (m_enabled)
        platformSetTransition(tab, top, below, routes, running);
}

QVariantMap NativeChrome::testState() const
{
    return { { "pushes", m_pushCalls }, { "pops", m_popCalls }, { "depths", platformTestDepths() },
             { "titles", platformTestTitles() } };
}

void NativeChrome::testBackTap()
{
    platformTestBackTap();
}

void NativeChrome::testSearch(const QString &text)
{
    platformTestSearch(text);
}

void NativeChrome::setNowPlaying(const QString &title, const QString &artist,
                                 const QString &cover, bool playing)
{
    platformSetNowPlaying(title, artist, cover, playing);
}

QString NativeChrome::playerState() const
{
    static const char *names[] = { "closed", "opening", "open", "closing" };
    return QString::fromLatin1(names[m_playerState]);
}

void NativeChrome::preparePlayer(QObject *app)
{
    if (!playerAvailable() || !m_enabled || !app)
        return;
    m_playerApp = app;
    platformPreparePlayer();
}

bool NativeChrome::openPlayer(QObject *app)
{
    if (!playerAvailable() || !m_enabled || !app)
        return false;
    if (m_playerState == PlayerOpening || m_playerState == PlayerShown)
        return true;
    m_playerApp = app;
    m_playerClock.start();
    return platformOpenPlayer();
}

void NativeChrome::closePlayer()
{
    if (m_playerState == PlayerClosed)
        return;
    m_playerClock.start();
    platformClosePlayer();
}

QQuickView *NativeChrome::ensurePlayerWindow(QObject *app)
{
    if (m_playerView)
        return m_playerView;
    QQmlEngine *engine = qmlEngine(app);
    if (!engine)
        return nullptr;
    QElapsedTimer t;
    t.start();
    // the same engine as the main window: singletons (NativeChrome, FrameLog, SystemMedia)
    // and the app object are shared. No focus: showing it or touching it must not take the
    // focus window from the main window (QIOSViewController bases the status bar on it, and
    // an activation raises the view in its superview).
    auto *view = new QQuickView(engine, nullptr);
    view->setObjectName(QStringLiteral("nowplaying"));
    // no title: Qt's VoiceOver bridge would read it as an element over the whole card
    view->setFlags(Qt::Window | Qt::WindowDoesNotAcceptFocus | Qt::ExpandedClientAreaHint);
    view->setProperty("_q_showWithoutActivating", true);
    view->setColor(QColor(0x1d, 0x1b, 0x18));
    view->setResizeMode(QQuickView::SizeRootObjectToView);
    view->setInitialProperties({ { QStringLiteral("app"), QVariant::fromValue(app) },
                                 { QStringLiteral("embedded"), true } });
    view->loadFromModule("NativeShell", "NowPlaying");
    if (view->status() == QQuickView::Error) {
        for (const QQmlError &e : view->errors())
            qWarning().noquote() << "NowPlaying:" << e.toString();
        delete view;
        return nullptr;
    }
    if (QCoreApplication::arguments().contains(QStringLiteral("--debug"))) {
        view->installEventFilter(new TouchLogger(view));
        const auto geometry = [view] {
            const QMargins safe = view->safeAreaMargins();
            qInfo("NowPlaying geometry %d,%d %dx%d dpr=%.2f safe=%d/%d visible=%d", view->x(), view->y(),
                  view->width(), view->height(), view->devicePixelRatio(), safe.top(), safe.bottom(),
                  view->isVisible() ? 1 : 0);
        };
        connect(view, &QWindow::widthChanged, this, geometry);
        connect(view, &QWindow::heightChanged, this, geometry);
        connect(view, &QWindow::visibleChanged, this, geometry);
        connect(view, &QWindow::safeAreaMarginsChanged, this, geometry);
    }
    view->create(); // the native view (winId) exists from here on
    m_playerView = view;
    qInfo("NowPlaying: window created in %.1f ms", t.nsecsElapsed() / 1e6);
    emit playerWindowChanged();
    return view;
}

void NativeChrome::showPlayerWindow()
{
    QQuickView *view = m_playerView;
    if (!view || view->isVisible())
        return;
    QObject::disconnect(m_firstFrame);
    QElapsedTimer *clock = &m_playerClock;
    const double sinceOpen = clock->isValid() ? clock->nsecsElapsed() / 1e6 : 0.0;
    auto shown = std::make_shared<QElapsedTimer>();
    shown->start();
    m_firstFrame = connect(view, &QQuickWindow::frameSwapped, this, [this, shown, sinceOpen] {
        QObject::disconnect(m_firstFrame);
        qInfo("NowPlaying: first frame %.1f ms after show (show at +%.1f ms)", shown->nsecsElapsed() / 1e6, sinceOpen);
    }, Qt::QueuedConnection);
    // showNormal, not show: on iOS show() maximizes (ShowIsMaximized), which sets the frame
    // to the screen; normal keeps the geometry set from the card's layout
    view->showNormal();
}

bool NativeChrome::grabPlayer(const QString &fileName)
{
    QQuickView *view = m_playerView;
    if (!view || !view->isVisible()) {
        qWarning("NowPlaying: no visible player window to grab");
        return false;
    }
    QString path = fileName;
    if (QDir::isRelativePath(path))
        path = QStandardPaths::writableLocation(QStandardPaths::DocumentsLocation) + QLatin1Char('/') + fileName;
    const QImage image = view->grabWindow();
    const bool ok = image.save(path);
    qInfo("NowPlaying: grab %dx%d px (window %dx%d, dpr %.2f) -> %s %s", image.width(), image.height(),
          view->width(), view->height(), view->devicePixelRatio(), qPrintable(path), ok ? "ok" : "FAILED");
    return ok;
}

void NativeChrome::updatePlayerState(int state)
{
    if (state == m_playerState)
        return;
    const int previous = m_playerState;
    m_playerState = state;
    static const char *names[] = { "closed", "opening", "open", "closing" };
    FrameLog::markPlayer(QString::fromLatin1(names[state]), QString::fromLatin1(names[previous]));
    qInfo("NowPlaying: state %s at +%.1f ms", names[state],
          m_playerClock.isValid() ? m_playerClock.nsecsElapsed() / 1e6 : 0.0);
    platformPlayerStateChanged(previous, state);
    if (state == PlayerClosed && m_playerView)
        m_playerView->hide(); // nothing to render while closed
    emit playerStateChanged();
}

void NativeChrome::updateTab(int tab)
{
    if (tab == m_currentTab)
        return;
    m_currentTab = tab;
    emit currentTabChanged();
    emit tabSelected(tab);
}

void NativeChrome::updateDepth(int depth)
{
    if (depth == m_depth)
        return;
    m_depth = depth;
    emit depthChanged();
}

void NativeChrome::updateSearchText(const QString &text)
{
    if (text == m_searchText)
        return;
    m_searchText = text;
    emit searchTextChanged();
}

void NativeChrome::updateInsets(qreal top, qreal bottom)
{
    if (top == m_topInset && bottom == m_bottomInset)
        return;
    m_topInset = top;
    m_bottomInset = bottom;
    emit insetsChanged();
}
