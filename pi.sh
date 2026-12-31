#!/bin/bash
# Whisper Screens: Raspberry Pi player setup, version 1.2 (Dec 31, 2026)
# 1.2: the dashboard controls the TV hours, turning the TV off and on, and restarting the Pi. The player part updates itself.
# Lives at: signage/pi.sh   (top level, beside screen.html)
# Run on the Pi, in Terminal:  curl -L https://whisperscreens.pages.dev/pi.sh | bash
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
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y chromium wtype wlopm zenity v4l-utils </dev/null || stop "The web browser did not install."

  say "Step 2 of 4: Sign in by itself, and never let the screen go to sleep"
  sudo raspi-config nonint do_wayland W2      || stop "Could not choose the standard desktop."
  sudo raspi-config nonint do_boot_behaviour B4 || stop "Could not turn on automatic sign-in."
  sudo raspi-config nonint do_blanking 1      || stop "Could not turn off screen sleep."

  say "Step 3 of 4: Setting up the player"
  mkdir -p "$DIR" "$LAB" "$HOME/.config/wf-panel-pi" "$HOME/Desktop"

  cat > "$DIR/player.sh" <<'EOF'
#!/bin/bash
# Keeps the Whisper Screens helper running. The helper opens the player and does what the dashboard asks.
DIR="$HOME/whisper-screens"
ADDRESS="https://whisperscreens.pages.dev/screen.html"
exec 9>"$DIR/.running"
flock -n 9 || exit 0                        # already playing
rm -f "$DIR/.stop"

# After a power outage the Pi is often ready before the Wi-Fi is. Give it a moment (longer if nothing is saved yet),
# then start anyway: the player uses its saved copy and catches up when the internet is back.
export WS_NET=1
if ! curl -fsL -m 4 -o /dev/null "$ADDRESS"; then
  WS_NET=0
  zenity --info --no-wrap --title="Whisper Screens" --text="<span size='xx-large'>Starting Whisper Screens…</span>" 9>&- >/dev/null 2>&1 & NOTE=$!
  TRIES=12; [ -d "$HOME/.config/whisper-player/Default/Service Worker" ] && TRIES=3
  for _ in $(seq 1 $TRIES); do [ -e "$DIR/.stop" ] && break; sleep 4; curl -fsL -m 4 -o /dev/null "$ADDRESS" && WS_NET=1 && break; done
  kill "$NOTE" 2>/dev/null
fi

BAD=0
while [ ! -e "$DIR/.stop" ]; do
  T=$SECONDS
  python3 "$DIR/pi-player.py" 9>&- >/dev/null 2>>"$DIR/errors.txt"; CODE=$?
  [ -e "$DIR/.stop" ] && break
  # A new version that keeps failing right away is put back to the one before it.
  if [ $CODE -ne 75 ] && [ $((SECONDS - T)) -lt 60 ]; then BAD=$((BAD + 1)); else BAD=0; fi
  if [ $BAD -ge 3 ] && [ -f "$DIR/pi-player.py.prev" ]; then
    sed -n 's/^VERSION = "\(.*\)"$/\1/p' "$DIR/pi-player.py" > "$DIR/.bad"
    mv "$DIR/pi-player.py.prev" "$DIR/pi-player.py"; BAD=0
  fi
  tail -c 20000 "$DIR/errors.txt" > "$DIR/errors.new" 2>/dev/null && mv "$DIR/errors.new" "$DIR/errors.txt"
  sleep 3
done
EOF

  cat > "$DIR/pi-player.py" <<'PLAYER_END'
#!/usr/bin/env python3
"""Whisper Screens helper for the Raspberry Pi. Written by pi.sh; it keeps itself up to date.
Opens the player full screen, asks it every few seconds what the TV should do, and does it.
It talks to the browser through a private pipe, so nothing on the network can reach it."""
VERSION = "1.2"
import fcntl, glob, json, os, re, select, shutil, signal, subprocess, sys, time, urllib.request

HOME = os.path.expanduser("~")
DIR = HOME + "/whisper-screens"
PROFILE = HOME + "/.config/whisper-player"        # the pairing is remembered here
SITE = "https://whisperscreens.pages.dev/"
ADDRESS = os.environ.get("WS_ADDRESS", SITE + "screen.html")
STOP = DIR + "/.stop"                             # Ctrl + Alt + Q makes this file
TICK = 3


def run(cmd, wait=10):
    try:
        r = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=wait)
        return r.returncode, r.stdout.decode("utf-8", "replace")
    except Exception as e:
        return 1, str(e)


