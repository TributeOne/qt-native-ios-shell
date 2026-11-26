#pragma once

#include <QObject>
#include <QQuickWindow>
#include <QString>
#include <QVariantMap>
#include <QtQml/qqmlregistration.h>

// Measurements of what reaches the screen, for the questions of docs/findings.md that
// the frame log cannot answer (docs/measurement.md, Screen probe).
// iOS only (screenprobe_ios.mm); elsewhere screenprobe_stub.cpp does nothing.
//
// --chrome-trace: from traceStart(window) on, two time lines on CACurrentMediaTime's clock.
// Qt: every frame of the main window on the render thread, with the time its drawable was
// presented on the display (MTLDrawable presentedTime, via a swizzle of -[CAMetalLayer
// nextDrawable] that is only installed with the switch) and the x of the top page of the
// shown CupertinoNavigator as synced into that frame. Native: every display frame
// (UIUpdateLink, after UIKit's commit, with the frame's expected presentation time) the
// presentation geometry and opacity of the navigation bar's labels and
// buttons and the frames of the three bars, and once each the Core Animation animations
// found on the navigation bar's layers. Plus events from QML (traceEvent). traceSave writes
// four CSV files into the app's Documents (<prefix>-qt.csv, -native.csv, -anim.csv,
// -events.csv); tools/chrome_trace.py reads them.
//
// --black-check: snapshot() draws the window as shown (drawViewHierarchy without screen
// updates: a render server snapshot that includes Qt's Metal layer and the UIKit bars) and
// counts black pixels; see Main.qml.
class ScreenProbe : public QObject
{
    Q_OBJECT
    QML_ELEMENT
    QML_SINGLETON
    Q_PROPERTY(bool available READ available CONSTANT)

public:
    explicit ScreenProbe(QObject *parent = nullptr);

    bool available() const;

    Q_INVOKABLE void traceStart(QQuickWindow *window);
    Q_INVOKABLE void traceEvent(const QString &event);
    // returns the Documents directory written to, empty if nothing was recorded
    Q_INVOKABLE QString traceSave(const QString &prefix);

    // {ok, black, blackTop, blackMiddle, blackBottom, mean}: fractions of pixels with no
    // channel above 4 (of 255) in the whole window and in three bands (top and bottom: the
    // edge blur's height over the bars; middle: Qt content only), and the mean luma. With
    // `file`, a PNG at `scale` pixels per point goes into Documents.
    Q_INVOKABLE QVariantMap snapshot(QQuickWindow *window, const QString &file, qreal topBand, qreal bottomBand,
                                     qreal scale = 0.25);
};
