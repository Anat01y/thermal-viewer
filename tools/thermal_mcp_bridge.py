#!/usr/bin/env python3
"""Bridge between Claude Code (or any stdio MCP client) and the Thermal Viewer app's MCP server on the phone.

The app serves MCP over HTTP on the local network. Claude Code pushes server events into a session ("channels") only
for stdio servers, so this bridge runs locally: it passes every tool call through to the phone and turns the phone's
warning events into `notifications/claude/channel` messages, which arrive in the session as they happen.

  Claude Code, project .mcp.json:
    {"mcpServers": {"thermal": {"command": "python3",
                                "args": ["tools/thermal_mcp_bridge.py", "--url", "http://<phone>:8765/mcp"]}}}
  then start it with events enabled (research preview):
    claude --dangerously-load-development-channels server:thermal

  Watch events in a terminal (one line per event):
    python3 tools/thermal_mcp_bridge.py --url http://<phone>:8765/mcp --watch [--log events.log]

  One tool call:
    python3 tools/thermal_mcp_bridge.py --url ... --call get_temperature '{}'

The first connection from this computer shows an approval dialog in the app; choose "Always allow" to skip it later.
Only the Python standard library is used.
"""
import argparse
import datetime as dt
import http.client
import json
import sys
import threading
import time
import urllib.parse

CLIENT_INFO = {"name": "thermal-bridge", "title": "Thermal bridge (Claude Code)", "version": "1.0"}
PROTOCOL = "2025-06-18"


def now_iso():
    return dt.datetime.now().astimezone().isoformat(timespec="milliseconds")


def log(*a):
    print(*a, file=sys.stderr, flush=True)


