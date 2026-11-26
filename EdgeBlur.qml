import QtQuick
import QtQuick.Effects

// Blurs the part of `source` under this item. The blur is strongest at the
// screen edge (top or bottom) and fades out towards the content.
// mode "mask":   one full-strength blur faded by a gradient (the CSS pen approach)
// mode "stacked": `steps` blurs of rising strength, each covering a smaller band
Item {
    id: edge

    required property Item source
    property bool atTop: true
    property string mode: "mask"
    property int steps: 4
    property real maxBlur: 48

    ShaderEffectSource {
        id: capture
        sourceItem: edge.source
        sourceRect: Qt.rect(edge.x, edge.y, edge.width, edge.height)
        width: edge.width
        height: edge.height
        visible: false
        live: true
        textureSize: Qt.size(Math.ceil(edge.width * Screen.devicePixelRatio), Math.ceil(edge.height * Screen.devicePixelRatio))
    }

    Repeater {
        model: edge.mode === "off" ? 0 : (edge.mode === "mask" ? 1 : edge.steps)

        Item {
            id: layer
            required property int index
            // strength of this layer's blur; the mask is opaque from the edge up to
            // `solid` and fades to transparent at `fade` (fractions of the height).
            // "mask" copies the CSS pen: full blur for the outer half, then a fade.
            // "stacked": the strongest layer sits at the edge and each weaker layer
            // reaches one band further, so every fade blends two blur levels.
            readonly property real strength: edge.mode === "mask" ? 1 : (index + 1) / edge.steps
            readonly property real solid: edge.mode === "mask" ? 0.5 : (edge.steps - 1 - index) / edge.steps
            readonly property real fade: edge.mode === "mask" ? 1 : (edge.steps - index) / edge.steps

            anchors.fill: parent

            Rectangle {
                id: gradientMask
                anchors.fill: parent
                visible: false
                gradient: Gradient {
                    GradientStop { position: 0; color: edge.atTop ? "#ffffffff" : "#00ffffff" }
                    GradientStop { position: edge.atTop ? layer.solid : 1 - layer.fade; color: edge.atTop ? "#ffffffff" : "#00ffffff" }
                    GradientStop { position: edge.atTop ? layer.fade : 1 - layer.solid; color: edge.atTop ? "#00ffffff" : "#ffffffff" }
                    GradientStop { position: 1; color: edge.atTop ? "#00ffffff" : "#ffffffff" }
                }
            }

            ShaderEffectSource {
                id: maskTexture
                sourceItem: gradientMask
                visible: false
            }

            MultiEffect {
                anchors.fill: parent
                source: capture
                autoPaddingEnabled: false
                blurEnabled: true
                blurMax: edge.maxBlur
                blur: layer.strength
                maskEnabled: true
                maskSource: maskTexture
                // with these values the mask maps alpha 0..1 onto smoothstep(0, 1, alpha)
                maskThresholdMin: 0.5
                maskSpreadAtMin: 1.0
            }
        }
    }
}
