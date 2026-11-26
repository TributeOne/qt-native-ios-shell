// iOS: lock screen, Control Center and audio session from ios/SystemMedia.swift, bridged
// to the SystemMedia QObject. Compiled with ARC (see CMakeLists.txt). All callbacks arrive
// on the main thread, which is also Qt's GUI thread.
#include "systemmedia.h"

#include <QCoreApplication>
#include <QDebug>
#include <QImage>
#include <QPointer>

#import <UIKit/UIKit.h>
#import "NativeShell-Swift.h"

struct SystemMedia::Platform
{
    SystemMediaController *controller = nil;
};

namespace {

UIImage *loadCover(const QString &path)
{
    QImage image(path);
    if (image.isNull())
        return nil;
    CGImageRef cg = image.toCGImage();
    if (!cg)
        return nil;
    UIImage *ui = [UIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    return ui;
}

} // namespace

SystemMedia::SystemMedia(QObject *parent) : QObject(parent), m_platform(new Platform)
{
    SystemMediaController *c = [[SystemMediaController alloc] init];
    QPointer<SystemMedia> self(this);
    c.onPlay = ^{ if (self) emit self->playRequested(); };
    c.onPause = ^{ if (self) emit self->pauseRequested(); };
    c.onNext = ^{ if (self) emit self->nextRequested(); };
    c.onEnded = ^{ if (self) emit self->ended(); };
    c.onLog = ^(NSString *message) { qInfo().noquote() << "SystemMedia:" << QString::fromNSString(message); };
    const QStringList args = QCoreApplication::arguments();
    c.logNowPlaying = args.contains(QStringLiteral("--debug")) || args.contains(QStringLiteral("--frame-log"));
    [c start];
    m_platform->controller = c;
}

SystemMedia::~SystemMedia()
{
    SystemMediaController *c = m_platform->controller;
    c.onPlay = nil;
    c.onPause = nil;
    c.onNext = nil;
    c.onEnded = nil;
    c.onLog = nil;
    delete m_platform;
}

bool SystemMedia::available() const { return true; }

void SystemMedia::setTrack(const QString &title, const QString &artist, const QString &cover,
                           int audioIndex)
{
    // the cover is decoded on the controller's queue (QImage is reentrant, the resources
    // are read-only), not on the main thread
    const QString path = cover;
    [m_platform->controller setTrackWithTitle:title.toNSString()
                                       artist:artist.toNSString()
                                        cover:^UIImage * { return loadCover(path); }
                                   audioIndex:audioIndex];
}

void SystemMedia::play() { [m_platform->controller play]; }
void SystemMedia::pause() { [m_platform->controller pause]; }