class Phone:
    """MCP client for the app's Streamable HTTP endpoint."""

    def __init__(self, url):
        u = urllib.parse.urlparse(url)
        self.host, self.port, self.path = u.hostname, u.port or 80, u.path or "/mcp"
        self.sid = None
        self.lock = threading.Lock()
        self.session_lock = threading.Lock()   # one (re)connect at a time
        self.next_id = 1000
        self.last_seq = None                   # last event seen, to catch up after a reconnect

    def _request(self, method, body=None, timeout=30, accept="application/json, text/event-stream", stream=False, sid=None):
        c = http.client.HTTPConnection(self.host, self.port, timeout=timeout)
        h = {"Accept": accept, "MCP-Protocol-Version": PROTOCOL}
        if body is not None:
            h["Content-Type"] = "application/json"
        if sid:
            h["Mcp-Session-Id"] = sid
        c.request(method, self.path, body=json.dumps(body).encode() if body is not None else None, headers=h)
        r = c.getresponse()
        if stream:
            return c, r
        data = r.read()
        c.close()
        return r, data

    def connect(self, wait_message=None, give_up_after=None, stale=None):
        """Initializes a session; retries until the user answers the approval dialog in the app (or give_up_after
        seconds). With `stale`, does nothing if another thread already replaced that session."""
        with self.session_lock:
            if stale is not None and self.sid is not None and self.sid != stale:
                return None
            return self._connect(wait_message, give_up_after)

    def _connect(self, wait_message, give_up_after):
        deadline = time.time() + give_up_after if give_up_after else None
        while True:
            self.sid = None
            if deadline and time.time() > deadline:
                raise RuntimeError("could not connect to the phone (is the app open with AI assistants allowed, and "
                                   "was the connection approved?)")
            try:
                r, data = self._request("POST", {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
                    "protocolVersion": PROTOCOL, "capabilities": {}, "clientInfo": CLIENT_INFO}}, timeout=130)
            except OSError as e:
                if wait_message:
                    wait_message(f"phone not reachable ({e}); retrying")
                time.sleep(5)
                continue
            if r.status == 200:
                sid = r.getheader("Mcp-Session-Id")
                init = json.loads(data)["result"]
                self._request("POST", {"jsonrpc": "2.0", "method": "notifications/initialized"}, sid=sid)
                self.sid = sid
                return init
            msg = data.decode(errors="replace")
            try:
                msg = json.loads(data)["error"]["message"]
            except Exception:
                pass
            if wait_message:
                wait_message(f"not connected: {msg}")
            time.sleep(5 if r.status == 403 else 10)

    def rpc(self, method, params, timeout=30):
        """Sends a request; reconnects once if the app restarted (session gone)."""
        for attempt in (0, 1):
            with self.lock:
                self.next_id += 1
                rid = self.next_id
            sid = self.sid
            if sid is None:
                self.connect(give_up_after=30)
                sid = self.sid
            r, data = self._request("POST", {"jsonrpc": "2.0", "id": rid, "method": method, "params": params},
                                    timeout=timeout, sid=sid)
            if r.status == 404 and attempt == 0:
                self.connect(give_up_after=30, stale=sid)
                continue
            reply = json.loads(data)
            if "error" in reply:
                raise RuntimeError(reply["error"].get("message", "error"))
            return reply["result"]

    def events(self, on_event, on_status):
        """Reads the notification stream forever, reconnecting as needed. After a reconnect, events missed in
        between are fetched with get_events, so none is lost."""
        def deliver(ev):
            seq = ev.get("seq")
            if isinstance(seq, int):
                if self.last_seq is not None and seq <= self.last_seq:
                    return   # already delivered
                self.last_seq = seq
            on_event(ev)

        while True:
            try:
                sid = self.sid
                if not sid:
                    self.connect(on_status, stale=sid)
                    sid = self.sid
                c, r = self._request("GET", accept="text/event-stream", timeout=60, stream=True, sid=sid)
                if r.status == 404:
                    c.close()
                    self.connect(on_status, stale=sid)
                    continue
                if r.status != 200:
                    on_status(f"event stream refused ({r.status})")
                    c.close()
                    time.sleep(5)
                    continue
                on_status("listening for warning events")
                if self.last_seq is not None:
                    missed = self.rpc("tools/call", {"name": "get_events", "arguments": {"since": self.last_seq, "limit": 500}})
                    for item in missed.get("content", []):
                        if item.get("type") == "text":
                            for ev in json.loads(item["text"]).get("events", []):
                                deliver(ev)
                else:
                    status = self.rpc("tools/call", {"name": "get_status", "arguments": {}})
                    for item in status.get("content", []):
                        if item.get("type") == "text":
                            self.last_seq = json.loads(item["text"]).get("last_event_seq")
                data = []
                while True:
                    line = r.readline()   # HTTPResponse.readline undoes the chunked encoding
                    if not line:
                        raise OSError("stream closed")
                    line = line.decode().rstrip("\r\n")
                    if line.startswith("data:"):
                        data.append(line[5:].strip())
                    elif line == "" and data:
                        msg = json.loads("\n".join(data))
                        data = []
                        if msg.get("method") == "notifications/message":
                            ev = msg.get("params", {}).get("data")
                            if isinstance(ev, dict):
                                deliver(ev)
            except (OSError, ValueError, RuntimeError, http.client.HTTPException) as e:
                on_status(f"event stream lost ({e}); reconnecting")
                time.sleep(3)


def describe(ev, received):
    """One log line: receive time, the phone's event time, latency, message."""
    lat = ""
    try:
        t = dt.datetime.fromisoformat(ev["time"].replace("Z", "+00:00"))
        lat = f" latency={(received - t).total_seconds():.2f}s"
    except Exception:
        pass
    return f"{received.astimezone().isoformat(timespec='milliseconds')} EVENT seq={ev.get('seq')} {ev.get('type')} " \
           f"phone_time={ev.get('time')}{lat} :: {ev.get('message')}"


def watch(phone, logfile, then_calls):
    out = open(logfile, "a", buffering=1) if logfile else None

    def emit(line):
        print(line, flush=True)
        if out:
            out.write(line + "\n")

    def status(s):
        emit(f"{now_iso()} STATUS {s}")

    def event(ev):
        emit(describe(ev, dt.datetime.now(dt.timezone.utc)))

    status(f"connecting to {phone.host}:{phone.port} (approve in the app if asked)")
    phone.connect(status)
    status("connected")
    for name, args in then_calls:
        try:
            res = phone.rpc("tools/call", {"name": name, "arguments": json.loads(args)}, timeout=60)
            text = " ".join(c.get("text", "") for c in res.get("content", []) if c.get("type") == "text")
            emit(f"{now_iso()} CALL {name} -> {text}")
        except Exception as e:
            emit(f"{now_iso()} CALL {name} failed: {e}")
    phone.events(event, status)


