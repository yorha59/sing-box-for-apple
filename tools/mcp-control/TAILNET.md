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

The generated MCP configuration uses the existing LAN TLS transport over the node's tailnet IP. The dedicated node has its own login state. With the manual toggle, only TCP to the loopback MCP port passes its sing-box routing rules. The original subscription is unchanged. MCP Open also enables paired LAN access. Switching to another app pauses the listener. To inspect a connection, reproduce the problem, return to sing-box, then read the available logs.

Turning off MCP Open closes the listener immediately. To remove the dedicated endpoint from the running tunnel, disable 内置 Tailscale and restart the tunnel in sing-box. Log out of the dedicated node before disabling it if you want to clear its login.

## Use one remote subscription on custom iOS builds

Keep the original remote profile selected and enable MCP Open. In Settings → MCP, tap **使用远程规则**.
Review the subscription, MCP permission, individual WDA peers, remote subnets
and peer routing, then tap **确认启用**.
Restart the sing-box tunnel. Sign in to the dedicated Tailscale node if necessary.
No local profile or separate Tailscale VPN is needed.

The custom iOS tunnel fetches the same-origin HTTPS policy at startup, on a configuration
reload, and on a subscription refresh, including when the profile bytes are unchanged.
The subscription must use `https://<host>/<token>/singbox` without a query or fragment.
A policy-only refresh reconfigures the tunnel only when the effective rules change.
The stored subscription and start snapshot contain the original profile.
Only the remote subscription you approved can use the saved authorization.
No policy request is made by the manual switch alone, desktop builds or other clients.

The policy controls the embedded node, MCP routing and an optional list of individual
Tailscale IPv4 peers for WDA. The client intersects the remote list with the approved list.
Approve again to add a new peer or expand permissions. A removed peer loses access
on the next refresh. A failed policy fetch disables the extra endpoint for that refresh.
The base subscription remains usable. Disable **内置 Tailscale** and restart to revoke
the grant. Turning off MCP Open stops only the MCP listener.

Existing grants continue to fetch `ios-tailnet-v1.json` until the user approves
the new preview. Version 2 adds `subnetRoutes` and `routePeers` to the same policy.
The client accepts up to eight canonical, non-overlapping private IPv4 prefixes.
It routes only approved prefixes still listed by the server. The peer switch
separately enables outbound connections to known Tailscale peers.

These routes apply to TCP and UDP from named TUN inbounds. They require an
active route in the embedded Tailscale node. A remote subnet also needs an
approved subnet router and a tailnet policy that permits the requested traffic.
An overlapping local interface skips that subnet rule. Port 53 stays under
the subscription's DNS policy. The original subscription handles unmatched
traffic. These outbound routes grant no additional inbound access.

WDA has no sign-in. Launch a signed runner only for a test, bind it to
`127.0.0.1:8100`, verify that the LAN address refuses connections, then run the
tailnet check below. Stop the runner when finished. The policy does not start it.

## Build the custom iOS client

Pair the Apple fork's `dev` branch with the core fork's `testing` branch.
For a physical iOS device, set `APPLE_DIR` to the absolute path of the Apple
checkout and run the following in the core checkout before building SFI.

```sh
make lib_apple VERSION=1.15.0-beta.7 TARGET=ios/arm64 OUT="$APPLE_DIR/Frameworks"
```

The app sets `route_local_connections` on its dedicated endpoint so inbound
rules can check the original peer before connecting to loopback. When the
approved policy adds device routes, the app also sets
`preserve_screen_sharing_ports`. This preserves the source port for TUN UDP
traffic through that endpoint when both ports match and are in 5900–5902.
Both options default to off in the core. They belong only in the generated
tunnel configuration. The shared subscription and policy format stay unchanged.

## Local verification

From this directory on macOS, run the Swift assertions and validate the resulting fixture with a sing-box build including Tailscale.