def read(path, other=""):
    try:
        with open(path, "rb") as f:
            return f.read().decode("utf-8", "replace").strip("\0\n ")
    except OSError:
        return other


def log(*words):
    line = time.strftime("%b %d %H:%M:%S ") + " ".join(str(w) for w in words)
    try:
        p = DIR + "/log.txt"
        old = read(p).split("\n")[-300:] if os.path.exists(p) else []
        with open(p, "w") as f:
            f.write("\n".join(old + [line]) + "\n")
    except OSError:
        pass


class Browser:
    def __init__(self, pipe=True):
        self.pipe, self.buf, self.n, self.session = pipe, b"", 0, None
        exe = shutil.which("chromium") or shutil.which("chromium-browser")
        if not exe:
            log("no browser found"); time.sleep(30); sys.exit(1)
        for f in glob.glob(PROFILE + "/Singleton*"):   # left behind when the power is cut
            try: os.unlink(f)
            except OSError: pass
        pref = PROFILE + "/Default/Preferences"         # no "restore pages?" box after a power cut
        try:
            with open(pref, encoding="utf-8") as f: t = f.read()
            t2 = re.sub(r'"exit_type":"[^"]*"', '"exit_type":"Normal"', t)
            if t2 != t:
                with open(pref + ".ws", "w", encoding="utf-8") as f: f.write(t2)
                os.replace(pref + ".ws", pref)
        except (OSError, UnicodeError):
            pass
        cmd = [exe, "--kiosk", "--user-data-dir=" + PROFILE, "--password-store=basic", "--noerrdialogs",
               "--disable-infobars", "--no-first-run", "--disable-session-crashed-bubble",
               "--autoplay-policy=no-user-gesture-required", "--start-maximized"]
        fds = ()
        if pipe:
            pairs = os.pipe() + os.pipe()
            r_in, w_in, r_out, w_out = [fcntl.fcntl(x, fcntl.F_DUPFD_CLOEXEC, 50) for x in pairs]
            for x in pairs: os.close(x)
            fds = (r_in, w_out)
            cmd = ["bash", "-c", 'exec "$@" 3<&%d 4>&%d %d<&- %d>&-' % (r_in, w_out, r_in, w_out), "ws"] + cmd[:1] + ["--remote-debugging-pipe"] + cmd[1:]
        quiet = subprocess.DEVNULL
        self.p = subprocess.Popen(cmd + [ADDRESS], pass_fds=fds, stdin=quiet, stdout=quiet, stderr=quiet)
        if pipe:
            os.close(r_in); os.close(w_out)
            self.w, self.r = w_in, r_out
            os.set_blocking(self.w, False)

    def ask(self, method, params=None, session=None, wait=8):
        """One question to the browser. None when it doesn't answer in time."""
        self.n += 1
        m = {"id": self.n, "method": method, "params": params or {}}
        if session: m["sessionId"] = session
        end = time.time() + wait
        try:
            os.write(self.w, json.dumps(m).encode() + b"\0")
            while time.time() < end:
                while b"\0" in self.buf:
                    one, self.buf = self.buf.split(b"\0", 1)
                    a = json.loads(one)
                    if a.get("id") == self.n: return a
                if select.select([self.r], [], [], max(0, end - time.time()))[0]:
                    got = os.read(self.r, 65536)
                    if not got: return None
                    self.buf += got
        except (OSError, ValueError):
            pass
        return None

    def page(self, expression):
        """Runs one line in the player page. Returns (did the browser answer, the text)."""
        if not self.session:
            a = self.ask("Target.getTargets")
            if not a: return False, ""
            pages = [t for t in a.get("result", {}).get("targetInfos", []) if t.get("type") == "page"]
            if not pages: return False, ""
            a = self.ask("Target.attachToTarget", {"targetId": pages[0]["targetId"], "flatten": True})
            self.session = (a or {}).get("result", {}).get("sessionId")
            if not self.session: return False, ""
        a = self.ask("Runtime.evaluate", {"expression": expression, "returnByValue": True}, self.session)
        if not a or "error" in a:
            self.session = None
            return False, ""
        v = a.get("result", {}).get("result", {}).get("value")
        return True, v if isinstance(v, str) else ""

    def alive(self): return self.p.poll() is None

    def close(self):
        run(["pkill", "-f", "--", "--user-data-dir=" + PROFILE])
        try: self.p.wait(8)
        except subprocess.TimeoutExpired:
            run(["pkill", "-9", "-f", "--", "--user-data-dir=" + PROFILE])
            try: self.p.wait(8)
            except subprocess.TimeoutExpired: pass
        if self.pipe:
            for x in (self.w, self.r):
                try: os.close(x)
                except OSError: pass


