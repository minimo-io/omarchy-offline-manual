import QtQuick
import qs.Commons
import qs.Commons as Commons
import qs.Ui

// Offline Manual bar widget.
// Left click opens the latest downloaded manual (see bin/manual-launch);
// right click opens a small card with Open / Update actions. All strings are
// this plugin's own catalog, with English as the fallback.
BarWidget {
  id: root
  moduleName: "io.github.minimo-io.offline-manual"

  property bool popupOpen: false

  function close() { popupOpen = false }

  function shellQuote(value) {
    return "'" + String(value).replace(/'/g, "'\\''") + "'"
  }

  function scriptCommand(file) {
    var path = Qt.resolvedUrl("bin/" + file).toString()
    if (path.indexOf("file://") === 0) path = path.substring(7)
    try { path = decodeURIComponent(path) } catch (e) {}
    return shellQuote(path)
  }

  function runScript(file) {
    if (root.bar) root.bar.run(scriptCommand(file))
  }

  Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: "\u{F00BD}"
    tooltipText: strings.t("tooltip")
    onPressed: function(mouseButton) {
      if (mouseButton === Qt.RightButton) {
        root.popupOpen = !root.popupOpen
      } else {
        root.popupOpen = false
        root.runScript("manual-launch")
      }
    }
  }

  PopupCard {
    id: popup
    anchorItem: button
    bar: root.bar
    owner: root
    open: root.popupOpen
    contentWidth: popup.fittedContentWidth(Style.space(300))
    contentHeight: popup.fittedContentHeight(column.implicitHeight)

    Column {
      id: column
      width: parent.width
      spacing: Style.space(10)

      Text {
        width: parent.width
        textFormat: Text.PlainText
        text: strings.t("title")
        color: Commons.Color.popups.text
        font.family: Style.font.family
        font.pixelSize: Style.font.subtitle
        font.bold: true
      }

      Text {
        width: parent.width
        wrapMode: Text.WordWrap
        textFormat: Text.PlainText
        text: strings.t("body")
        color: Commons.Color.popups.text
        font.family: Style.font.family
        font.pixelSize: Style.font.body
      }

      Button {
        width: parent.width
        text: strings.t("open")
        iconText: "\u{F00BD}"
        fontFamily: root.bar ? root.bar.fontFamily : ""
        onClicked: {
          root.popupOpen = false
          root.runScript("manual-launch")
        }
      }

      Button {
        width: parent.width
        text: strings.t("update")
        iconText: "\u{F0450}"
        fontFamily: root.bar ? root.bar.fontFamily : ""
        onClicked: {
          root.popupOpen = false
          root.runScript("manual-update")
        }
      }

      Text {
        width: parent.width
        wrapMode: Text.WordWrap
        textFormat: Text.PlainText
        text: strings.t("hint")
        color: Commons.Color.popups.text
        font.family: Style.font.family
        font.pixelSize: Style.font.bodySmall
      }
    }
  }
}
