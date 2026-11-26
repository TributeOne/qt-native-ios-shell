#pragma once

#include <QElapsedTimer>
#include <QObject>
#include <QPointer>
#include <QQuickView>
#include <QString>
#include <QVariantMap>
#include <QtQml/qqmlregistration.h>

// Native bars (Swift/UIKit, iOS 26+) over the Qt window: a tab bar with a search tab,
// a player bar above it and a navigation bar with a back button. QML owns the state
// (tab, page stack, song) and mirrors it here; the bars report taps back as signals.
// On other platforms and older iOS `available` is false and QML draws its own bars, except
// with --native-stub (test mode): then a stub without UI counts the calls and keeps a model
// of the native navigation stacks (nativechrome_stub.cpp).
class NativeChrome : public QObject
{
    Q_OBJECT
    QML_ELEMENT
    QML_SINGLETON
    Q_PROPERTY(bool available READ available CONSTANT)
    Q_PROPERTY(bool enabled READ enabled WRITE setEnabled NOTIFY enabledChanged)
    Q_PROPERTY(int currentTab READ currentTab WRITE setCurrentTab NOTIFY currentTabChanged)
    Q_PROPERTY(int depth READ depth NOTIFY depthChanged)
    // distance of the content from the window edges, in points: status bar plus
    // navigation bar at the top, player bar plus tab bar plus home indicator at the bottom
    Q_PROPERTY(qreal topInset READ topInset NOTIFY insetsChanged)
    Q_PROPERTY(qreal bottomInset READ bottomInset NOTIFY insetsChanged)
    // the text of the native search tab's field (UISearchTab, iOS 26+), live; "" when the
    // search ends. Stays "" elsewhere (Main.qml has its own field then).
    Q_PROPERTY(QString searchText READ searchText NOTIFY searchTextChanged)
    // Full player (iOS 26+ with native bars): a native card presented from the player bar
    // whose content is a second Qt window (QQuickView with NowPlaying.qml in the same QML
    // engine). playerState: "closed", "opening", "open", "closing" (an interactive
    // dismissal starts with "closing" and, if given up, goes back through "opening").
    // Elsewhere playerAvailable is false and Main.qml shows NowPlaying as an overlay.
    Q_PROPERTY(bool playerAvailable READ playerAvailable CONSTANT)
    Q_PROPERTY(bool playerOpen READ playerOpen NOTIFY playerStateChanged)
    Q_PROPERTY(QString playerState READ playerState NOTIFY playerStateChanged)
    Q_PROPERTY(QQuickWindow *playerWindow READ playerWindow NOTIFY playerWindowChanged)

public:
    explicit NativeChrome(QObject *parent = nullptr);
    ~NativeChrome() override;

    bool available() const;
    bool enabled() const { return m_enabled; }
    void setEnabled(bool enabled);
    int currentTab() const { return m_currentTab; }
    void setCurrentTab(int tab);
    int depth() const { return m_depth; }
    qreal topInset() const { return m_topInset; }
    qreal bottomInset() const { return m_bottomInset; }
    QString searchText() const { return m_searchText; }
    bool playerAvailable() const;
    bool playerOpen() const { return m_playerState != PlayerClosed; }
    QString playerState() const;
    QQuickWindow *playerWindow() const { return m_playerView; }

