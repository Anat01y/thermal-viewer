# AI agents: monitoring temperatures over MCP

The iOS / iPadOS app has a built-in [Model Context Protocol](https://modelcontextprotocol.io) server. An AI agent on the
same network can use it to:
- read live temperatures and the thermal image;
- set up threshold warnings;
- be notified when a warning triggers or clears, when the camera is unplugged, and when the app leaves the screen.

Any MCP client works: Claude Code, Claude Desktop, VS Code, Cursor, custom agents, and so on. Agents and automations
that don't speak MCP can still receive events through webhooks.

The macOS app compiles the same server, but doesn't start it yet.

## Turning it on

1. In the app, go to **Settings → AI assistants (MCP)** and turn on **Allow AI assistants on this network**.
2. Allow **Local Network** access when iOS asks. Also allow **Notifications**, which carry warning notifications on the
   device.
3. Settings shows the address, for example `http://192.168.1.20:8765/mcp`.

The first time an agent connects, the app asks **Allow AI assistant?**, showing the agent's name and IP address:
- **Allow** lets it in until the app restarts.
- **Always allow** remembers it. You can remove it later in Settings → Always allowed.
- **Deny** refuses it and blocks every connection from that computer for one minute.

When the app isn't on screen (for example in its floating window), the question comes as a notification with the same
three buttons.

There is no token. A session is created only after approval, and it is bound to the client's IP address. Requests that
carry an `Origin` header (that is, from browsers) are refused.

There are also limits:
- 12 connections per address, 48 in all;
- at most 2 approval questions waiting per address, 5 in all;
- slow requests time out after 10 s, and idle connections after 30 s.

Only enable this on a network you trust.

## Connecting an agent

**Claude Code**

```sh
claude mcp add --transport http thermal http://<device-ip>:8765/mcp
```

**Clients that take a JSON config with a Streamable HTTP server**

The key may be `mcpServers` or `servers`, depending on the client:

```json
{ "mcpServers": { "thermal": { "type": "http", "url": "http://<device-ip>:8765/mcp" } } }
```

**Clients that only run local (stdio) servers**

Use the bridge, a single Python 3 script with no dependencies:

```json
{ "mcpServers": { "thermal": { "command": "python3",
  "args": ["/path/to/thermal-viewer/tools/thermal_mcp_bridge.py", "--url", "http://<device-ip>:8765/mcp"] } } }
```

### Protocol details

- **Transport:** MCP Streamable HTTP. POST takes JSON-RPC, and GET opens a server-sent-events stream for
  notifications. DELETE ends the session.
- **Protocol versions:** 2025-11-25, 2025-06-18, 2025-03-26 and 2024-11-05.
- **Responses:** plain `application/json`.

## Tools

Temperatures are object temperatures in °C. They are computed with the measurement settings shown by
`get_status` (emissivity, reflected temperature, distance and so on).

Image coordinates are normalised: `x` and `y` run from 0 to 1, with the origin at the top left of the displayed image.
`get_snapshot` shows that image.

| Tool | What it does |
|---|---|
| `get_status` | Camera connection, whether frames are arriving, frame rate, correction mode, temperature range (normal −20…150 °C or high 100…650 °C), measurement settings, number of warnings. |
| `get_temperature` | Hottest, coldest and centre temperatures with their positions, the user's measurement rules, and optionally a point (`x`, `y`) or an area (`x`, `y`, `x2`, `y2`). |
| `get_snapshot` | The current thermal image as a PNG (false colour, without overlays) plus the readings. `max_size`: longest side in pixels, default 480. |
| `get_history` | Hottest, coldest and centre temperatures, sampled once a second, over the last `seconds` (up to 1 hour). |
| `set_warning` | Creates a warning, or updates the one with `id`. See below. |
| `list_warnings` / `delete_warning` | Lists warnings with their state and last value, or deletes one (`id`, or `"all"`). |
| `set_webhook` / `list_webhooks` / `delete_webhook` | Webhooks that receive every event (see "Getting notified"). |
| `get_events` | Events after sequence number `since`. |
| `wait_for_event` | Waits up to `timeout_seconds` (default 60, max 600) for the next event and returns it. |

**Resources:**
- `thermal://temperature`, `thermal://warnings` and `thermal://events`, all JSON.
- All three support `resources/subscribe`; the server then sends `notifications/resources/updated`.

### Warnings

`set_warning` takes these arguments:

| Argument | Values |
|---|---|
| `name` | Short text shown to the user, e.g. "Kettle boiling". |
| `metric` | `max`, `min` or `centre` of the whole image; `point` (needs `x`, `y`); `area_max`, `area_min` or `area_avg` (a box from `x`, `y` to `x2`, `y2`). |
| `condition` | `above` or `below`. |
| `threshold_c` | The threshold, in °C. |
| `hysteresis_c` | Default 2. The warning clears only once the value is back past the threshold by this much. |
| `for_seconds` | Default 0. The condition must hold this long before the warning triggers. |
| `enabled` | Default true. |
| `notify_device` | Default true: also show a notification on the device. |

A warning triggers once, then clears, and can then trigger again. Changing a warning resets its state.

Limits: 50 warnings and 10 webhooks. Both lists persist across app restarts, and the user can delete them in Settings.

## Getting notified

MCP gives a server no single way to wake an agent that is idle; each client decides what to do with messages from the
server. So every event is delivered in all of these ways at once, and an agent uses whichever suits it:

| Route | How | Good for |
|---|---|---|
| **Webhook** | `set_webhook {"url": "https://…"}`. The device POSTs each event as JSON and retries up to 3 times. | Agents and automations that receive HTTP: agent frameworks, n8n, Home Assistant, Slack/Discord incoming webhooks, ntfy. Works even while the agent is idle or disconnected. |
| **`wait_for_event`** | Call it in a loop and pass the last `seq` you saw as `since`. It returns as soon as something happens. | Any MCP agent, while it is actively monitoring. |
| **MCP notification stream** | The GET stream carries `notifications/message` (with the event as `data`) and `notifications/resources/updated`. | Clients that show server notifications. |
| **Bridge, Claude Code channels** | `tools/thermal_mcp_bridge.py` turns events into `notifications/claude/channel`, so they appear in a running Claude Code session as messages. Start Claude Code with `claude --dangerously-load-development-channels server:thermal` (research preview). | Claude Code sessions. |

`get_events` with `since` catches up on anything missed. The server keeps the last 500 events in memory.

Sequence numbers keep counting across app restarts, so a stored `since` stays valid. If some events are no longer
kept, or `since` is ahead of the counter, the reply has a `note` saying so.

### Events

| `type` | When |
|---|---|
| `warning_triggered` | A warning's condition was met (for `for_seconds`). Includes `value_c` and `threshold_c`. |
| `warning_cleared` | The value went back past the threshold by `hysteresis_c`. |
| `camera_disconnected` | The camera was unplugged. Warnings are not evaluated until it is back. |
| `camera_connected` | The camera was plugged in. Monitoring starts when frames arrive. |
| `app_paused` | The app left the screen. Monitoring, tool calls and events pause until it is opened again. The app keeps running for a few seconds, so this event is delivered. |
| `app_terminating` | The app is quitting. |
| `server_stopping` | The user turned off AI access. |
| `monitoring_stopped` | No frames for 3 s for any other reason. |
| `monitoring_resumed` | Frames are arriving again, after any of the stops above. |

Monitoring runs only while the app is on screen or in its floating window (Picture in Picture). Keep the app open, or
open the floating window from the button next to the view menu, for long watches. If iOS ends the app while it is
suspended in the background, no further event is possible. `app_paused` was already sent when it left the screen.

### Webhook payload

```json
{
  "seq": 4, "time": "2026-12-22T14:29:59.804Z", "type": "warning_triggered",
  "warning_id": "9960cc68", "name": "Kettle", "value_c": 98.6, "threshold_c": 95,
  "message": "Kettle: max is 98.6 °C, above 95.0 °C",
  "text": "…same as message…", "content": "…same as message…", "title": "Thermal: Kettle",
  "source": "thermal-viewer"
}
```

Each POST sends these headers:
- `Content-Type: application/json`
- `X-Thermal-Event: <type>`
- with a `secret`: `X-Thermal-Signature: sha256=<hex HMAC-SHA256 of the body>`

A test event (`webhook_test`) is sent when a webhook is registered; pass `"test": false` to skip it. Plain `http://` is
accepted for local-network addresses. Use `https://` for anything else.

Verifying the signature (Python):

```python
import hmac, hashlib
ok = hmac.compare_digest(request.headers["X-Thermal-Signature"],
                         "sha256=" + hmac.new(secret.encode(), body, hashlib.sha256).hexdigest())
```

## Without an MCP client

The bridge also works as a command-line tool:

```sh
# One line per event (add --log events.log to keep them)
python3 tools/thermal_mcp_bridge.py --url http://<device-ip>:8765/mcp --watch
# One tool call
python3 tools/thermal_mcp_bridge.py --url http://<device-ip>:8765/mcp --call get_temperature '{}'
```

You can also use raw HTTP:

```sh
U=http://<device-ip>:8765/mcp
# Initialize (approve on the device), then read the session id from the response headers
curl -si $U -H 'Content-Type: application/json' -d '{"jsonrpc":"2.0","id":1,"method":"initialize",
  "params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"my-agent","version":"1"}}}'
# Call a tool
curl -s $U -H 'Content-Type: application/json' -H "Mcp-Session-Id: <id>" -d '{"jsonrpc":"2.0","id":2,
  "method":"tools/call","params":{"name":"get_temperature","arguments":{}}}'
```

## Example: watch a kettle

1. `get_snapshot`: find the kettle in the image, e.g. around x 0.4–0.6, y 0.3–0.6.
2. `set_warning {"name": "Kettle boiling", "metric": "area_max", "x": 0.4, "y": 0.3, "x2": 0.6, "y2": 0.6,
   "condition": "above", "threshold_c": 95, "for_seconds": 2}`
3. Wait in one of these ways:
   - `set_webhook {"url": "<your endpoint>", "events": ["warning_triggered", "camera_disconnected", "app_paused"]}`
   - call `wait_for_event` in a loop.
4. When `warning_triggered` arrives, tell the user. Delete the warning when it is no longer needed.
