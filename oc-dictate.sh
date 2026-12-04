#!/usr/bin/env bash
#
# oc-dictate.sh -- type by voice: press a key, speak, press the key again.
#
# What you say is turned into text on this computer (whisper.cpp; nothing leaves it) and
# put where the cursor is, for example in the opencode prompt box. Enter is never pressed
# for you: the text waits there until you send it.
#
# The microphone is on only while it listens; its level and its mute are then put back.
# The speech model is loaded at the first dictation and unloaded after ten quiet minutes.
#
# Usage:  ./oc-dictate.sh {setup|toggle|status|quit|remove|help}

# --- paths / config ---
SELF="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
WHISPER_DIR="$HOME/whisper.cpp"
SERVER_BIN="$WHISPER_DIR/build/bin/whisper-server"
MODEL="$WHISPER_DIR/models/ggml-large-v3.bin"
LANGUAGE="en"
MIC="@DEFAULT_AUDIO_SOURCE@"
# input level while listening; low on purpose, this microphone overloads at high levels
MIC_LEVEL="0.15"
# unload the speech model after this long without a dictation (it holds graphics memory)
IDLE_SECONDS=600
# stop listening by itself after this long
MAX_SECONDS=300
RUN_DIR="${OC_DICTATE_STATE:-$HOME/.local/state/oc-dictate}"
LOCK_FILE="$RUN_DIR/lock"
PID_FILE="$RUN_DIR/dictation.pid"
MIC_FILE="$RUN_DIR/microphone.before"
NOTE_FILE="$RUN_DIR/notification.id"
SERVER_PID_FILE="$RUN_DIR/server.pid"
PORT_FILE="$RUN_DIR/server.port"
USED_FILE="$RUN_DIR/server.used"
SERVER_LOG="$RUN_DIR/server.log"
# one line of numbers per dictation (loudness, timing, outcome); never sound or words
HISTORY="$RUN_DIR/dictations.log"
# the recording lives in memory only and is deleted as soon as it is written down
REC_FILE="${XDG_RUNTIME_DIR:-$RUN_DIR}/oc-dictate.wav"
REC=""
# STICKY: a progress message is on screen. SHOWN: which message this process put there.
STICKY=""
SHOWN=""
# how long a closing message (an error, a hint) stays on screen
NOTE_SECONDS=6

log() { echo "[oc-dictate] $*"; }

