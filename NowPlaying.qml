import QtQuick
import QtQuick.Controls.Basic
import NativeShell

// Full player content (placeholder for the risk test, after Apple Music on iOS 26): handle,
// cover, title and artist, progress, back/play/next, volume, plus a short queue list.
// With native bars on iOS 26 it is the root of a second Qt window (QQuickView, created by
// NativeChrome in the main window's engine) inside a native card; elsewhere Main.qml shows it
// as an overlay. Either way `app` is the main Window: song and playing live there, so the
// play button here and the one in the player bar change the same state.
// Test parts: the bars at the top right animate while the player is shown (continuous
// frames, so the frame log can measure this window during the card's transitions) next to
// this window's fps; the queue list scrolls with FlutterScroller (dismissal vs. scrolling).
Item {
    id: root
    property var app
    property bool embedded: false // in its own window (native card)
    readonly property bool active: embedded ? NativeChrome.playerOpen : (app ? app.overlayOpen : false)
    readonly property int fps: embedded ? FrameLog.playerFps : FrameLog.fps
    readonly property int song: app ? app.song : 0
    readonly property bool debug: Qt.application.arguments.includes("--debug")
    // safe area of the window, not of this item (the overlay slides)
    readonly property Item windowContent: Window.contentItem
    readonly property real safeTop: windowContent ? windowContent.SafeArea.margins.top : 0
    readonly property real safeBottom: windowContent ? windowContent.SafeArea.margins.bottom : 0

    function close() { if (app) app.closePlayer() }

    // areas whose drags belong to Qt, in window coordinates: the native dismissal does not
    // start there (NativeChrome passes them to the zoom transition, --player-gate)
    function noDismissRects() {
        return [progress, volume, queue].map((item) => item.mapToItem(null, 0, 0, item.width, item.height))
    }

    // background tinted with the cover's colors: the cover scaled from 4x4 pixels
    Image {
        anchors.fill: parent
        source: root.app ? root.app.coverName(root.song) : ""
        sourceSize: Qt.size(4, 4)
        asynchronous: true // a song change must not decode on the main thread (push stall)
        smooth: true
    }
    Rectangle {
        anchors.fill: parent
        gradient: Gradient {
            GradientStop { position: 0; color: "#66000000" }
            GradientStop { position: 1; color: "#b0000000" }
        }
    }

    // handle; in the native card UIKit's dismissal gesture moves the card, a tap closes
    Item {
        id: handle
        anchors.horizontalCenter: parent.horizontalCenter
        y: root.safeTop
        width: 120
        height: 28
        Rectangle {
            anchors.centerIn: parent
            width: 40
            height: 5
            radius: 2.5
            color: "#70ffffff"
        }
        TapHandler { onTapped: root.close() }
        Accessible.role: Accessible.Button
        Accessible.name: "Close"
        Accessible.onPressAction: root.close()
    }

    // test: animation and this window's frame rate
    Row {
        anchors.right: parent.right
        anchors.rightMargin: 20
        y: root.safeTop + 4
        height: 20
        spacing: 3
        Repeater {
            model: 5
            Rectangle {
                required property int index
                anchors.bottom: parent.bottom
                width: 3
                radius: 1.5
                color: "#ff5a78"
                height: 4
                SequentialAnimation on height {
                    running: root.active
                    loops: Animation.Infinite
                    NumberAnimation { to: 20; duration: 230 + 70 * index; easing.type: Easing.InOutSine }
                    NumberAnimation { to: 4; duration: 260 + 50 * index; easing.type: Easing.InOutSine }
                }
            }
        }
        Text {
            anchors.verticalCenter: parent.verticalCenter
            visible: !(root.app && root.app.demo)
            leftPadding: 6
            text: root.fps + " fps"
            color: "#c0ffffff"
            font.pixelSize: 12
            font.weight: Font.DemiBold
        }
    }

    Column {
        id: main
        x: 32
        y: root.safeTop + 34
        width: root.width - 64
        spacing: 0

        Image {
            width: Math.min(parent.width, 360)
            height: width
            anchors.horizontalCenter: parent.horizontalCenter
            source: root.app ? root.app.coverName(root.song) : ""
            sourceSize: Qt.size(1024, 1024)
            asynchronous: true // a song change must not decode on the main thread (push stall)
        }
        Item { width: 1; height: 24 }
        Item {
            width: parent.width
            height: 48
            Column {
                anchors.verticalCenter: parent.verticalCenter
                Text { text: root.app ? root.app.songTitle(root.song) : ""; color: "white"; font.pixelSize: 20; font.weight: Font.DemiBold; Accessible.name: text }
                Text { text: root.app ? root.app.songArtist(root.song) : ""; color: "#b8ffffff"; font.pixelSize: 18; Accessible.name: text }
            }
            Text { anchors { right: parent.right; rightMargin: 40; verticalCenter: parent.verticalCenter } text: "☆"; color: "white"; font.pixelSize: 22 }
            Text { anchors { right: parent.right; verticalCenter: parent.verticalCenter } text: "•••"; color: "white"; font.pixelSize: 16 }
        }
        Item { width: 1; height: 10 }
        // look only for now; 0 to 100 so VoiceOver reads a percentage, not a fraction
        ThinSlider { id: progress; width: parent.width; to: 100; value: 4; Accessible.name: "Position" }
        Item {
            width: parent.width
            height: 16
            Text { text: "0:04"; color: "#90ffffff"; font.pixelSize: 11 }
            Text { anchors.right: parent.right; text: "-2:14"; color: "#90ffffff"; font.pixelSize: 11 }
        }
        Row {
            anchors.horizontalCenter: parent.horizontalCenter
            height: 76
            spacing: 44
            Glyph { text: "◀◀"; name: "Previous"; size: 26; onTapped: if (root.app) root.app.song = (root.app.song + root.app.songCount - 1) % root.app.songCount }
            Glyph { text: root.app && root.app.playing ? "❚❚" : "▶"; name: root.app && root.app.playing ? "Pause" : "Play"; size: 40; onTapped: if (root.app) root.app.playing = !root.app.playing }
            Glyph { text: "▶▶"; name: "Next"; size: 26; onTapped: if (root.app) root.app.song = (root.app.song + 1) % root.app.songCount }
        }
        Row {
            width: parent.width
            spacing: 8
            Text { anchors.verticalCenter: parent.verticalCenter; text: "−"; color: "#b0ffffff"; font.pixelSize: 16 }
            ThinSlider { id: volume; width: parent.width - 48; to: 100; value: 65; Accessible.name: "Volume" }
            Text { anchors.verticalCenter: parent.verticalCenter; text: "+"; color: "#b0ffffff"; font.pixelSize: 16 }
        }
    }

    // queue: scrolls with Flutter's physics like the song lists
    ListView {
        id: queue
        readonly property FlutterScroller scroller: FlutterScroller { target: queue }
        anchors { top: main.bottom; topMargin: 12; left: parent.left; right: parent.right; bottom: parent.bottom; bottomMargin: root.safeBottom }
        clip: true
        interactive: false
        currentIndex: -1 // no current item kept alive out of view (VoiceOver would read it)
        model: 12
        delegate: Item {
            required property int index
            width: ListView.view.width
            height: 48
            Accessible.role: Accessible.StaticText
            Accessible.name: root.app ? "Next: " + root.app.songTitle(root.song + index + 1) + ", " + root.app.songArtist(root.song + index + 1) : ""
            Image {
                x: 32
                anchors.verticalCenter: parent.verticalCenter
                width: 36
                height: 36
                source: root.app ? root.app.coverName(root.song + index + 1) : ""
                sourceSize: Qt.size(72, 72)
                asynchronous: true // a song change must not decode on the main thread (push stall)
            }
            Text {
                x: 80
                anchors.verticalCenter: parent.verticalCenter
                text: root.app ? "Next: " + root.app.songTitle(root.song + index + 1) + "  ·  " + root.app.songArtist(root.song + index + 1) : ""
                color: "#e0ffffff"
                font.pixelSize: 15
            }
        }
    }

    onActiveChanged: if (debug) console.log("nowplaying active", active, "embedded", embedded, width, height, "safe", safeTop, safeBottom)

    // a button drawn as a glyph; `name` is what VoiceOver reads
    component Glyph: Text {
        property int size: 26
        property string name
        signal tapped()
        Accessible.role: Accessible.Button
        Accessible.name: name
        Accessible.onPressAction: tapped()
        width: 56
        height: 56
        horizontalAlignment: Text.AlignHCenter
        verticalAlignment: Text.AlignVCenter
        color: "white"
        font.pixelSize: size
        TapHandler { onTapped: parent.tapped() }
    }

    component ThinSlider: Slider {
        id: slider
        height: 28
        background: Rectangle {
            x: slider.leftPadding
            y: slider.topPadding + slider.availableHeight / 2 - height / 2
            width: slider.availableWidth
            height: slider.pressed ? 10 : 6
            radius: height / 2
            color: "#40ffffff"
            Rectangle {
                width: slider.visualPosition * parent.width
                height: parent.height
                radius: parent.radius
                color: "#d8ffffff"
            }
        }
        handle: Rectangle {
            x: slider.leftPadding + slider.visualPosition * (slider.availableWidth - width)
            y: slider.topPadding + slider.availableHeight / 2 - height / 2
            width: 12
            height: 12
            radius: 6
            color: "white"
            opacity: slider.pressed ? 1 : 0
        }
    }
}
