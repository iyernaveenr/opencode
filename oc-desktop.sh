#!/usr/bin/env bash
#
# oc-desktop.sh -- one-command launcher/stopper for the opencode DESKTOP dev build.
#
# Runs the FROM-SOURCE dev build (packages/desktop `bun dev`) -- never a prebuilt binary --
# with the two env vars it needs so it launches even offline:
#   ELECTRON_DISABLE_SANDBOX=1                        (chrome-sandbox isn't setuid on this box)
#   MODELS_DEV_API_JSON=<local models.dev snapshot>   (skips the models.dev network fetch)
#
# It also manages the local Ollama systemd service.
#
# It also gives the app voice typing: press Super+T, speak, press Super+T again. What you
# say is turned into text on this computer (whisper.cpp; nothing leaves it) and pasted where
# the cursor is, for example in the prompt box. Enter is never pressed for you.
#
# Usage:  ./oc-desktop.sh {start|quit|quit-keep-ollama|voice-on|voice-off|help}

# --- paths / config ---
REPO_DIR="$HOME/opencode"
DESKTOP_DIR="$REPO_DIR/packages/desktop"
MODELS_FIXTURE="$REPO_DIR/packages/opencode/test/tool/fixtures/models-api.json"
RUN_DIR="/tmp/oc-desktop"
PID_FILE="$RUN_DIR/desktop.pid"
LOG_FILE="$RUN_DIR/desktop.log"
DATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/opencode"

# --- voice typing ---
SELF="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
WHISPER_DIR="$HOME/whisper.cpp"
SPEECH_BIN="$WHISPER_DIR/build/bin/whisper-server"
SPEECH_MODEL="$WHISPER_DIR/models/ggml-large-v3.bin"
SPEECH_LANGUAGE="en"
MIC="@DEFAULT_AUDIO_SOURCE@"
# input level while listening; low on purpose, this microphone overloads at high levels
MIC_LEVEL="0.15"
# unload the speech model after this long without a dictation (it holds graphics memory)
SPEECH_IDLE_SECONDS=600
# stop listening by itself after this long
LISTEN_MAX_SECONDS=300
VOICE_DIR="${OC_VOICE_STATE:-$HOME/.local/state/oc-desktop-voice}"
VOICE_LOCK="$VOICE_DIR/lock"
VOICE_PID_FILE="$VOICE_DIR/dictation.pid"
MIC_FILE="$VOICE_DIR/microphone.before"
NOTE_FILE="$VOICE_DIR/notification.id"
SPEECH_PID_FILE="$VOICE_DIR/server.pid"
SPEECH_PORT_FILE="$VOICE_DIR/server.port"
SPEECH_USED_FILE="$VOICE_DIR/server.used"
SPEECH_LOG="$VOICE_DIR/server.log"
# one line of numbers per dictation (loudness, timing, outcome); never sound or words
VOICE_HISTORY="$VOICE_DIR/dictations.log"
# the recording lives in memory only and is deleted as soon as it is written down
REC_FILE="${XDG_RUNTIME_DIR:-$VOICE_DIR}/oc-desktop-voice.wav"
REC=""
# STICKY: a progress message is on screen. SHOWN: which message this process put there.
STICKY=""
SHOWN=""
# how long a closing message (an error, a hint) stays on screen
NOTE_SECONDS=6

# make sure bun is findable even from a non-login shell
export PATH="$HOME/.bun/bin:$PATH"

log() { echo "[oc-desktop] $*"; }