usage() {
  cat <<'USAGE'
oc-dictate.sh -- type by voice: press a key, speak, press the key again.

Usage:
  ./oc-dictate.sh setup    Add the shortcut key (Super+T) and show how to use it.
  ./oc-dictate.sh status   Show the shortcut key and whether the speech model is loaded.
  ./oc-dictate.sh quit     Stop listening without writing, and unload the speech model.
  ./oc-dictate.sh remove   Remove the shortcut key.
  ./oc-dictate.sh toggle   What the shortcut key runs: start listening, or finish.
  ./oc-dictate.sh help     Show this help.

Notes:
  * Click where the text should go, press the key, speak once "Listening" shows, press
    the key again. The text is pasted there. Enter is never pressed for you.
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

server_running() {
  local pid
  pid="$(cat "$SERVER_PID_FILE" 2> /dev/null)" || return 1
  [ "$(cat "/proc/$pid/comm" 2> /dev/null)" = "whisper-server" ]
}

# Loads the speech model in the background; it is unloaded after IDLE_SECONDS without use.
start_server() {
  local port
  port="$(/usr/bin/python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')" || return 1
  echo "$port" > "$PORT_FILE"
  # -bs 5: without it the server guesses word by word and garbles repeated phrases
  setsid bash -c '
    "$1" -m "$2" -l "$3" --host 127.0.0.1 --port "$4" -sns -bs 5 > "$5" 2>&1 &
    echo $! > "$6"
    while kill -0 $! 2> /dev/null; do
      sleep 10
      [ $(($(date +%s) - $(stat -c %Y "$7" 2> /dev/null || echo 0))) -ge "$8" ] && kill $!
    done
  ' _ "$SERVER_BIN" "$MODEL" "$LANGUAGE" "$port" "$SERVER_LOG" "$SERVER_PID_FILE" "$USED_FILE" "$IDLE_SECONDS" \
    9>&- < /dev/null > /dev/null 2>&1 &
}

# the parts that need more than a shell (system Python: it has the GNOME settings module)
helper() {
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
    mark = "oc-dictate-" + os.urandom(8).hex()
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
    path = "/" + base.replace(".", "/") + "/custom-keybindings/oc-dictate/"
    if not Gio.SettingsSchemaSource.get_default().lookup(base, True):
        return 1
    every = Gio.Settings.new(base)
    mine = Gio.Settings.new_with_path(base + ".custom-keybinding", path)
    paths = list(every.get_strv("custom-keybindings"))
    if action == "add":
        mine.set_string("name", "Dictation")
        mine.set_string("command", command)
        if not mine.get_string("binding"):
            mine.set_string("binding", "<Super>t")
        if path not in paths:
            every.set_strv("custom-keybindings", paths + [path])
    if action == "remove":
        every.set_strv("custom-keybindings", [p for p in paths if p != path])
        for key in ("name", "command", "binding"):
            mine.reset(key)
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

ended() {
  [ -n "$REC" ] && kill "$REC" 2> /dev/null
  mic_back
  rm -f "$REC_FILE" "$PID_FILE"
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
dictate() {
  local started finish="" focus text
  started="$(now_ms)"
  # a key that is held down repeats: presses in the first second do not count
  trap '[ $(($(now_ms) - started)) -ge 1000 ] && finish=1' USR1
  trap ended EXIT
  trap 'exit 1' INT TERM HUP
  echo $$ > "$PID_FILE"
  [ -x "$SERVER_BIN" ] && [ -f "$MODEL" ] || give_up "whisper.cpp is missing: $SERVER_BIN or $MODEL"
  mic_on || give_up "No microphone found."
  rm -f "$REC_FILE"
  pw-record --rate 16000 --channels 2 --format s16 "$REC_FILE" 9>&- < /dev/null > /dev/null 2>&1 &
  REC=$!
  server_running || start_server
  : > "$USED_FILE"
  sleep 0.3 # the sound card needs a moment to wake up; speech before that is lost
  kill -0 "$REC" 2> /dev/null || give_up "The recorder did not start."
  note "Listening. Press the same key again when you are done." sticky
  while [ -z "$finish" ] && kill -0 "$REC" 2> /dev/null && [ $(($(now_ms) - started)) -lt $((MAX_SECONDS * 1000)) ]; do
    sleep 0.1
  done
  if [ -z "$finish" ]; then
    kill -0 "$REC" 2> /dev/null || give_up "The recorder stopped by itself."
    give_up "Stopped listening: $((MAX_SECONDS / 60)) minutes passed without the key."
  fi

  focus="$(helper focus)"
  stop_recorder
  mic_back
  note "Writing it down..." sticky
  : > "$USED_FILE"
  text="$(helper transcribe "$REC_FILE" "$(cat "$PORT_FILE")" "$SERVER_PID_FILE" 2>> "$HISTORY")"
  case $? in
    0) ;;
    3) give_up "I heard nothing. Speak once the Listening message shows." ;;
    *) give_up "The speech model did not answer. Details: $SERVER_LOG" ;;
  esac
  rm -f "$REC_FILE"
  helper paste "$focus" "$text "
  case $? in
    0) note_close ;;
    5) note "You moved to another window. The text is on the clipboard: press Ctrl+V." ;;
    *) note "Could not paste the text." ;;
  esac
}

toggle() {
  exec 9> "$LOCK_FILE"
  if flock -n 9; then
    dictate
  else
    kill -USR1 "$(cat "$PID_FILE" 2> /dev/null)" 2> /dev/null
  fi
}

quit() {
  exec 9> "$LOCK_FILE"
  if ! flock -n 9; then
    kill -TERM "$(cat "$PID_FILE" 2> /dev/null)" 2> /dev/null
    flock -w 5 9
  fi
  server_running && kill "$(cat "$SERVER_PID_FILE")"
  mic_back
  log "Stopped. The speech model is unloaded."
}

status() {
  local key
  key="$(helper shortcut show)"
  log "Shortcut key: ${key:-none (add it with: $0 setup)}"
  exec 9> "$LOCK_FILE"
  if flock -n 9; then log "Listening now: no"; else log "Listening now: yes"; fi
  exec 9>&-
  if server_running; then
    log "Speech model: loaded (it unloads after $((IDLE_SECONDS / 60)) minutes without a dictation)"
  else
    log "Speech model: not loaded (it loads at the next dictation)"
  fi
}

setup() {
  local key
  if [ ! -x "$SERVER_BIN" ] || [ ! -f "$MODEL" ]; then
    log "whisper.cpp is missing. It needs both of these:"
    log "  $SERVER_BIN"
    log "  $MODEL"
    return 1
  fi
  key="$(helper shortcut add "'$SELF' toggle")"
  if [ -z "$key" ]; then
    log "Could not add the shortcut key (it needs the GNOME desktop)."
    return 1
  fi
  log "Ready. The shortcut key is $key."
  log "  1. Click where the text should go, for example the opencode prompt box."
  log "  2. Press $key and speak once \"Listening\" shows."
  log "  3. Press $key again. The text is pasted there; Enter is never pressed for you."
}

remove() {
  quit
  helper shortcut remove
  log "Shortcut key removed."
}

mkdir -p "$RUN_DIR" && chmod 700 "$RUN_DIR"

case "${1:-help}" in
  setup) setup ;;
  toggle) toggle ;;
  status) status ;;
  quit | stop) quit ;;
  remove) remove ;;
  py) shift && helper "$@" ;;
  help | -h | --help) usage ;;
  *)
    echo "Unknown command: ${1:-(none)}"
    echo
    usage
    exit 1
    ;;
esac
