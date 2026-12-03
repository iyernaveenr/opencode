#!/usr/bin/env bash
#
# oc-phone.sh -- use your opencode sessions from a phone's browser on the same Wi-Fi.
#
# Starts a second opencode server from this from-source build, protected by a password you
# choose, and announces it on the Wi-Fi under a fixed name (opencode.local) that keeps
# working when this computer's address changes. It works on the same data as the desktop
# app (oc-desktop.sh), which is not touched and keeps running.
#
# The server runs from a separate checkout of this repo (PHONE_DIR) that also holds the
# built web page, so nothing is built inside the folder the desktop app is running from.
#
# Usage:  ./oc-phone.sh {start|quit|status|no-port|password|refresh|help}

# --- paths / config ---
REPO_DIR="$HOME/opencode"
SELF="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
PHONE_DIR="${OC_PHONE_DIR:-/media/nibu/ext4_data/opencode_v1_web}"
DATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/opencode"
# where the desktop dev build keeps its window state (open tabs, active tab)
DESKTOP_STATE_DIR="${OC_PHONE_DESKTOP_STATE:-$HOME/.config/ai.opencode.desktop.dev}"
RUN_DIR="${OC_PHONE_STATE:-$HOME/.local/state/oc-phone}"
PASSWORD_FILE="$RUN_DIR/password"
PID_FILE="$RUN_DIR/server.pid"
PORT_FILE="$RUN_DIR/server.port"
LOG_FILE="$RUN_DIR/server.log"
# phones find the server as NAME.local; that ending is the one phones look up on the Wi-Fi itself
NAME="${OC_PHONE_NAME:-opencode}"
UI_MAP="$PHONE_DIR/packages/opencode/node_modules/opencode-web-ui.gen.ts"
LANDING="$PHONE_DIR/packages/app/dist/oc-phone.js"

# make sure bun is findable even from a non-login shell
export PATH="$HOME/.bun/bin:$PATH"

log() { echo "[oc-phone] $*"; }

usage() {
  cat <<'USAGE'
oc-phone.sh -- use your opencode sessions from a phone's browser on the same Wi-Fi.

Usage:
  ./oc-phone.sh start      Start the phone server (asks you to choose a password the
                           first time) and print the address to open on the phone.
  ./oc-phone.sh quit       Stop the phone server.
  ./oc-phone.sh status     Show whether it is running, and its address.
  ./oc-phone.sh no-port    Make the address work without a port (asks for your password
                           once), then restart the phone server.
  ./oc-phone.sh password   Choose a new password (used from the next start).
  ./oc-phone.sh refresh    Rebuild the phone copy after this build changed.
  ./oc-phone.sh help       Show this help.

Notes:
  * On the phone: open http://opencode.local (the name follows this computer when its
    address changes), user name "opencode", your password. Then use the browser's
    "Add to Home screen" and you never type it again.
  * It opens on the session that is active in the desktop app, with your project
    folders already added. Reload the page to see what the desktop has done since.
  * Without a port in the address the server must use port 80, which normal programs
    may not open until 'no-port' has been run once. Until then the address is
    http://opencode.local:4096. To undo it later:
      sudo rm /etc/sysctl.d/90-oc-phone.conf && sudo sysctl -w net.ipv4.ip_unprivileged_port_start=1024
  * Anyone on the same network can reach the port, but nothing works without the password.
  * Traffic is plain http: it is for your home Wi-Fi. If this computer joins another
    Wi-Fi while the phone server runs, it stops by itself.
  * It is a second opencode process on the same data as the desktop app: do not run the
    same session from the phone and the desktop at the same time.
USAGE
}

# this computer's current address on the network (only for display and for the name)
lan_ip() {
  local ip
  ip="$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -1)"
  [ -n "$ip" ] || ip="$(ip -4 -o addr show scope global | awk '{print $4}' | cut -d/ -f1 | head -1)"
  echo "$ip"
}

