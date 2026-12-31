#!/bin/bash
# Whisper Screens: Raspberry Pi player setup, version 1.0 (Dec 31, 2026)
# Lives at: signage/pi.sh   (top level, beside screen.html)
# Run on the Pi, in Terminal:  curl -fsSL https://whisperscreens.pages.dev/pi.sh | bash
# Safe to run again: it replaces its own pieces and leaves the pairing alone.
# There are no passwords or keys in this file.

main() {
  set -u
  ADDRESS="https://whisperscreens.pages.dev/screen.html"
  DIR="$HOME/whisper-screens"
  LAB="$HOME/.config/labwc"
  say()  { printf '\n==> %s\n' "$1"; }
  stop() { printf '\nSTOPPED: %s\nIt is safe to run this again. Send Claude a photo of this screen.\n' "$1"; exit 1; }

  [ "$(id -u)" -ne 0 ] || stop "Run this without the word sudo in front."
  command -v raspi-config >/dev/null || stop "This does not look like Raspberry Pi OS."
  [ -e /etc/lightdm/lightdm.conf ] || stop "This Pi has no desktop. It needs the regular Raspberry Pi OS (64-bit), not the Lite one."
  curl -fsSL -m 20 -o /dev/null "$ADDRESS" || stop "The Pi cannot reach Whisper Screens. Check the Wi-Fi."

  say "Step 1 of 4: Installing the web browser (this can take a few minutes)"
  sudo apt-get update </dev/null || stop "The update check did not work."
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y chromium wtype </dev/null || stop "The web browser did not install."

  say "Step 2 of 4: Sign in by itself, and never let the screen go to sleep"
  sudo raspi-config nonint do_wayland W2      || stop "Could not choose the standard desktop."
  sudo raspi-config nonint do_boot_behaviour B4 || stop "Could not turn on automatic sign-in."
  sudo raspi-config nonint do_blanking 1      || stop "Could not turn off screen sleep."

  say "Step 3 of 4: Setting up the player"
  mkdir -p "$DIR" "$LAB" "$HOME/.config/wf-panel-pi" "$HOME/Desktop"

  cat > "$DIR/player.sh" <<EOF
#!/bin/bash
# Opens Whisper Screens full screen, and opens it again if it ever closes.
ADDRESS="$ADDRESS"
EOF
  cat >> "$DIR/player.sh" <<'EOF'
DIR="$HOME/whisper-screens"
PROFILE="$HOME/.config/whisper-player"      # the pairing is remembered here
exec 9>"$DIR/.running"
flock -n 9 || exit 0                        # already playing
rm -f "$DIR/.stop"
BROWSER=$(command -v chromium || command -v chromium-browser) || exit 1

# After a power outage the Pi is often ready before the Wi-Fi is: wait up to a minute, then use the saved copy.
for _ in $(seq 1 12); do curl -fsL -m 5 -o /dev/null "$ADDRESS" && break; sleep 5; done

while [ ! -e "$DIR/.stop" ]; do
  rm -f "$PROFILE"/Singleton*               # left behind when the power is cut
  [ -f "$PROFILE/Default/Preferences" ] && sed -i 's/"exit_type":"[^"]*"/"exit_type":"Normal"/' "$PROFILE/Default/Preferences"
  ( sleep 15; wtype -M logo -k F12 -m logo ) 9>&- >/dev/null 2>&1 &   # hides the mouse arrow
  "$BROWSER" "$ADDRESS" --kiosk --user-data-dir="$PROFILE" --password-store=basic \
    --noerrdialogs --disable-infobars --no-first-run --disable-session-crashed-bubble \
    --autoplay-policy=no-user-gesture-required --start-maximized 9>&- >/dev/null 2>&1
  [ -e "$DIR/.stop" ] || sleep 5
done
EOF

  cat > "$DIR/stop.sh" <<'EOF'
#!/bin/bash
# Closes the player and shows the Pi's desktop (Ctrl + Alt + Q).
touch "$HOME/whisper-screens/.stop"
pkill -f -- "--user-data-dir=$HOME/.config/whisper-player"
EOF
  chmod +x "$DIR/player.sh" "$DIR/stop.sh"

  # Start the player whenever the desktop opens
  touch "$LAB/autostart"
  sed -i '/whisper-screens\/player.sh/d' "$LAB/autostart"
  [ -z "$(tail -c1 "$LAB/autostart")" ] || echo >> "$LAB/autostart"
  echo "$DIR/player.sh &" >> "$LAB/autostart"

  # Keys: Ctrl+Alt+Q closes the player; Windows+F12 hides the mouse arrow (the player presses that one itself)
  RC="$LAB/rc.xml"
  if [ ! -s "$RC" ]; then
    printf '<?xml version="1.0"?>\n<labwc_config>\n</labwc_config>\n' > "$RC"
  elif [ ! -e "$RC.before-whisper" ]; then
    cp "$RC" "$RC.before-whisper"
  fi
  sed -i '/<!-- whisper start -->/,/<!-- whisper end -->/d' "$RC"
  KEYS=$(mktemp)
  cat > "$KEYS" <<EOF
<!-- whisper start -->
<keyboard>
  <keybind key="C-A-q"><action name="Execute" command="$DIR/stop.sh" /></keybind>
  <keybind key="W-F12"><action name="WarpCursor" to="output" x="-1" y="-1" /><action name="HideCursor" /></keybind>
</keyboard>
<!-- whisper end -->
EOF
  python3 - "$RC" "$KEYS" <<'EOF' || stop "Could not add the keyboard shortcut."
import sys, re, xml.dom.minidom as x
p, k = sys.argv[1:3]
s, keys = open(p).read(), open(k).read()
s = re.sub(r'<(labwc_config|openbox_config)([^>]*)/>\s*$', r'<\1\2>\n</\1>\n', s)
i = max(s.rfind('</labwc_config>'), s.rfind('</openbox_config>'))
if i < 0: sys.exit(1)
s = s[:i] + keys + s[i:]
x.parseString(s)
open(p, 'w').write(s)
EOF
  rm -f "$KEYS"

  # No pop-up notices from the taskbar
  INI="$HOME/.config/wf-panel-pi/wf-panel-pi.ini"
  touch "$INI"
  sed -i '/^notify_enable=/d' "$INI"
  if grep -q '^\[panel\]' "$INI"; then sed -i '0,/^\[panel\]/s//[panel]\nnotify_enable=false/' "$INI"
  else printf '[panel]\nnotify_enable=false\n' >> "$INI"; fi

  # No "translate this page?" or "save password?" boxes
  sudo mkdir -p /etc/chromium/policies/managed
  echo '{ "TranslateEnabled": false, "PasswordManagerEnabled": false }' | sudo tee /etc/chromium/policies/managed/whisper.json >/dev/null

  # Desktop picture to start the player again
  cat > "$HOME/Desktop/whisper-screens.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=Start Whisper Screens
Exec=$DIR/player.sh
Icon=video-display
Terminal=false
EOF
  chmod +x "$HOME/Desktop/whisper-screens.desktop"

  say "Step 4 of 4: Finished"
  echo "After the restart, the pairing code should come up by itself."
  echo "To get back to the desktop later: Ctrl + Alt + Q"
  if (: </dev/tty) 2>/dev/null; then
    printf '\nPress Enter to restart the Pi now. '
    read -r _ </dev/tty
    sudo reboot
  fi
}
main "$@"