def serve(phone, logfile):
    """stdio MCP server: passes requests to the phone, pushes events as channel notifications."""
    out_lock = threading.Lock()
    logf = open(logfile, "a", buffering=1) if logfile else None
    ready = threading.Event()
    state = {"init": None, "error": None}

    def send(msg):
        with out_lock:
            sys.stdout.write(json.dumps(msg, ensure_ascii=False) + "\n")
            sys.stdout.flush()

    def on_event(ev):
        received = dt.datetime.now(dt.timezone.utc)
        if logf:
            logf.write(describe(ev, received) + "\n")
        meta = {k: str(ev[k]) for k in ("type", "seq", "time", "name", "warning_id", "value_c", "threshold_c") if k in ev}
        send({"jsonrpc": "2.0", "method": "notifications/claude/channel",
              "params": {"content": ev.get("message", json.dumps(ev)), "meta": meta}})

    def background():
        try:
            state["init"] = phone.connect(lambda s: log("thermal-bridge:", s))
        except Exception as e:
            state["error"] = str(e)
        ready.set()
        phone.events(on_event, lambda s: log("thermal-bridge:", s))

    threading.Thread(target=background, daemon=True).start()

    def handle(msg):
        mid, method, params = msg.get("id"), msg.get("method"), msg.get("params") or {}
        if mid is None:
            return   # notifications from the client
        try:
            if method == "initialize":
                send({"jsonrpc": "2.0", "id": mid, "result": {
                    "protocolVersion": params.get("protocolVersion", PROTOCOL),
                    "capabilities": {"tools": {}, "resources": {}, "experimental": {"claude/channel": {}}},
                    "serverInfo": {"name": "thermal-bridge", "version": "1.0"},
                    "instructions": "Thermal camera on a phone (HIKMICRO P09 via the Thermal Viewer app). Use the tools to "
                                    "read temperatures and set warnings with set_warning. When a warning triggers or "
                                    "clears, a <channel source=\"thermal\"> message arrives in the conversation with the "
                                    "event; react to it (tell the user, check get_temperature or get_snapshot).",
                }})
                return
            if method == "ping":
                send({"jsonrpc": "2.0", "id": mid, "result": {}})
                return
            if not ready.wait(150) or state["init"] is None:
                raise RuntimeError("Not connected to the phone: is the app open with AI assistants allowed, and was the "
                                   "connection approved there?")
            timeout = 60
            if method == "tools/call" and params.get("name") == "wait_for_event":
                # The server's default wait is 60 s; allow for it plus the network.
                timeout = float((params.get("arguments") or {}).get("timeout_seconds") or 60) + 30
            send({"jsonrpc": "2.0", "id": mid, "result": phone.rpc(method, params, timeout=timeout)})
        except Exception as e:
            send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32603, "message": str(e)}})

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except ValueError:
            continue
        threading.Thread(target=handle, args=(msg,), daemon=True).start()


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--url", required=True, help="the app's MCP address, e.g. http://192.168.1.20:8765/mcp")
    ap.add_argument("--watch", action="store_true", help="print warning events, one line each, instead of serving MCP")
    ap.add_argument("--then-call", nargs=2, action="append", default=[], metavar=("TOOL", "JSON"),
                    help="with --watch: call a tool once connected (repeatable)")
    ap.add_argument("--call", nargs=2, metavar=("TOOL", "JSON"), help="call one tool and print the result")
    ap.add_argument("--log", help="append events (with receive time and latency) to this file")
    a = ap.parse_args()
    phone = Phone(a.url)
    if a.call:
        phone.connect(lambda s: log(s), give_up_after=150)
        print(json.dumps(phone.rpc("tools/call", {"name": a.call[0], "arguments": json.loads(a.call[1])}, timeout=650),
                         ensure_ascii=False, indent=1))
    elif a.watch:
        watch(phone, a.log, a.then_call)
    else:
        serve(phone, a.log)


if __name__ == "__main__":
    main()