class TV:
    """Three ways to turn a TV off. "power": tell the TV through the HDMI cable (HDMI-CEC, LG calls it SIMPLINK).
    "signal": stop sending the picture. "black": the player page is black, nothing to do here."""
    def __init__(self): self.off, self.way, self.dark, self.again, self.says, self.first = False, "black", False, 0, "", True

    def picture(self, on):
        run(["wlopm", "--on" if on else "--off", "*"])
        self.dark = not on
        if on:
            time.sleep(1); hide_mouse()

    def ports(self):
        found = []
        for dev in sorted(glob.glob(os.environ.get("WS_CEC", "/dev/cec*"))):
            text = run(["cec-ctl", "-d", dev, "--playback", "-o", "Whisper"])[1]
            m = re.search(r"Physical Address\s*:\s*([0-9a-f.]+)", text)
            if m and m.group(1) != "f.f.f.f": found.append((dev, m.group(1)))
        return found

    def power(self, on):
        for dev, addr in self.ports():
            if on:
                run(["cec-ctl", "-d", dev, "-s", "--to", "0", "--image-view-on"])
                run(["cec-ctl", "-d", dev, "-s", "--active-source", "phys-addr=" + addr])
            else:
                run(["cec-ctl", "-d", dev, "-s", "--to", "0", "--standby"])

    def ask_tv(self):
        """What the TV says about itself: on, off, or nothing at all."""
        for dev, _ in self.ports():
            m = re.search(r"pwr-state:\s*([\w-]+)", run(["cec-ctl", "-d", dev, "-s", "--to", "0", "--give-device-power-status"])[1])
            if m: return "on" if m.group(1) in ("on", "to-on") else "off"
        return "no answer"

    def do(self, off, way, hours):
        if way != self.way and self.off and not self.first:          # the method was changed while the TV is off
            if self.way == "signal": self.picture(True)
            if self.way == "power": self.power(True)
            self.off = False
        self.way = way
        if off != self.off or self.first:
            log("TV", "off" if off else "on", "(" + way + ")")
            if way == "power" and (off or hours or not self.first): self.power(not off); self.again = time.time() + 12
            if way == "signal": self.picture(not off)
            self.off, self.first = off, False
        elif self.again and time.time() > self.again:                # some TVs miss the first one
            self.again = 0
            if self.off: self.power(False)
            else: self.power(True)
            time.sleep(2); self.says = self.ask_tv(); log("TV says:", self.says)
        elif off and way == "signal" and int(time.time()) % 60 < TICK: run(["wlopm", "--off", "*"])  # in case the TV was unplugged
        if way != "power": self.says = ""

    def leave_on(self):
        if self.dark: self.picture(True)
        if self.off and self.way == "power": self.power(True)
        self.off = False


def hide_mouse(): run(["wtype", "-M", "logo", "-k", "F12", "-m", "logo"])


def health(says):
    h = {"ver": VERSION, "model": read("/proc/device-tree/model", "Raspberry Pi"), "says": says}
    t = read("/sys/class/thermal/thermal_zone0/temp")
    h["temp"] = int(t) // 1000 if t.isdigit() else -1
    h["hot"] = h["temp"] >= 80
    m = re.search(r"^\s*wl\w*:\s+\S+\s+([\d.]+)", read("/proc/net/wireless"), re.M)
    h["wifi"] = min(100, round(float(m.group(1)) / 70 * 100)) if m else -1
    try: d = shutil.disk_usage("/"); h["disk"] = round(d.used / d.total * 100)
    except OSError: h["disk"] = -1
    m = re.search(r"^btime (\d+)", read("/proc/stat"), re.M)
    h["boot"] = int(m.group(1)) // 60 if m else 0
    m = re.search(r"0x([0-9a-f]+)", run(["vcgencmd", "get_throttled"], 4)[1])
    h["weak"] = bool(m and int(m.group(1), 16) & 0x10001)             # not enough power, now or since it started
    return h


def newer(a, b):
    n = lambda v: [int(x) for x in v.split(".")]
    return n(a) > n(b)


