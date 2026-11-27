# HTTP Debugger

**[Download](https://github.com/h-niknam/http-debugger/releases/latest)** · [Requirements](#requirements) · [Build from source](#build-and-run) · [Report a bug](https://github.com/h-niknam/http-debugger/issues)

A native Mac app for seeing and changing your app's network traffic. Its main feature is **Map Local: replace any API response your app receives with your own**, with no limits.

Point an iPhone, an Android phone, an Android emulator or an iOS Simulator at your Mac, click a request, edit the JSON, save. From then on your app gets your version instead of the server's. It can also send requests to another server, rewrite or block them, pause them at a breakpoint, and repeat them.

![Setting up an Android emulator, then changing a weather API response with HTTP Debugger](docs/demo.gif)

## Download

1. Download `HTTP-Debugger-<version>.zip` from the [latest release](https://github.com/h-niknam/http-debugger/releases/latest) and unzip it.
2. Move **HTTP Debugger** to your Applications folder and open it.
3. The first time, macOS blocks it because it isn't notarized by Apple. Go to **System Settings → Privacy & Security** and click **Open Anyway**. After that it opens normally.

Works on Apple Silicon and Intel Macs with macOS 14 or later.

## Features

- **One-click setup**
  - **Android emulator / USB phone:** HTTP Debugger sets the device's proxy over adb (no Wi-Fi or IP addresses), copies the certificate to the device and opens Settings, where you search “CA certificate”.
  - **Android over Wi-Fi:** scan a QR code. The phone opens a setup page served by your Mac.
  - **iOS Simulator:** the certificate is installed and trusted inside the simulator automatically.
  - **iPhone or iPad:** scan a QR code. Safari opens a setup page that installs the certificate as a profile, and a checklist on your Mac ticks itself off as you install it, trust it and set the Wi-Fi proxy. Apple only allows these settings on the device itself, so it takes a few taps once. No app changes needed.
  - **This Mac:** "Install and trust" with Touch ID.
- **Live checklists that check themselves:** HTTP Debugger sees when a device connects, downloads the certificate and trusts it. A test page (`https://httpdebugger.test`) proves HTTPS works.
- **Map Local editor:** opens with the real response already filled in. Change the status, headers or body. JSON is validated, and smart quotes are off so pasted JSON stays valid.
- **More rules, same editor** (right-click any request):
  - **Map Remote:** send requests to another server, like staging or `http://localhost:3000`. The path and query are kept.
  - **Rewrite:** set or remove headers, replace text in the body, or change the status, on requests or responses.
  - **Breakpoint:** pause a request or response, edit it by hand, then Continue or Abort. HTTP Debugger comes to the front when one hits.
  - **Block:** fail matching requests as if there were no internet, to test offline and error screens.
- **Repeat / Edit and Repeat** (⌘R / ⌥⌘R): send a request again, as is or edited. Rules apply.
- **HAR export and import** (⇧⌘E / ⌘O): share traffic with a teammate, or open their HAR and Map Local from it.
- **WebSockets:** messages sent and received show up in a Messages tab.
- **Copy as cURL** for any request.
- **Search everything** (⌘F, in the toolbar): finds text anywhere in URLs, headers, request and response bodies, and WebSocket messages. Case doesn't matter.
- **URL filter** (⌘L) at the bottom left of the request list. Every word must match; `-word` hides matches.
- **Only decrypt some hosts** (Settings, ⌘,): list hosts like `api.myapp.com`, `*.myapp.com` or `localhost:8443`. Only those are decrypted and shown; other HTTPS traffic passes through untouched. Leave out the port to match any port.
- **Fails safe:** if an app refuses the certificate, HTTP Debugger passes that host through untouched so the app keeps working, and shows how to fix it.
- **Cleans up after itself:** quitting removes the proxy from Android devices and restores the Mac's proxy settings, so nothing loses internet.
- **Rules are a plain JSON file** (`~/Library/Application Support/HTTPDebugger/rules.json`), easy to back up or share.

## Requirements

- macOS 14 or later; built and tested with Xcode 26 / Swift 6.2
- Android: the debug build of your app needs a network security config (the app shows it with a Copy button):

```xml
<!-- app/src/main/res/xml/network_security_config.xml -->
<network-security-config>
    <debug-overrides>
        <trust-anchors>
            <certificates src="user" />
            <certificates src="system" />
        </trust-anchors>
    </debug-overrides>
</network-security-config>
```

and `android:networkSecurityConfig="@xml/network_security_config"` on `<application>` in the manifest. `debug-overrides` only applies to debug builds.

## Build and run

```bash
./scripts/build-app.sh
```

```bash
open "build/HTTP Debugger.app"
```

During development you can also run `swift run HTTPDebugger`.

Run the tests:

```bash
swift test
```

### Headless proxy (CI and scripts)

```bash
swift run httpdebugger-proxy --port 9988 --rules rules.json
```

## Sharing with other Macs

- **Your own Macs:** `build-app.sh` makes an ad-hoc signed app. Copy it over, then the first time use System Settings → Privacy & Security → **Open Anyway**.
- **Anyone, with no warnings:** you need an Apple Developer account ($99/year). Then:

```bash
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" ./scripts/release.sh
```

This signs the app with the hardened runtime, builds a DMG, notarizes it with Apple and staples the ticket. The one-time setup is described at the top of `scripts/release.sh`.

## How it works

```
Device ──(proxy setting)──► HTTP Debugger on your Mac (127.0.0.1:9988)
                               │
                               ├── matches a rule? ──► your response
                               └── otherwise ──────► the real server (shown in the list)
```

- `Sources/HTTPDebuggerCore`: the proxy engine (SwiftNIO), certificate authority (swift-certificates), rule matching, setup pages.
  - **HTTPS:** each `CONNECT` is answered, then the connection is upgraded to TLS with a certificate for that host, signed by your per-install root.
  - **Fallback:** hosts whose clients reject the certificate are tunneled untouched for 10 minutes.
- `Sources/HTTPDebuggerApp`: the SwiftUI app and the services that drive `adb`, `xcrun simctl`, `security` and `networksetup`.
- `Sources/httpdebugger-proxy`: a command-line version of the proxy.

## Security

- Every install creates **its own** root certificate. Its private key never leaves the Mac. It's stored in `~/Library/Application Support/HTTPDebugger/Certificate/` with owner-only permissions (`0600`). Moving it into the Keychain is planned once releases are Developer ID signed; ad-hoc builds would trigger a Keychain prompt after every rebuild.
- The proxy listens on `127.0.0.1` only. Wi-Fi mode is opt-in, and each new device must be approved in the app.
- System services that pin certificates (Apple domains) are never decrypted.
- Upstream requests never use a proxy, so they can't loop back into HTTP Debugger.

## Known limits (v0.1)

- **HTTP/1.1 only towards the device:** apps fall back automatically.
- **WebSockets** are shown, not edited. Compression (`permessage-deflate`) is turned off for them so every message is readable.
- **Rewrite and response breakpoints** read the whole response before sending it on, so streaming responses arrive all at once.
- **Large bodies:** only the first 5 MB of a body is shown; the full body is still forwarded.

## License

MIT. See [LICENSE](LICENSE). You can use, change and share it, including in commercial work.
