# Set up Paseo Watch

[Overview](../README.md) · [Voice setup](voice.md#gateway-settings)

You need an Apple Watch running watchOS 10 or later, a Mac with Xcode to sign the app, and a running Paseo daemon with Node.js 22 on each computer. The gateway has no npm dependencies.

The Watch sends HTTPS requests to the gateway. The gateway communicates with the local Paseo daemon over WebSocket. This avoids the [watchOS networking restrictions](https://developer.apple.com/documentation/technotes/tn3135-low-level-networking-on-watchos) on a direct WebSocket connection.

## 1. Prepare the gateway

Run these commands on each computer. Create a separate token once per computer. Anyone with the token and access to the gateway can read chats, request interpretations and submit actions.

```sh
install -d -m 700 "$HOME/.paseo"
(umask 077; set -C; openssl rand -hex 32 > "$HOME/.paseo/watch-gateway-token")
```

For each launch, load the token and choose a connection method below. Set the optional [voice variables](voice.md#gateway-settings) before starting Node.

```sh
export PASEO_GATEWAY_TOKEN="$(cat "$HOME/.paseo/watch-gateway-token")"
```

By default, the gateway looks for the owner socket in `~/.paseo/paseo.pid`. Otherwise it reads `~/.paseo/local-credential` and connects to `ws://127.0.0.1:6767/ws`. Use `PASEO_DAEMON_URL` or `PASEO_DAEMON_PASSWORD` to override the daemon connection. Keep the daemon private.

## 2. Connect over HTTPS

### Private VPN

Use a certificate that covers the computer's VPN address. Set `PASEO_GATEWAY_HOST` to that address and `PASEO_GATEWAY_PEM` to a file containing the certificate and private key. Restrict the file to the gateway user. Without a PEM file the gateway uses HTTP.

Run `node Gateway/server.mjs` from the repository root. The default port is 6789. Set `PASEO_GATEWAY_PORT` to change it. Use the private HTTPS URL and port on the Watch.

Keep the paired iPhone nearby and connected to the VPN. Check the route on a physical Watch. Direct Watch Wi-Fi and cellular connections may have no route to the private host.

### Optional public tunnel

A public tunnel makes the gateway reachable from the internet. Keep voice interpretation on a private gateway. To use a tunnel, leave the gateway on its default loopback listener and run `node Gateway/server.mjs`. Forward only `http://127.0.0.1:6789` using [Tailscale Funnel](https://tailscale.com/docs/reference/tailscale-cli/funnel) (`tailscale funnel 6789`) or a [Cloudflare Tunnel](https://developers.cloudflare.com/tunnel/get-started/). Use the final HTTPS URL. The Watch rejects redirects.

## 3. Configure the Watch

1. Open `PaseoWatch.xcodeproj`. Select a signing team for both PaseoWatch and PaseoWatchWidget. If you need a unique bundle ID, append `.widget` to the app ID for the extension.
2. Duplicate the PaseoWatch scheme as **PaseoWatch Local**. Leave **Shared** unchecked. Under **Edit Scheme → Run → Arguments → Environment Variables**, add the settings for each gateway. Keep the scheme and signing changes out of Git.
3. Select the paired Watch and run the app. Valid settings are saved separately in Keychain. Tap **PC** or **Mac** below the active chats to view a computer. If either computer goes offline, the other keeps working.
4. Optionally add the Paseo complication to a compatible watch face. Circular, corner, inline and rectangular layouts are available. The rectangular widget also works in Smart Stack.

| Setting | PC | Optional Mac |
| --- | --- | --- |
| Final HTTPS URL | `PASEO_WATCH_GATEWAY_URL` | `PASEO_WATCH_MAC_URL` |
| Gateway token | `PASEO_WATCH_GATEWAY_TOKEN` | `PASEO_WATCH_MAC_TOKEN` |
| Self-signed leaf certificate | `PASEO_WATCH_GATEWAY_CERT` | `PASEO_WATCH_MAC_CERT` |

For a self-signed certificate, use the **public leaf** only. Run `openssl x509 -in cert.pem -outform DER | openssl base64 -A`. Provision it again when renewing. The Watch checks the host and the pinned certificate.

If a pinned certificate fails with `-1200`, check the Watch app's local Info.plist. In `NSAppTransportSecurity → NSExceptionDomains`, set `NSExceptionAllowsInsecureHTTPLoads` to `YES` only for each affected private address without its port. The pinned client still requires HTTPS. Keep this device-specific file out of Git.

## Optional macOS login job

The following example uses the loopback listener. For a VPN, set the private host and PEM file in the local launcher. Include any voice variables you use. Make sure the daemon is running and the token file exists before loading the job.

Save the following as `~/Library/LaunchAgents/org.paseowatch.gateway.plist`. Replace `<your-user>`, the checkout path, and the Node binary path with your own values. Find the binary path with `command -v node`. The job reads the existing token file and starts at login.

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>org.paseowatch.gateway</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/sh</string>
        <string>-c</string>
        <string>token=$(cat "$HOME/.paseo/watch-gateway-token") || exit 1
export PASEO_GATEWAY_TOKEN="$token"
exec "/path/to/node" "/Users/&lt;your-user&gt;/path/to/paseo-watch/Gateway/server.mjs"</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
</dict>
</plist>
```

```sh
launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/org.paseowatch.gateway.plist"
```

## Gateway safeguards

The gateway requires a Bearer token of at least 16 characters, compares token digests in constant time and returns `Cache-Control: no-store`. Use a random token and keep it out of shared Xcode schemes, logs and source control.