# Port 80 lets the phone leave the port out of the address; a normal program may open it
# only when the system allows low ports (see 'help').
pick_port() {
  if [ -n "${OC_PHONE_PORT:-}" ]; then
    echo "$OC_PHONE_PORT"
    return
  fi
  local floor
  floor="$(sysctl -n net.ipv4.ip_unprivileged_port_start 2>/dev/null || echo 1024)"
  if [ "$floor" -le 80 ] && ! ss -ltnH "sport = :80" | grep -q .; then echo 80; else echo 4096; fi
}

# http://NAME.local, with the port only when it is not the default one
url_for() {
  if [ "$2" = "80" ]; then echo "http://$1"; else echo "http://$1:$2"; fi
}

running() {
  [ -f "$PID_FILE" ] || return 1
  local pid
  pid="$(cat "$PID_FILE" 2>/dev/null)"
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null
}

phone_hint() {
  local id title
  id="$(grep -a -o 'ses_[A-Za-z0-9]*' "$LANDING" 2>/dev/null | head -1)"
  [ -n "$id" ] && title="$(sqlite3 -readonly "$DATA_DIR/opencode.db" "select title from session where id = '$id'" 2>/dev/null)"
  log "  The phone opens on the desktop's active session${title:+: $title}"
  log "  Your project folders are already added. Reload the page to see newer work."
}

# Writes dist/oc-phone.js, a small script the web page runs first. It adds the folders that
# hold sessions as projects (a fresh browser has none) and, when the app is opened at its
# root, goes to the session that is active in the desktop app.
# With a PID argument it stays until that process is gone and also: keeps the file current,
# keeps NAME.local pointing at this computer's current address, and stops the phone server
# when this computer joins a Wi-Fi other than the one it was started on.
landing() {
  python3 - "$DESKTOP_STATE_DIR" "$DATA_DIR/opencode.db" "$LANDING" "${1:-0}" "${2:-}" "${3:-}" <<'PY'
import glob, json, os, re, signal, sqlite3, subprocess, sys, time

state_dir, db_path, out, parent = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
announce, home_wifi = sys.argv[5], sys.argv[6]

LOGIC = r"""
;(function () {
  var state = window.__OC_PHONE__ || {}
  try {
    var key = "opencode.global.dat:server"
    var raw = localStorage.getItem(key)
    var store = raw ? JSON.parse(raw) : {}
    if (!store || typeof store !== "object" || Array.isArray(store)) store = {}
    if (!store.projects || typeof store.projects !== "object" || Array.isArray(store.projects)) store.projects = {}
    var local = Array.isArray(store.projects.local) ? store.projects.local : []
    var closed = (store.recentlyClosed && store.recentlyClosed.local) || []
    var wanted = state.projects || []
    var holds = {}
    ;(state.folders || wanted).forEach(function (dir) { holds[dir] = true })
    var count = local.length
    // The folder picker selects on tap, so a folder above the project is an easy mistake; it shows no sessions.
    local = local.filter(function (project) {
      var dir = project && project.worktree
      if (!dir || holds[dir]) return true
      var prefix = dir === "/" ? "/" : dir + "/"
      return !wanted.some(function (target) { return target.indexOf(prefix) === 0 })
    })
    var changed = local.length !== count
    wanted.forEach(function (dir) {
      if (local.some(function (project) { return project && project.worktree === dir })) return
      if (closed.indexOf(dir) !== -1) return
      local.push({ worktree: dir, expanded: true })
      changed = true
    })
    store.projects.local = local
    if (changed) localStorage.setItem(key, JSON.stringify(store))
  } catch (error) {}
  try {
    if (location.pathname === "/" && state.session) {
      var server = btoa(location.origin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=/g, "")
      history.replaceState(null, "", "/server/" + server + "/session/" + state.session + location.search + location.hash)
    }
  } catch (error) {}
  // The prompt box is marked autocomplete="off"; the browser passes that to the phone keyboard as
  // "no suggestions", and keyboards then hide their toolbar, which is where voice input lives.
  try {
    var pending = false
    var relax = function () {
      pending = false
      var boxes = document.querySelectorAll('[data-component="prompt-input"][autocomplete="off"]')
      for (var i = 0; i < boxes.length; i++) boxes[i].removeAttribute("autocomplete")
    }
    new MutationObserver(function () {
      if (pending) return
      pending = true
      requestAnimationFrame(relax)
    }).observe(document.documentElement, { childList: true, subtree: true })
  } catch (error) {}
})()
"""


def window_file():
    files = glob.glob(os.path.join(state_dir, "opencode.window.*.dat"))
    return max(files, key=os.path.getmtime) if files else None


def current():
    con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=5)
    try:
        session = None
        path = window_file()
        if path:
            try:
                recent = json.load(open(path)).get("tabs.recent")
                if isinstance(recent, str):
                    recent = json.loads(recent)
                match = re.search(r"/session/(ses_[A-Za-z0-9]+)$", (recent or {}).get("key") or "")
                if match and con.execute("select 1 from session where id = ? and time_archived is null", (match.group(1),)).fetchone():
                    session = match.group(1)
            except (OSError, ValueError, AttributeError):
                pass
        if session is None:
            row = con.execute("select id from session where parent_id is null and time_archived is null order by time_updated desc limit 1").fetchone()
            session = row[0] if row else None
        folders = [row[0] for row in con.execute("select directory from session where parent_id is null and time_archived is null group by directory order by max(time_updated) desc limit 200")]
        projects = folders[:3]
        if session:
            row = con.execute("select directory from session where id = ?", (session,)).fetchone()
            if row and row[0] not in projects:
                projects.insert(0, row[0])
        return {"session": session, "projects": projects, "folders": folders}
    finally:
        con.close()