```sh
work=$(mktemp -d)
swiftc ../../Library/Network/MCPTailnet.swift tests/Tailnet.swift -o "$work/test"
"$work/test" > "$work/config.json"
sing-box check -c "$work/config.json"
swiftc ../../Library/Network/{MCPTailnet,TailnetRules}.swift tests/RemoteTailnet.swift -o "$work/remote"
"$work/remote" > "$work/remote.json"
sing-box check -c "$work/remote.json"
swiftc ../../Library/Network/{MCPTailnet,TailnetRules}.swift tests/SubnetConsent.swift -o "$work/consent"
"$work/consent"
swiftc ../../Library/Network/MCPTailnet.swift tests/TailnetRoutes.swift -o "$work/routes"
"$work/routes" > "$work/routes.json"
sing-box check -c "$work/routes.json"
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

## Legacy local test profile for builds without remote rules

This creates a local snapshot of the current profile on a Build 18 phone. The
snapshot contains the original credentials. It does not modify or refresh the
subscription. Keep the phone's original profile for normal use.

Use a trusted Mac with Swift, Tailscale and the paired Python client. In
sing-box, keep the original profile active and the paired MCP listener in the
foreground. In this directory, run

```sh
python3 install_wda_profile.py --config "$PRIVATE_DIR/host.private.json"
```

The installer uses the Mac's current Tailscale IPv4 address. It asks the phone
to validate and store a separate local profile, then checks the stored content.
The rule accepts TCP from that single /32 to the node's loopback port 8100.
The existing MCP forwarding rule and catch-all rejection remain in place.
The normal built-in endpoint does not enable WDA by default.

1. Note the original profile and built-in Tailscale setting. Turn off the
   built-in toggle **before** selecting the local test profile. The snapshot
   supplies the same endpoint, tag and login state. Enabling both would
   duplicate the endpoint.
2. Stop the tunnel, select **MCP + WDA (local)** and start the tunnel.
3. Install a signed WebDriverAgentRunner using Xcode. Set the runner
   scheme's `USE_IP=127.0.0.1 USE_PORT=8100` and confirm the loopback
   address in the server log. Approve UI Automation on the device.
   Stop the Xcode test and use the independent launch below while on
   Wi-Fi or USB. Verify port 8100 is unavailable on the phone's LAN IP.
   WDA has no application-level authentication. Only run it during testing.
4. Verify `/status` and an actual WDA session using the phone's Tailscale
   IPv4 address. Check that a non-allowed path fails. Keep the runner alive.
   This route does not launch XCTest or forward Xcode device services.
5. For a cellular test, disconnect Wi-Fi while the tunnel stays up. Verify
   that the LAN address disappears, then issue a fresh WDA command via
   Tailscale. Restore Wi-Fi before ending the session.
6. To remove forwarding, stop the tunnel, switch to the original profile,
   restore its built-in toggle and start the tunnel. Stop the WDA runner.
   Turning off MCP Open alone does not revoke the separate WDA route.
   Regenerate the snapshot if the allowed Mac IP or the subscription changes.

### Independent launch on iOS 27.3 with Xcode 27.3

A Wi-Fi `xcodebuild test` session lost its WDA listener shortly after the
phone switched to cellular. Launching the installed runner with
`--no-activate` kept it available after both the launcher and the Wi-Fi
connection were gone. This was tested with the Appium WDA runner on an
unlocked iPhone. Use the installed runner's full bundle identifier
(ending in `.xctrunner`) and the paired device identifier.

```sh
test -n "$DEVICE" && test -n "$WDA_BUNDLE" || exit 1
env_json=$(python3 -c 'import json,sys; print(json.dumps(dict(USE_IP="127.0.0.1", USE_PORT="8100", WDA_PRODUCT_BUNDLE_IDENTIFIER=sys.argv[1])))' "$WDA_BUNDLE")
xcrun devicectl device process launch --device "$DEVICE" --no-activate \
  --terminate-existing --environment-variables "$env_json" "$WDA_BUNDLE"
```

With sing-box in the foreground and the Tailscale IPv4 pairing file, the same
background check can run without a USB or local port forward.

```sh
python3 check_background.py --config "$PRIVATE_DIR/host.private.json" --wda-tailnet
```