usage() {
  cat <<'USAGE'
oc-desktop.sh -- start/stop the opencode desktop dev build (from source) + Ollama.

Usage:
  ./oc-desktop.sh start              Ensure Ollama is up, then launch the opencode
                                     desktop dev build in the background.
                                     Turns voice typing on.
  ./oc-desktop.sh quit               Gracefully stop the desktop app AND stop Ollama.
                                     (Stopping Ollama runs `sudo systemctl stop ollama`,
                                      so you will be prompted for your password.)
                                     Turns voice typing off.
  ./oc-desktop.sh quit-keep-ollama   Gracefully stop the desktop app only; leave Ollama up.
                                     Turns voice typing off.
  ./oc-desktop.sh voice-on           Turn voice typing on without restarting the app.
  ./oc-desktop.sh voice-off          Turn voice typing off without quitting the app.
  ./oc-desktop.sh help               Show this help.

Notes:
  * Uses your source clone (bun dev). No prebuilt binary is ever installed or used.
  * Launches even offline (local model catalog + sandbox flag are set for you).
  * App logs go to /tmp/oc-desktop/desktop.log  (tail -f to watch).
  * `start` refuses to run while the opencode data folder is a link to an unmounted drive.
  * Ollama is a shared system service -- `quit` stops it, which also affects anything
    else using it (e.g. Open WebUI). Use `quit-keep-ollama` to leave it running.

Voice typing:
  * Click where the text should go, press Super+T, speak once "Listening" shows, press
    Super+T again. The text is pasted there. Enter is never pressed for you.
  * It works in any window that pastes with Ctrl+V (so not in a terminal).
  * If you moved to another window before the text was ready, it is not pasted: it
    waits on the clipboard for your own Ctrl+V.
  * If you say nothing while there is noise around, it may write a few made-up words.
  * Everything stays on this computer. The first dictation waits a few seconds while
    the speech model loads; it stays loaded for ten minutes after the last one.
  * The microphone is unmuted and set to a low level only while it listens.
  * To use another key: Settings > Keyboard > View and Customize Shortcuts > Custom
    Shortcuts > Dictation.
USAGE
}

desktop_running() {
  [ -f "$PID_FILE" ] || return 1
  local pid
  pid="$(cat "$PID_FILE" 2>/dev/null)"
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null
}

# The data folder may be a link to another drive; false only when that link dangles.
data_dir_ready() {
  [ ! -L "$DATA_DIR" ] || [ -e "$DATA_DIR" ]
}

ensure_ollama() {
  if systemctl is-active --quiet ollama; then
    log "Ollama already running."
  else
    log "Ollama not active -- starting (sudo systemctl start ollama)..."
    sudo systemctl start ollama && log "Ollama started." || log "Could not start Ollama."
  fi
}

start() {
  mkdir -p "$RUN_DIR"
  if desktop_running; then
    log "Desktop already running (PID $(cat "$PID_FILE")). Run 'quit' first."
    return 0
  fi
  if ! data_dir_ready; then
    log "NOT starting: the opencode data folder is on a drive that is not mounted."
    log "  $DATA_DIR -> $(readlink "$DATA_DIR")"
    log "Mount that drive (open it in Files), then run 'start' again."
    return 1
  fi
  ensure_ollama
  log "Launching opencode desktop dev build (from source)..."
  # setsid -> own session/process group so 'quit' can take down the whole tree
  setsid env ELECTRON_DISABLE_SANDBOX=1 OPENCODE_DISABLE_CHANNEL_DB=1 MODELS_DEV_API_JSON="$MODELS_FIXTURE" \
    bash -c 'cd "$1" && exec bun dev' oc-desktop "$DESKTOP_DIR" \
    >"$LOG_FILE" 2>&1 &
  local pid=$!
  echo "$pid" >"$PID_FILE"
  log "Started (PID $pid). A window should open shortly."
  log "Logs: $LOG_FILE"
  voice_on || true
}

