#!/bin/sh
# macOS doesn't let a script read another app's privacy permissions, so this opens the panes
# Glidepath needs and says what to switch on. Glidepath's own Settings window shows live ticks.
echo "Glidepath needs, for /Applications/Glidepath.app:"
echo "  • Screen & System Audio Recording — to see the screen"
echo "  • Accessibility — to click and type"
echo "  • Microphone — to hear you"
echo "  • Speech Recognition — only for the Agent mode's on-device dictation"
open "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
sleep 1
open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