def write(state):
    text = "window.__OC_PHONE__ = " + json.dumps(state) + LOGIC
    try:
        if open(out).read() == text:
            return
    except OSError:
        pass
    temp = f"{out}.{os.getpid()}.tmp"
    with open(temp, "w") as handle:
        handle.write(text)
    os.replace(temp, out)


if parent == 0:
    write(current())
    sys.exit(0)


def say(text):
    print("oc-phone: " + text, flush=True)


def run(*command):
    try:
        return subprocess.run(command, capture_output=True, text=True, timeout=5).stdout
    except (OSError, subprocess.SubprocessError):
        return ""


def address():
    match = re.search(r" src (\S+)", run("ip", "-4", "route", "get", "1.1.1.1"))
    return match.group(1) if match else None


class Announcer:
    """Keeps <name> (a .local name) pointing at this computer's current address, through Avahi."""

    def __init__(self, name):
        self.name, self.group, self.published, self.problem = name, None, None, None

    def update(self, ip):
        try:
            import dbus

            if self.group is not None and ip == self.published:
                # raises when Avahi was restarted and forgot the entry; 3 means another device has the name
                if int(self.group.GetState()) == 3 and self.problem != "taken":
                    self.problem = "taken"
                    say(f"the name {self.name} is already used by another device on this network")
                return
            if self.group is None:
                bus = dbus.SystemBus()
                server = dbus.Interface(bus.get_object("org.freedesktop.Avahi", "/"), "org.freedesktop.Avahi.Server")
                self.group = dbus.Interface(bus.get_object("org.freedesktop.Avahi", server.EntryGroupNew()), "org.freedesktop.Avahi.EntryGroup")
            else:
                self.group.Reset()
            if ip:
                # all interfaces, IPv4, and no reverse record: that one belongs to the computer's own name
                self.group.AddAddress(dbus.Int32(-1), dbus.Int32(0), dbus.UInt32(16), self.name, ip)
                self.group.Commit()
            self.published, self.problem = ip, None
            say(f"{self.name} -> {ip or 'nothing, no network right now'}")
        except Exception as error:  # dbus or Avahi missing, or Avahi restarted: start over on the next round
            self.group, self.published = None, None
            if self.problem != str(error):
                self.problem = str(error)
                say(f"cannot announce {self.name}: {str(error)[:160]}")


