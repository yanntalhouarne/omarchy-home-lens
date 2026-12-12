import QtQuick

// Safe plain-text wrapper to prevent HTML/rich-text injection from Home Assistant entity names or states.
Text {
  textFormat: Text.PlainText
}