stop_desktop() {
  local pid pgid i=0
  [ -f "$PID_FILE" ] && pid="$(cat "$PID_FILE" 2>/dev/null)"
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    pgid="$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')"
    log "Stopping desktop app gracefully (PID $pid)..."
    if [ -n "$pgid" ]; then kill -TERM "-$pgid" 2>/dev/null; else kill -TERM "$pid" 2>/dev/null; fi
    while [ "$i" -lt 20 ] && kill -0 "$pid" 2>/dev/null; do sleep 0.5; i=$((i + 1)); done
    if kill -0 "$pid" 2>/dev/null; then
      log "Still alive -- forcing kill."
      if [ -n "$pgid" ]; then kill -KILL "-$pgid" 2>/dev/null; else kill -KILL "$pid" 2>/dev/null; fi
    fi
  else
    log "No tracked desktop process running."
  fi
  rm -f "$PID_FILE"
  # best-effort sweep, scoped to the opencode desktop path only (won't touch other Electron apps)
  pkill -TERM -f "$DESKTOP_DIR" 2>/dev/null && log "Swept stray desktop processes." || true
  log "Desktop app stopped."
}

stop_ollama() {
  if systemctl is-active --quiet ollama; then
    log "Stopping Ollama (sudo systemctl stop ollama)..."
    sudo systemctl stop ollama && log "Ollama stopped." || log "Could not stop Ollama."
  else
    log "Ollama already stopped."
  fi
}

# One notification, replaced as things move on. All are "critical": only those show while
# Do Not Disturb is on, and they stay until this script closes them.
note() {
  local id
  STICKY="${2:+1}"
  read -r id _ 2> /dev/null < "$NOTE_FILE"
  id="$(notify-send -a Dictation -i audio-input-microphone -e -u critical -p ${id:+-r "$id"} Dictation "$1" 2> /dev/null)" || return 0
  SHOWN="$id $$-$RANDOM"
  echo "$SHOWN" > "$NOTE_FILE"
}

note_close() {
  local id
  STICKY=""
  SHOWN=""
  read -r id _ 2> /dev/null < "$NOTE_FILE" || return 0
  rm -f "$NOTE_FILE"
  gdbus call --session --dest org.freedesktop.Notifications --object-path /org/freedesktop/Notifications \
    --method org.freedesktop.Notifications.CloseNotification "$id" > /dev/null 2>&1
}

now_ms() {
  local t="${EPOCHREALTIME/[.,]/}"
  echo $((t / 1000))
}

# The microphone's own level and mute wait in a file, so a dictation that was cut off
# (a crash, a logout) is still undone by the next command.
mic_on() {
  local now
  now="$(wpctl get-volume "$MIC" 2> /dev/null)"
  [ -n "$now" ] || return 1
  [ -f "$MIC_FILE" ] || echo "$now" > "$MIC_FILE"
  wpctl set-volume "$MIC" "$MIC_LEVEL" && wpctl set-mute "$MIC" 0
}

mic_back() {
  local was
  was="$(cat "$MIC_FILE" 2> /dev/null)" || return 0
  wpctl set-volume "$MIC" "$(echo "$was" | awk '{print $2}')"
  case "$was" in *MUTED*) wpctl set-mute "$MIC" 1 ;; *) wpctl set-mute "$MIC" 0 ;; esac
  rm -f "$MIC_FILE"
}

speech_running() {
  local pid
  pid="$(cat "$SPEECH_PID_FILE" 2> /dev/null)" || return 1
  [ "$(cat "/proc/$pid/comm" 2> /dev/null)" = "whisper-server" ]
}

# Loads the speech model in the background; it is unloaded after SPEECH_IDLE_SECONDS without use.
start_speech() {
  local port
  port="$(/usr/bin/python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')" || return 1
  echo "$port" > "$SPEECH_PORT_FILE"
  # -bs 5: without it the server guesses word by word and garbles repeated phrases
  setsid bash -c '
    "$1" -m "$2" -l "$3" --host 127.0.0.1 --port "$4" -sns -bs 5 > "$5" 2>&1 &
    echo $! > "$6"
    while kill -0 $! 2> /dev/null; do
      sleep 10
      [ $(($(date +%s) - $(stat -c %Y "$7" 2> /dev/null || echo 0))) -ge "$8" ] && kill $!
    done
  ' _ "$SPEECH_BIN" "$SPEECH_MODEL" "$SPEECH_LANGUAGE" "$port" "$SPEECH_LOG" "$SPEECH_PID_FILE" "$SPEECH_USED_FILE" "$SPEECH_IDLE_SECONDS" \
    9>&- < /dev/null > /dev/null 2>&1 &
}