announcer = Announcer(announce) if announce else None
seen, checked, rounds = None, 0.0, 0
while True:
    try:
        os.kill(parent, 0)
    except OSError:
        break
    path = window_file()
    stamp = (path, os.path.getmtime(path)) if path else None
    if stamp != seen or time.time() - checked > 20:
        try:
            write(current())
            seen, checked = stamp, time.time()
        except (OSError, sqlite3.Error):
            pass
    if rounds % 3 == 0:
        if announcer:
            announcer.update(address())
        wifi = run("iwgetid", "-r").strip() if home_wifi else ""
        if wifi and wifi != home_wifi:
            say(f"this computer moved from Wi-Fi '{home_wifi}' to '{wifi}': stopping the phone server")
            os.killpg(os.getpgrp(), signal.SIGTERM)
    rounds += 1
    time.sleep(2)
PY
}

# The built page must load oc-phone.js before the app itself starts.
patch_index() {
  local index="$PHONE_DIR/packages/app/dist/index.html"
  grep -q 'src="/oc-phone.js"' "$index" 2>/dev/null && return 0
  python3 - "$index" <<'PY'
import sys

path = sys.argv[1]
html = open(path).read()
marker = '<script type="module"'
if marker not in html:
    sys.exit("no module script in " + path)
open(path, "w").write(html.replace(marker, '<script src="/oc-phone.js"></script>\n    ' + marker, 1))
PY
}

# The phone copy must be the same code as this build: older code must never open newer data.
in_sync() {
  local have
  have="$(git -C "$PHONE_DIR" rev-parse HEAD 2>/dev/null)" || return 1
  git -C "$REPO_DIR" diff --quiet "$have" HEAD -- packages 2>/dev/null && [ -s "$UI_MAP" ]
}

# A release build embeds the web page; from source the server needs this map to find it.
write_ui_map() {
  python3 - "$PHONE_DIR/packages/app/dist" "$UI_MAP" <<'PY'
import json, os, sys

dist, out = sys.argv[1], sys.argv[2]
files = sorted(
    os.path.relpath(os.path.join(root, name), dist).replace(os.sep, "/")
    for root, _dirs, names in os.walk(dist)
    for name in names
    if not name.endswith(".map")
)
if "index.html" not in files:
    sys.exit("no index.html in " + dist)
with open(out, "w") as handle:
    handle.write("// Generated by oc-phone.sh: where each built web page file is.\n")
    handle.write("export default " + json.dumps({name: os.path.join(dist, name) for name in files}, indent=1) + "\n")
print(len(files))
PY
}

choose_password() {
  if [ ! -t 0 ]; then
    log "No password is set yet. Run this in a terminal first:  $0 password"
    return 1
  fi
  local first second
  while true; do
    read -r -s -p "Choose a password for phone access (12 or more characters): " first
    echo
    if [ "${#first}" -lt 12 ]; then
      log "Too short."
      continue
    fi
    read -r -s -p "Type it again: " second
    echo
    [ "$first" = "$second" ] && break
    log "The two entries differ."
  done
  mkdir -p "$RUN_DIR" && chmod 700 "$RUN_DIR"
  (umask 077 && printf '%s' "$first" >"$PASSWORD_FILE")
  log "Password saved. A running phone server keeps the old one until 'quit' and 'start'."
}

refresh() {
  if running; then
    log "The phone server is running. Run 'quit' first."
    return 1
  fi
  local head count
  head="$(git -C "$REPO_DIR" rev-parse HEAD)" || return 1
  if [ ! -d "$PHONE_DIR/packages" ]; then
    if [ ! -d "$(dirname "$PHONE_DIR")" ]; then
      log "NOT refreshing: $(dirname "$PHONE_DIR") is missing. Open that drive in Files, then try again."
      return 1
    fi
    log "Creating the phone copy at $PHONE_DIR ..."
    git -C "$REPO_DIR" worktree add --detach "$PHONE_DIR" "$head" >/dev/null || return 1
  else
    git -C "$PHONE_DIR" checkout --quiet --detach "$head" || return 1
  fi
  log "Installing dependencies ..."
  if ! (cd "$PHONE_DIR" && bun install >/dev/null 2>&1); then
    log "bun install failed in $PHONE_DIR."
    return 1
  fi
  log "Building the web page (about half a minute) ..."
  if ! (cd "$PHONE_DIR/packages/app" && bun run build >/dev/null 2>&1); then
    log "The web page build failed in $PHONE_DIR/packages/app."
    return 1
  fi
  prepare_landing || return 1
  count="$(write_ui_map)" || return 1
  log "Phone copy now matches this build ($(git -C "$PHONE_DIR" rev-parse --short HEAD), $count web page files)."
}

