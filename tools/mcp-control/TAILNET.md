# iPhone MCP over the built-in Tailscale endpoint

1. Keep sing-box as the active iOS VPN. In Settings → MCP, enable MCP Open and 内置 Tailscale. Restart the tunnel from sing-box to apply the change.
2. In Tools → Tailscale, open the authentication URL for `ios-mcp-tailnet` and sign into the Mac's tailnet. The tailnet policy must allow TCP from the Mac to this node's MCP port (default 18101).
3. In Settings → MCP, share the pairing configuration under the Tailscale address privately with your Mac. Keep sing-box in the foreground. The JSON includes a control secret. Keep it out of chat, logs and Git.
4. In this directory, use Python 3.13+ with OpenSSL PSK support. Run the following with the paths to your private files.

```sh
python3 pair.py --pairing-file "$PAIRING_FILE" --private-dir "$PRIVATE_DIR"
python3 control.py --config "$PRIVATE_DIR/host.private.json" call app_status
python3 control.py --config "$PRIVATE_DIR/host.private.json" call dashboard_get
```

The generated MCP configuration uses the existing LAN TLS transport over the node's tailnet IP. The dedicated node has its own login state. Only TCP to the loopback MCP port passes its sing-box routing rules. The original subscription is unchanged. MCP Open also enables paired LAN access. Switching to another app pauses the listener. To inspect a connection, reproduce the problem, return to sing-box, then read the available logs.

Turning off MCP Open closes the listener immediately. To remove the dedicated endpoint from the running tunnel, disable 内置 Tailscale and restart the tunnel in sing-box. Log out of the dedicated node before disabling it if you want to clear its login.

## Local verification

From this directory on macOS, run the Swift assertions and validate the resulting fixture with a sing-box build including Tailscale.

```sh
work=$(mktemp -d)
swiftc ../../Library/Network/MCPTailnet.swift tests/Tailnet.swift -o "$work/test"
"$work/test" > "$work/config.json"
sing-box check -c "$work/config.json"
python3 -m unittest test_control test_lan
```

## Check another app while sing-box runs in the background

Start this command with sing-box in the foreground and the local tunnel connected. After the request starts, switch to the other app and reproduce the connection problem.

```sh
python3 control.py --config "$PRIVATE_DIR/host.private.json" call diagnostics_capture --params '{"seconds":20,"limit":100}'
```

The request samples the local tunnel once per second and returns counts plus a bounded final connection list. It includes active connections and recently closed connections within the requested window. Connection metadata may be sensitive. Keep it private. iOS controls how long the app can finish a pending request. The server rejects new requests while backgrounded. If interrupted, return to the app and read recent history with the following command.

```sh
python3 control.py --config "$PRIVATE_DIR/host.private.json" call diagnostics_capture --params '{"seconds":0,"lookback":120,"limit":100}'
```

Use 0–20 seconds for capture and 0–300 seconds for lookback. History is bounded by core retention, traffic volume and tunnel restarts. A search string filters by domain, destination, rule or outbound. IP-only flows can lack a domain.

For the physical smoke test, unlock the device, start WDA with a local forward on port 18121, and connect the tunnel. The script activates sing-box, starts capture, returns to the Home Screen, verifies completion and refusal of new commands, then reopens sing-box and checks history.

```sh
python3 check_background.py --config "$PRIVATE_DIR/host.private.json" --wda-port 18121
```