# the parts that need more than a shell (system Python: it has the GNOME settings module)
voice_helper() {
  /usr/bin/python3 - "$@" 9>&- <<'PY'
import array, ctypes, math, os, re, struct, subprocess, sys, time, urllib.request

RATE = 16000
# high-pass filter: fan rumble and the sound card's wake-up swing sit below this (Hz)
CUTOFF, PASSES = 200, 2
# talk to the speech model directly, whatever proxy settings exist
OPEN = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def left_channel(path):
    # reads to the end of the file, whatever length its header claims
    raw = open(path, "rb").read()
    pos, channels = 12, 2
    while pos + 8 <= len(raw):
        name, size = raw[pos:pos + 4], struct.unpack("<I", raw[pos + 4:pos + 8])[0]
        if name == b"fmt ":
            channels = struct.unpack("<H", raw[pos + 10:pos + 12])[0]
        if name == b"data":
            body = raw[pos + 8:]
            every = array.array("h")
            every.frombytes(body[:len(body) - len(body) % (2 * channels)])
            return every[0::channels]
        pos += 8 + size + (size & 1)
    return array.array("h")


def high_pass(x):
    w = 2 * math.pi * CUTOFF / RATE
    alpha = math.sin(w) / math.sqrt(2)
    b = (1 + math.cos(w)) / 2 / (1 + alpha)
    a1, a2 = -2 * math.cos(w) / (1 + alpha), (1 - alpha) / (1 + alpha)
    for _ in range(PASSES):
        out = array.array("d", bytes(8 * len(x)))
        x1 = x2 = x[0]
        y1 = y2 = 0.0
        for i, v in enumerate(x):
            y = b * (v - 2 * x1 + x2) - a1 * y1 - a2 * y2
            x2, x1, y2, y1 = x1, v, y1, y
            out[i] = y
        x = out
    return x


def clean(x, facts):
    facts["seconds"] = round(len(x) / RATE, 1)
    if len(x) < RATE // 2:
        return None
    # while the sound card wakes up its signal sits at the limit: nothing is heard there
    dead = max((i for i in range(min(len(x), RATE)) if abs(x[i]) >= 32700), default=-1)
    out = high_pass(x)
    start = min(len(out), dead + 1 + RATE // 20)
    for i in range(start):
        out[i] = 0.0
    # No voice above the room's steady noise: the model would make something up.
    # The first and last 0.35 s are not counted, they hold the clicks of the shortcut key.
    step, edge = RATE // 50, RATE * 35 // 100
    loud = sorted(math.sqrt(sum(v * v for v in out[i:i + step]) / step)
                  for i in range(max(start, edge), len(out) - edge - step, step))
    if not loud:
        return None
    floor = loud[len(loud) // 10]
    over = sum(1 for v in loud if v > 3 * floor + 1)
    facts.update(dead=round(start / RATE, 2), floor=round(floor, 1), middle=round(loud[len(loud) // 2], 1),
                 top=round(loud[-1]), over=over)
    if over < 8:
        return None
    peak = max(max(out), -min(out))
    gain = 0.7 * 32767 / peak
    sound = array.array("h", (int(y * gain) for y in out)).tobytes()
    head = struct.pack("<4sI4s4sIHHIIHH4sI", b"RIFF", 36 + len(sound), b"WAVE", b"fmt ", 16, 1, 1,
                       RATE, RATE * 2, 2, 16, b"data", len(sound))
    return head + sound


def server_ready(port, pid_file):
    limit = time.time() + 120
    while time.time() < limit:
        try:
            OPEN.open("http://127.0.0.1:%s/health" % port, timeout=2)
            return True
        except OSError:
            pass
        try:
            pid = open(pid_file).read().strip()
            if open("/proc/%s/comm" % pid).read().strip() != "whisper-server":
                return False
        except OSError:
            return False
        time.sleep(0.2)
    return False


def ask(port, sound):
    mark = "oc-voice-" + os.urandom(8).hex()
    part = '--%s\r\nContent-Disposition: form-data; name="%s"%s\r\n\r\n'
    body = b"".join([
        (part % (mark, "response_format", "")).encode(), b"text\r\n",
        (part % (mark, "file", '; filename="dictation.wav"')).encode(), sound, b"\r\n",
        ("--%s--\r\n" % mark).encode(),
    ])
    request = urllib.request.Request("http://127.0.0.1:%s/inference" % port, data=body,
                                     headers={"Content-Type": "multipart/form-data; boundary=" + mark})
    return OPEN.open(request, timeout=300).read().decode("utf-8", "replace")


def transcribe(path, port, pid_file):
    facts, code, text, began = {}, 0, "", time.time()
    sound = clean(left_channel(path), facts)
    if sound is None:
        code = 3
    elif not server_ready(port, pid_file):
        code = 4
    else:
        facts["waited"] = round(time.time() - began, 1)
        try:
            text = " ".join(ask(port, sound).split())
        except OSError:
            code = 4
        if code == 0 and not any(c.isalnum() for c in text):
            code = 3
    facts["took"] = round(time.time() - began, 1)
    facts["result"] = {0: "%d-words" % len(text.split()), 3: "nothing-heard", 4: "model-failed"}[code]
    # numbers only (no sound, no words): enough to see later why a dictation went wrong
    print(time.strftime("%F %T"), " ".join("%s=%s" % item for item in facts.items()), file=sys.stderr)
    if code == 0:
        print(text)
    return code


def display():
    X = ctypes.CDLL("libX11.so.6")
    X.XOpenDisplay.restype = ctypes.c_void_p
    X.XDefaultRootWindow.restype = ctypes.c_ulong
    X.XKeysymToKeycode.restype = ctypes.c_ubyte
    d = X.XOpenDisplay(None)
    if not d:
        sys.exit(5)
    return X, ctypes.c_void_p(d)


def focused(X, d):
    window, revert = ctypes.c_ulong(), ctypes.c_int()
    X.XGetInputFocus(d, ctypes.byref(window), ctypes.byref(revert))
    return window.value


def keys_held(X, d):
    root = ctypes.c_ulong(X.XDefaultRootWindow(d))
    w1, w2, mask = ctypes.c_ulong(), ctypes.c_ulong(), ctypes.c_uint()
    n = [ctypes.c_int() for _ in range(4)]
    X.XQueryPointer(d, root, ctypes.byref(w1), ctypes.byref(w2), ctypes.byref(n[0]), ctypes.byref(n[1]),
                    ctypes.byref(n[2]), ctypes.byref(n[3]), ctypes.byref(mask))
    return mask.value & 0x4D  # Shift, Ctrl, Alt, Super


def clipboard(data=None):
    command = ["xclip", "-selection", "clipboard"]
    try:
        if data is None:
            got = subprocess.run(command + ["-o"], capture_output=True, timeout=2)
            return got.stdout if got.returncode == 0 else None
        subprocess.run(command + ["-i"], input=data, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
    except subprocess.TimeoutExpired:
        return None


def paste(window, text):
    X, d = display()
    T = ctypes.CDLL("libXtst.so.6")
    words = os.fsencode(text)
    before = clipboard()
    clipboard(words)
    # the shortcut's own keys must be up, or the window would see Super+Ctrl+V
    limit = time.time() + 3
    while keys_held(X, d) and time.time() < limit:
        time.sleep(0.05)
    if keys_held(X, d) or str(focused(X, d)) != window:
        return 5
    # never press Ctrl+V unless the clipboard really holds the dictated words
    if clipboard() != words:
        return 6
    ctrl, v = (X.XKeysymToKeycode(d, ctypes.c_ulong(k)) for k in (0xFFE3, 0x76))
    for code, down in ((ctrl, 1), (v, 1), (v, 0), (ctrl, 0)):
        T.XTestFakeKeyEvent(d, ctypes.c_uint(code), ctypes.c_int(down), ctypes.c_ulong(0))
    X.XSync(d, ctypes.c_int(0))
    if before is not None:
        time.sleep(0.5)  # let the window read the text before the old clipboard returns
        if clipboard() == words:
            clipboard(before)
    return 0


def shortcut(action, command=""):
    import gi
    gi.require_version("Gio", "2.0")
    from gi.repository import Gio
    base = "org.gnome.settings-daemon.plugins.media-keys"
    path = "/" + base.replace(".", "/") + "/custom-keybindings/oc-desktop-voice/"
    if not Gio.SettingsSchemaSource.get_default().lookup(base, True):
        return 1
    every = Gio.Settings.new(base)
    mine = Gio.Settings.new_with_path(base + ".custom-keybinding", path)
    paths = list(every.get_strv("custom-keybindings"))
    if action == "on":
        mine.set_string("name", "Dictation")
        mine.set_string("command", command)
        if not mine.get_string("binding"):
            mine.set_string("binding", "<Super>t")
        if path not in paths:
            every.set_strv("custom-keybindings", paths + [path])
    if action == "off" and path in paths:
        # only taken off the list: a key you chose yourself is kept for the next time
        every.set_strv("custom-keybindings", [p for p in paths if p != path])
    Gio.Settings.sync()
    if path in every.get_strv("custom-keybindings"):
        mods, key = re.match(r"((?:<[^>]+>)*)(.*)", mine.get_string("binding")).groups()
        print(mods.replace("<", "").replace(">", "+") + (key.upper() if len(key) == 1 else key))
    return 0


def main():
    what, rest = sys.argv[1], sys.argv[2:]
    if what == "focus":
        print(focused(*display()))
        return 0
    return {"transcribe": transcribe, "paste": paste, "shortcut": shortcut}[what](*rest)


sys.exit(main())
PY
}

# say why it stops, then end this dictation (the EXIT trap tidies up)
give_up() {
  log "$1"
  note "$1"
  exit 1
}

dictation_ended() {
  [ -n "$REC" ] && kill "$REC" 2> /dev/null
  mic_back
  rm -f "$REC_FILE" "$VOICE_PID_FILE"
  if [ -n "$STICKY" ]; then
    note_close
  elif [ -n "$SHOWN" ]; then
    # a closing message is showing: free the key for a new dictation, close the message later
    exec 9>&-
    sleep "$NOTE_SECONDS"
    [ "$(cat "$NOTE_FILE" 2> /dev/null)" = "$SHOWN" ] && note_close
  fi
}

stop_recorder() {
  local n=0
  # TERM, not INT: a script's background jobs start with INT ignored
  kill "$REC" 2> /dev/null
  while kill -0 "$REC" 2> /dev/null && [ "$n" -lt 40 ]; do
    sleep 0.05
    n=$((n + 1))
  done
  kill -KILL "$REC" 2> /dev/null
  REC=""
}

# One dictation; the second key press arrives here as the USR1 signal.
dictate_once() {
  local started finish="" focus text
  started="$(now_ms)"
  # a key that is held down repeats: presses in the first second do not count
  trap '[ $(($(now_ms) - started)) -ge 1000 ] && finish=1' USR1
  trap dictation_ended EXIT
  trap 'exit 1' INT TERM HUP
  echo $$ > "$VOICE_PID_FILE"
  [ -x "$SPEECH_BIN" ] && [ -f "$SPEECH_MODEL" ] || give_up "whisper.cpp is missing: $SPEECH_BIN or $SPEECH_MODEL"
  mic_on || give_up "No microphone found."
  rm -f "$REC_FILE"
  pw-record --rate 16000 --channels 2 --format s16 "$REC_FILE" 9>&- < /dev/null > /dev/null 2>&1 &
  REC=$!
  speech_running || start_speech
  : > "$SPEECH_USED_FILE"
  sleep 0.3 # the sound card needs a moment to wake up; speech before that is lost
  kill -0 "$REC" 2> /dev/null || give_up "The recorder did not start."
  note "Listening. Press the same key again when you are done." sticky
  while [ -z "$finish" ] && kill -0 "$REC" 2> /dev/null && [ $(($(now_ms) - started)) -lt $((LISTEN_MAX_SECONDS * 1000)) ]; do
    sleep 0.1
  done
  if [ -z "$finish" ]; then
    kill -0 "$REC" 2> /dev/null || give_up "The recorder stopped by itself."
    give_up "Stopped listening: $((LISTEN_MAX_SECONDS / 60)) minutes passed without the key."
  fi

  focus="$(voice_helper focus)"
  stop_recorder
  mic_back
  note "Writing it down..." sticky
  : > "$SPEECH_USED_FILE"
  text="$(voice_helper transcribe "$REC_FILE" "$(cat "$SPEECH_PORT_FILE")" "$SPEECH_PID_FILE" 2>> "$VOICE_HISTORY")"
  case $? in
    0) ;;
    3) give_up "I heard nothing. Speak once the Listening message shows." ;;
    *) give_up "The speech model did not answer. Details: $SPEECH_LOG" ;;
  esac
  rm -f "$REC_FILE"
  voice_helper paste "$focus" "$text "
  case $? in
    0) note_close ;;
    5) note "You moved to another window. The text is on the clipboard: press Ctrl+V." ;;
    *) note "Could not paste the text." ;;
  esac
}