# The landing file must exist and be listed in the map before the server starts.
prepare_landing() {
  if ! landing 0; then
    log "Could not read which session is active on the desktop."
    return 1
  fi
  patch_index
}

start() {
  mkdir -p "$RUN_DIR" && chmod 700 "$RUN_DIR"
  if running; then
    log "Already running (PID $(cat "$PID_FILE")). Run 'quit' first."
    return 0
  fi
  if [ ! -d "$PHONE_DIR/packages/opencode" ]; then
    log "NOT starting: the phone copy at $PHONE_DIR is missing."
    log "Open that drive in Files; if it is still missing, run 'refresh'."
    return 1
  fi
  if ! in_sync; then
    log "NOT starting: the phone copy is not the same code as this build. Run 'refresh' first."
    return 1
  fi
  if [ ! -s "$DATA_DIR/opencode.db" ]; then
    log "NOT starting: no opencode data at $DATA_DIR. Mount its drive (open it in Files), then try again."
    return 1
  fi
  if [ ! -s "$PASSWORD_FILE" ]; then
    choose_password || return 1
  fi
  local ip port bind probe announce wifi
  ip="$(lan_ip)"
  if [ -z "$ip" ]; then
    log "NOT starting: this computer has no network address right now."
    return 1
  fi
  port="$(pick_port)"
  if ss -ltnH "sport = :$port" | grep -q .; then
    log "NOT starting: port $port is already in use."
    return 1
  fi
  # All addresses, so the server stays reachable when the router hands out a new one.
  bind="${OC_PHONE_BIND:-0.0.0.0}"
  probe="$bind"
  announce="$NAME.local"
  wifi="$(iwgetid -r 2>/dev/null)"
  case "$bind" in
    0.0.0.0) probe=127.0.0.1 ;;
    127.* | localhost) announce="" wifi="" ;; # reachable from this computer only: nothing to announce
  esac
  prepare_landing || return 1
  if ! grep -q '"oc-phone.js"' "$UI_MAP"; then
    write_ui_map >/dev/null || return 1
  fi
  log "Starting the phone server ..."
  # setsid -> own session/process group so 'quit' can take down the whole tree
  # OPENCODE_DISABLE_CHANNEL_DB=1 -> the same opencode.db as the desktop app
  # 'updater' is the helper described at landing(); same group, and it never sees the password
  OPENCODE_SERVER_PASSWORD="$(cat "$PASSWORD_FILE")" setsid env -u GIT_PAGER -u GIT_EDITOR -u COPILOT_AGENT \
    OPENCODE_DISABLE_CHANNEL_DB=1 MODELS_DEV_API_JSON="$PHONE_DIR/packages/opencode/test/tool/fixtures/models-api.json" \
    bash -c 'env -u OPENCODE_SERVER_PASSWORD "$4" updater $$ "$5" "$6" & cd "$1" && exec bun run src/index.ts serve --hostname "$2" --port "$3"' \
    oc-phone "$PHONE_DIR/packages/opencode" "$bind" "$port" "$SELF" "$announce" "$wifi" \
    >"$LOG_FILE" 2>&1 </dev/null &
  echo $! >"$PID_FILE"
  echo "$port" >"$PORT_FILE"
  # Without the password the server answers 401; that is the sign it is up and protected.
  local i=0 code=""
  while [ "$i" -lt 90 ]; do
    running || break
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://$probe:$port/" 2>/dev/null)"
    [ "$code" = "401" ] && break
    sleep 1
    i=$((i + 1))
  done
  if [ "$code" != "401" ]; then
    log "It did not come up. Last lines of $LOG_FILE:"
    tail -n 8 "$LOG_FILE"
    stop_server >/dev/null 2>&1
    return 1
  fi
  log "Ready."
  where "$port" "$announce"
  log "  User name: opencode      Password: the one you chose"
  phone_hint
  if [ "$port" != "80" ] && [ -z "${OC_PHONE_PORT:-}" ]; then
    log "  To drop the ':$port' from the address, run once:  $0 no-port"
  fi
  log "  Stop it with:  $0 quit"
}

