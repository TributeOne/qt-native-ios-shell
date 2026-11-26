// macOS and Android: no native bars, QML draws its own. With --native-stub (test mode) the
// stub claims to be available and stands in for the Swift side: it keeps the depth of a
// navigation stack per tab like UINavigationController and, on testBackTap(), pops the
// current one by itself and reports backRequested, like a tap on the native back button.
#include "nativechrome.h"

#include <QCoreApplication>
#include <QVariantList>

struct NativeChrome::Platform
{
    bool stub = false;
    int depth[4] = {};
};

bool NativeChrome::available() const { return m_platform && m_platform->stub; }

void NativeChrome::platformInit()
{
    m_platform = new Platform;
    m_platform->stub = QCoreApplication::arguments().contains(QStringLiteral("--native-stub"));
}

void NativeChrome::platformDestroy()
{
    delete m_platform;
    m_platform = nullptr;
}

bool NativeChrome::platformInstall() { return m_platform->stub; }

void NativeChrome::platformUninstall()
{
    for (int &d : m_platform->depth)
        d = 0;
    updateDepth(0);
}

void NativeChrome::platformSelectTab(int tab)
{
    if (m_platform->stub && tab >= 0 && tab < 4)
        updateDepth(m_platform->depth[tab]);
}

void NativeChrome::platformPush(const QString &)
{
    if (!m_platform->stub || !m_enabled)
        return;
    updateDepth(++m_platform->depth[m_currentTab]);
}

void NativeChrome::platformPop(int tab)
{
    if (!m_platform->stub || !m_enabled)
        return;
    const int t = tab >= 0 && tab < 4 ? tab : m_currentTab;
    if (m_platform->depth[t] > 0)
        --m_platform->depth[t];
    if (t == m_currentTab)
        updateDepth(m_platform->depth[t]);
}

void NativeChrome::platformSetTransition(int, qreal, qreal, int, bool) {}

QVariantList NativeChrome::platformTestDepths() const
{
    if (!m_platform->stub)
        return {};
    return { m_platform->depth[0], m_platform->depth[1], m_platform->depth[2], m_platform->depth[3] };
}

QVariantList NativeChrome::platformTestTitles() const { return {}; }

void NativeChrome::platformTestBackTap()
{
    if (!m_platform->stub || !m_enabled || m_platform->depth[m_currentTab] == 0)
        return;
    updateDepth(--m_platform->depth[m_currentTab]);
    emit backRequested();
}

void NativeChrome::platformTestSearch(const QString &text)
{
    if (m_platform->stub && m_enabled)
        updateSearchText(text);
}

void NativeChrome::platformSetNowPlaying(const QString &, const QString &, const QString &, bool) {}

// no native card: Main.qml shows NowPlaying as an overlay in the main window
bool NativeChrome::playerAvailable() const { return false; }
void NativeChrome::platformPreparePlayer() {}
bool NativeChrome::platformOpenPlayer() { return false; }
void NativeChrome::platformClosePlayer() {}
void NativeChrome::platformPlayerStateChanged(int, int) {}

// no VoiceOver audit without the native bars
QVariantList NativeChrome::accessibilityTree() const { return {}; }
QVariantMap NativeChrome::accessibilityInfo() const { return {}; }
