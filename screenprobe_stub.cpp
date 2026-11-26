// macOS and Android: nothing to probe (see screenprobe.h)
#include "screenprobe.h"

ScreenProbe::ScreenProbe(QObject *parent) : QObject(parent) {}

bool ScreenProbe::available() const { return false; }
void ScreenProbe::traceStart(QQuickWindow *) {}
void ScreenProbe::traceEvent(const QString &) {}
QString ScreenProbe::traceSave(const QString &) { return {}; }
QVariantMap ScreenProbe::snapshot(QQuickWindow *, const QString &, qreal, qreal, qreal) { return { { "ok", false } }; }