    // push onto the navigation stack of the current tab; pop that of `tab` (-1: the current
    // one), animated if it is shown. A pop from here is not reported back as backRequested.
    Q_INVOKABLE void push(const QString &title);
    Q_INVOKABLE void pop(int tab = -1);
    // where the top page (incl. a popping one) and the page below it of `tab`'s stack are,
    // as fractions of the width, its number of routes and whether a transition or back
    // swipe runs (CupertinoNavigator::transitionChanged). With --native-nav=items and
    // --nav-anim=driven (default) the native bar moves its titles and back button with it.
    Q_INVOKABLE void setTransition(int tab, qreal top, qreal below, int routes, bool running);
    // test mode: {pushes, pops} calls so far, `depths` of the stub's stacks per tab (empty
    // elsewhere), `titles` of the native navigation bars' items per tab (iOS only, root
    // first); testBackTap acts like a tap on the native back button (stub and iOS)
    Q_INVOKABLE QVariantMap testState() const;
    Q_INVOKABLE void testBackTap();
    // --search=<text>, --demo: activates the native search field with this text, "" ends
    // the search like its Cancel button (iOS 26+; the stub takes the text as is)
    Q_INVOKABLE void testSearch(const QString &text);
    // cover: a path in the Qt resources, e.g. ":/qt/qml/NativeShell/covers/cover00.png"
    Q_INVOKABLE void setNowPlaying(const QString &title, const QString &artist,
                                   const QString &cover, bool playing);
    // app: the main Window (its engine runs the player window, NowPlaying.qml gets it as
    // `app`). preparePlayer creates the window ahead of time (--player-create, see
    // nativechrome_ios.mm); openPlayer returns false if there is no native card (then QML
    // shows its overlay).
    Q_INVOKABLE void preparePlayer(QObject *app);
    Q_INVOKABLE bool openPlayer(QObject *app);
    Q_INVOKABLE void closePlayer();
    // grabs the player window into an image file (relative: in the app's Documents)
    Q_INVOKABLE bool grabPlayer(const QString &fileName);
    // VoiceOver audit (--a11y-audit; iOS 26+, ios/Accessibility.swift; empty elsewhere): the
    // key window's accessibility elements in VoiceOver's order, one map each (label, value,
    // traits, frame x/y/w/h, owner Qt|UIKit, group nav|qt|player|tab|qtPlayer|card|other);
    // whether UIKit's own accessibility is loaded (uikitDefaults) and VoiceOver runs
    Q_INVOKABLE QVariantList accessibilityTree() const;
    Q_INVOKABLE QVariantMap accessibilityInfo() const;

signals:
    void enabledChanged();
    void currentTabChanged();
    void depthChanged();
    void insetsChanged();
    void searchTextChanged();
    void tabSelected(int tab);
    void backRequested();
    void playPauseRequested();
    void nextRequested();
    void miniPlayerTapped();
    void playerStateChanged();
    void playerWindowChanged();

private:
    // called by the platform code
    void updateTab(int tab);
    void updateDepth(int depth);
    void updateInsets(qreal top, qreal bottom);
    void updateSearchText(const QString &text);
    enum PlayerState { PlayerClosed, PlayerOpening, PlayerShown, PlayerClosing };
    void updatePlayerState(int state);
    // the player window, created on first use (generic Qt, nativechrome.cpp)
    QQuickView *ensurePlayerWindow(QObject *app);
    void showPlayerWindow(); // shows it and logs the time to its first frame

    // implemented per platform (nativechrome_ios.mm, nativechrome_stub.cpp)
    struct Platform;
    Platform *m_platform = nullptr;
    void platformInit();
#ifdef __OBJC__
    id platformController(); // iOS only: the Swift controller, created on first use
#endif
    void platformDestroy();
    bool platformInstall();
    void platformUninstall();
    void platformSelectTab(int tab);
    void platformPush(const QString &title);
    void platformPop(int tab);
    void platformSetTransition(int tab, qreal top, qreal below, int routes, bool running);
    QVariantList platformTestDepths() const;
    QVariantList platformTestTitles() const;
    void platformTestBackTap();
    void platformTestSearch(const QString &text);
    void platformSetNowPlaying(const QString &title, const QString &artist,
                               const QString &cover, bool playing);
    void platformPreparePlayer();
    bool platformOpenPlayer();
    void platformClosePlayer();
    void platformPlayerStateChanged(int previous, int state);

    bool m_enabled = false;
    int m_currentTab = 0;
    int m_depth = 0;
    int m_installTries = 0;
    int m_pushCalls = 0;
    int m_popCalls = 0;
    qreal m_topInset = 0;
    qreal m_bottomInset = 0;
    QString m_searchText;
    int m_playerState = PlayerClosed;
    QPointer<QQuickView> m_playerView;
    QPointer<QObject> m_playerApp;
    QElapsedTimer m_playerClock; // since openPlayer / show, for the log
    QMetaObject::Connection m_firstFrame;
};
