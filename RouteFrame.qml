import QtQuick

// Derived from Flutter (https://github.com/flutter/flutter): barrier colour and edge shadow
// of Flutter 3.41.7's CupertinoPageRoute. Copyright 2014 The Flutter Authors. All rights
// reserved. Used under the BSD 3-Clause License, see THIRD_PARTY_NOTICES.md.

// One route of a CupertinoNavigator; cupertinonavigator.cpp sets the properties every frame
// and puts the page into `slot`. From bottom to top: the route's modal barrier over the
// pages below (Color(0x18000000) with Curves.ease; it takes touches while the route is
// pushed or shown), then the page, moved by the transition, with an opaque background and
// the edge shadow outside its left edge.
Item {
    id: frame

    property real pageX: 0
    property real shadowAlpha: 0
    property real barrierAlpha: 0
    property bool barrierAbsorbs: false
    property color pageColor: "black"
    readonly property Item slot: slot

    width: parent ? parent.width : 0
    height: parent ? parent.height : 0

    Rectangle {
        objectName: "barrier"
        anchors.fill: parent
        visible: frame.barrierAlpha > 0
        color: Qt.rgba(0, 0, 0, frame.barrierAlpha)
    }

    // ModalBarrier: nothing below gets the touch
    MouseArea {
        anchors.fill: parent
        enabled: frame.barrierAbsorbs
    }

    Item {
        id: slot
        x: frame.pageX
        width: frame.width
        height: frame.height

        // _CupertinoEdgeShadowDecoration: 0x04000000 at the page edge to transparent, over
        // 5 % of the width, outside the page (Flutter paints it in 1 lp bands)
        Rectangle {
            x: -width
            width: 0.05 * frame.width
            height: parent.height
            visible: frame.shadowAlpha > 0
            gradient: Gradient {
                orientation: Gradient.Horizontal
                GradientStop { position: 0; color: "transparent" }
                GradientStop { objectName: "shadowStop"; position: 1; color: Qt.rgba(0, 0, 0, frame.shadowAlpha) }
            }
        }

        Rectangle {
            anchors.fill: parent
            color: frame.pageColor
        }
    }
}