def update():
    """Gets the newest pi.sh from the Whisper Screens site and takes this program out of it. True if it was replaced."""
    try:
        with urllib.request.urlopen(os.environ.get("WS_UPDATE", SITE + "pi.sh"), timeout=12) as r: text = r.read(400000).decode()
        m = re.search(r"<<'PLAYER_END'\n(.*?\n)PLAYER_END\n", text, re.S)
        v = m and re.search(r'^VERSION = "([\d.]+)"$', m.group(1), re.M)
        if not v or not newer(v.group(1), VERSION) or v.group(1) == read(DIR + "/.bad"): return False
        compile(m.group(1), "pi-player.py", "exec")
        me = DIR + "/pi-player.py"
        with open(me + ".new", "w") as f: f.write(m.group(1))
        shutil.copyfile(me, me + ".prev"); os.replace(me + ".new", me)
        log("updated to", v.group(1))
        return True
    except Exception as e:
        log("update check:", e)
        return False


def main():
    tv, pipe, silent_starts = TV(), True, 0
    checked, born = 0, time.time()
    log("helper", VERSION, "started")
    signal.signal(signal.SIGTERM, lambda *a: sys.exit(0))
    if os.environ.get("WS_NET") == "1" and update(): sys.exit(75)       # so restarting the Pi also brings the newest version
    while not os.path.exists(STOP):
        b, heard, ours, start, mouse, h, h_at = Browser(pipe), 0, 0, time.time(), True, None, 0
        while b.alive() and not os.path.exists(STOP):
            time.sleep(TICK)
            now = time.time()
            if mouse and now - start > 15: hide_mouse(); mouse = False
            if not pipe: continue                                      # plain player: no TV control, but it plays
            if not h or now - h_at > 60 or h["says"] != tv.says: h, h_at = health(tv.says), now
            ok, text = b.page("window.whisperPi ? window.whisperPi(%s) : ''" % json.dumps(h))
            if ok: heard = now
            try: want = json.loads(text) if text else None
            except ValueError: want = None
            if want:
                ours, silent_starts = now, 0
                tv.do(bool(want.get("off")), want.get("way", "black"), bool(want.get("use")))
                ask = want.get("restart")
                if ask and str(ask) != read(DIR + "/.restarted"):
                    with open(DIR + "/.restarted", "w") as f: f.write(str(ask))
                    log("restarting the Pi"); run(["sync"]); run(["sudo", "-n", "/usr/sbin/reboot"]); time.sleep(20)
                quiet = tv.off or time.localtime().tm_hour in (2, 3)
                if quiet and now - checked > 6 * 3600 and now - born > 120:
                    checked = now
                    if update(): b.close(); sys.exit(75)
            elif heard == now and now - max(ours, start) > 180:        # some other page (an error page): open the player again
                log("player page missing, opening it again"); ours = now
                b.ask("Page.navigate", {"url": ADDRESS}, b.session)
            if now - max(heard, start) > 120:
                log("the browser stopped answering, starting it again")
                if not heard:
                    silent_starts += 1
                    if silent_starts >= 2: pipe = False; log("playing without TV control")
                break
        if os.path.exists(STOP): break
        log("browser closed"); b.close(); time.sleep(3)
    tv.leave_on()
    run(["pkill", "-f", "--", "--user-data-dir=" + PROFILE])


if __name__ == "__main__":
    main()
PLAYER_END

  cat > "$DIR/stop.sh" <<'EOF'
#!/bin/bash
# Closes the player and shows the Pi's desktop (Ctrl + Alt + Q).
touch "$HOME/whisper-screens/.stop"
pkill -f -- "--user-data-dir=$HOME/.config/whisper-player"
wlopm --on '*'                              # in case it is pressed during the TV's off hours
EOF
  chmod +x "$DIR/player.sh" "$DIR/stop.sh" "$DIR/pi-player.py"
  rm -f "$DIR/hours.sh" "$DIR/set-hours.sh" "$DIR/hours.txt" "$DIR/.bad" "$HOME/Desktop/whisper-tv-hours.desktop"

  # Lets the dashboard's "Restart the Pi" button work without the Pi's password. It allows a restart and nothing else.
  echo "$(id -un) ALL=(root) NOPASSWD: /usr/sbin/reboot" > "$DIR/.sudo"
  sudo visudo -cqf "$DIR/.sudo" && sudo install -m 0440 -o root -g root "$DIR/.sudo" /etc/sudoers.d/whisper-screens
  rm -f "$DIR/.sudo"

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
  echo "After the restart, Whisper Screens opens by itself (a new player shows a pairing code)."
  echo "To get back to the desktop later: Ctrl + Alt + Q"
  if (: </dev/tty) 2>/dev/null; then
    printf '\nPress Enter to restart the Pi now. '
    read -r _ </dev/tty
    sudo reboot
  fi
}
main "$@"