# what the Super+T key runs: start listening, or finish
dictate_toggle() {
  mkdir -p "$VOICE_DIR" && chmod 700 "$VOICE_DIR"
  exec 9> "$VOICE_LOCK"
  if flock -n 9; then
    dictate_once
  else
    kill -USR1 "$(cat "$VOICE_PID_FILE" 2> /dev/null)" 2> /dev/null
  fi
}

voice_on() {
  local key
  if [ ! -x "$SPEECH_BIN" ] || [ ! -f "$SPEECH_MODEL" ]; then
    log "Voice typing stays off, whisper.cpp is missing: $SPEECH_BIN or $SPEECH_MODEL"
    return 1
  fi
  key="$(voice_helper shortcut on "'$SELF' dictate")"
  if [ -z "$key" ]; then
    log "Voice typing stays off: could not add the shortcut key (it needs the GNOME desktop)."
    return 1
  fi
  log "Voice typing is on: click where the text should go, press $key, speak once"
  log "  \"Listening\" shows, press $key again. Enter is never pressed for you."
}

# stops a dictation without writing, unloads the speech model, takes the key away
voice_off() {
  mkdir -p "$VOICE_DIR" && chmod 700 "$VOICE_DIR"
  exec 9> "$VOICE_LOCK"
  if ! flock -n 9; then
    kill -TERM "$(cat "$VOICE_PID_FILE" 2> /dev/null)" 2> /dev/null
    flock -w 5 9
  fi
  exec 9>&-
  speech_running && kill "$(cat "$SPEECH_PID_FILE")"
  mic_back
  voice_helper shortcut off
  log "Voice typing is off."
}

case "${1:-help}" in
  start) start ;;
  quit) stop_desktop; voice_off; stop_ollama ;;
  quit-keep-ollama) stop_desktop; voice_off ;;
  voice-on) voice_on ;;
  voice-off) voice_off ;;
  dictate) dictate_toggle ;;
  py) shift && voice_helper "$@" ;;
  help | -h | --help) usage ;;
  *)
    echo "Unknown command: ${1:-(none)}"
    echo
    usage
    exit 1
    ;;
esac
