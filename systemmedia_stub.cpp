// macOS and Android: no system media controls and no player; QML keeps its state alone.
#include "systemmedia.h"

struct SystemMedia::Platform {};

SystemMedia::SystemMedia(QObject *parent) : QObject(parent) {}
SystemMedia::~SystemMedia() = default;
bool SystemMedia::available() const { return false; }
void SystemMedia::setTrack(const QString &, const QString &, const QString &, int) {}
void SystemMedia::play() {}
void SystemMedia::pause() {}