# Browsers leave the port out only for port 80, and the system reserves ports below 1024.
# This lowers that limit to 80 (kept across restarts of the computer), then restarts the server.
no_port() {
  local conf=/etc/sysctl.d/90-oc-phone.conf
  if [ "$(sysctl -n net.ipv4.ip_unprivileged_port_start 2>/dev/null || echo 1024)" -gt 80 ]; then
    log "This lets normal programs on this computer open port 80, so the address needs no port."
    log "It needs your password once (sudo)."
    echo "net.ipv4.ip_unprivileged_port_start=80" | sudo tee "$conf" >/dev/null && sudo sysctl -q -p "$conf"
    if [ "$(sysctl -n net.ipv4.ip_unprivileged_port_start 2>/dev/null || echo 1024)" -gt 80 ]; then
      log "Not changed; the address keeps its port."
      return 1
    fi
  else
    log "Port 80 is already allowed on this computer."
  fi
  if running; then stop_server; fi
  start
}

# the address lines shared by 'start' and 'status'
where() {
  local port="$1" name="$2" ip
  ip="$(lan_ip)"
  if [ -n "$name" ]; then
    log "  On your phone (same Wi-Fi) open:  $(url_for "$name" "$port")"
    log "  If the phone cannot find that name: $(url_for "${ip:-this computer}" "$port")"
  else
    log "  Reachable from this computer only:  $(url_for "${OC_PHONE_BIND:-127.0.0.1}" "$port")"
  fi
}

stop_server() {
  local pid pgid i=0
  [ -f "$PID_FILE" ] && pid="$(cat "$PID_FILE" 2>/dev/null)"
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    pgid="$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')"
    log "Stopping the phone server (PID $pid)..."
    if [ -n "$pgid" ]; then kill -TERM "-$pgid" 2>/dev/null; else kill -TERM "$pid" 2>/dev/null; fi
    while [ "$i" -lt 20 ] && kill -0 "$pid" 2>/dev/null; do sleep 0.5; i=$((i + 1)); done
    if kill -0 "$pid" 2>/dev/null; then
      log "Still alive -- forcing kill."
      if [ -n "$pgid" ]; then kill -KILL "-$pgid" 2>/dev/null; else kill -KILL "$pid" 2>/dev/null; fi
    fi
    log "Phone server stopped."
  else
    log "The phone server is not running."
  fi
  rm -f "$PID_FILE" "$PORT_FILE"
}

status() {
  if running; then
    local name="$NAME.local"
    case "${OC_PHONE_BIND:-}" in 127.* | localhost) name="" ;; esac
    log "Running (PID $(cat "$PID_FILE"))."
    where "$(cat "$PORT_FILE" 2>/dev/null || echo 4096)" "$name"
    phone_hint
  else
    log "Not running."
    grep -a 'oc-phone: this computer moved' "$LOG_FILE" 2>/dev/null | tail -n 1 | sed 's/^oc-phone: /[oc-phone]   Last time: /'
  fi
}

case "${1:-help}" in
  start) start ;;
  quit | stop) stop_server ;;
  status) status ;;
  no-port) no_port ;;
  password) choose_password ;;
  refresh) refresh ;;
  updater) landing "${2:-0}" "${3:-}" "${4:-}" ;;
  help | -h | --help) usage ;;
  *)
    echo "Unknown command: ${1:-(none)}"
    echo
    usage
    exit 1
    ;;
esac
