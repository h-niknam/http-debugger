import Foundation

/// Small mobile-friendly pages the proxy serves itself (setup, certificate, test).
enum SetupPages {
    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static let style = """
    <style>
    :root{color-scheme:light dark;--fg:#1d1d1f;--muted:#6e6e73;--card:#f5f5f7;--accent:#0a66ff;--ok:#1f8a4c}
    @media (prefers-color-scheme:dark){:root{--fg:#f5f5f7;--muted:#a1a1a6;--card:#1c1c1e;--accent:#4c8dff;--ok:#3ccf7a}}
    body{font:17px/1.5 -apple-system,system-ui,Roboto,sans-serif;margin:0;padding:24px 18px 48px;color:var(--fg);background:Canvas;max-width:560px;margin:auto}
    h1{font-size:26px;margin:8px 0 4px}p{margin:6px 0}.muted{color:var(--muted)}
    .card{background:var(--card);border-radius:14px;padding:16px 18px;margin:16px 0}
    .btn{display:block;text-align:center;background:var(--accent);color:#fff;text-decoration:none;font-weight:600;padding:14px;border-radius:12px;margin:12px 0}
    .btn.secondary{background:transparent;color:var(--accent);border:1.5px solid var(--accent)}
    ol{padding-left:22px}li{margin:8px 0}code{font:15px ui-monospace,Menlo,monospace;background:rgba(127,127,127,.15);padding:2px 6px;border-radius:6px}
    .big{font:600 22px ui-monospace,Menlo,monospace}.ok{color:var(--ok)}
    </style>
    """

    static func setupPage(proxyHost: String, port: Int, certificateName: String, isApple: Bool) -> String {
        isApple
            ? appleSetupPage(proxyHost: proxyHost, port: port, certificateName: certificateName)
            : androidSetupPage(proxyHost: proxyHost, port: port, certificateName: certificateName)
    }

    /// iPhone and iPad: the profile must be downloaded in Safari, installed, then fully trusted.
    static func appleSetupPage(proxyHost: String, port: Int, certificateName: String) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>HTTP Debugger setup</title>\(style)</head><body>
        <h1>HTTP Debugger setup</h1>
        <p class="muted">Follow these steps once on this iPhone or iPad. Use Safari: other browsers can't install profiles.</p>

        <div class="card">
          <p><b>1. Download the certificate</b></p>
          <a class="btn" href="/HTTPDebugger.mobileconfig">Download certificate</a>
          <p class="muted">Tap <b>Allow</b>, then <b>Close</b>.</p>
        </div>

        <div class="card">
          <p><b>2. Install it</b></p>
          <ol>
            <li>Open <b>Settings</b>. Tap <b>Profile Downloaded</b> near the top.</li>
            <li>Tap <b>Install</b>, enter your passcode, then <b>Install</b> again.</li>
          </ol>
        </div>

        <div class="card">
          <p><b>3. Trust it</b></p>
          <ol>
            <li>Settings → General → About → <b>Certificate Trust Settings</b> (at the bottom).</li>
            <li>Turn on “\(escape(certificateName))”, then tap <b>Continue</b>.</li>
          </ol>
          <p class="muted">Easy to miss: without this, HTTPS doesn't work.</p>
        </div>

        <div class="card">
          <p><b>4. Point Wi-Fi at your Mac</b></p>
          <ol>
            <li>Settings → Wi-Fi → tap ⓘ next to your network.</li>
            <li><b>Configure Proxy</b> → <b>Manual</b>, then <b>Save</b>.</li>
          </ol>
          <p>Server <span class="big">\(escape(proxyHost))</span></p>
          <p>Port <span class="big">\(port)</span></p>
          <p class="muted">Then allow this device in HTTP Debugger on your Mac.</p>
        </div>

        <div class="card">
          <p><b>5. Check it works</b></p>
          <a class="btn secondary" href="https://httpdebugger.test/">Test HTTPS</a>
          <p class="muted">Shows a green check when traffic goes through your Mac and the certificate is trusted.</p>
        </div>

        <p class="muted">When you're done: set Configure Proxy back to <b>Off</b>, and remove the profile in Settings → General → VPN &amp; Device Management.</p>
        <p class="muted">Not an iPhone? <a href="/setup?os=android">Android steps</a></p>
        </body></html>
        """
    }

    static func androidSetupPage(proxyHost: String, port: Int, certificateName: String) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>HTTP Debugger setup</title>\(style)</head><body>
        <h1>HTTP Debugger setup</h1>
        <p class="muted">Follow these steps once on this device. Using an iPhone or iPad? <a href="/setup?os=ios">iPhone steps</a></p>

        <div class="card">
          <p><b>1. Download the certificate</b></p>
          <a class="btn" href="/cert">Download certificate</a>
          <p class="muted">Android may say it can't install it from here. That's expected: the file is saved to Downloads.</p>
        </div>

        <div class="card">
          <p><b>2. Install it in Settings</b></p>
          <ol>
            <li>Open <b>Settings</b> and search for <b>CA certificate</b>.</li>
            <li>Tap <b>CA certificate</b>, then <b>Install anyway</b>.</li>
            <li>Pick <code>HTTPDebugger-CA.crt</code> from Downloads.</li>
          </ol>
          <p class="muted">It appears as “\(escape(certificateName))”.</p>
        </div>

        <div class="card">
          <p><b>3. Point Wi-Fi at your Mac</b></p>
          <ol>
            <li>Settings → Wi-Fi → long-press your network → <b>Modify</b>.</li>
            <li>Proxy: <b>Manual</b></li>
          </ol>
          <p>Hostname <span class="big">\(escape(proxyHost))</span></p>
          <p>Port <span class="big">\(port)</span></p>
          <p class="muted">Then approve this device in HTTP Debugger on your Mac.</p>
        </div>

        <div class="card">
          <p><b>4. Check it works</b></p>
          <a class="btn secondary" href="https://httpdebugger.test/">Test HTTPS</a>
          <p class="muted">Shows a green check when traffic goes through your Mac and the certificate is trusted.</p>
        </div>
        </body></html>
        """
    }

    static func testPage(isHTTPS: Bool) -> String {
        let body: String
        if isHTTPS {
            body = """
            <h1 class="ok">✓ Everything works</h1>
            <p>This device sends traffic through HTTP Debugger and trusts its certificate.</p>
            <p class="muted">Your own app also needs the debug network config. HTTP Debugger on your Mac has a copy button for it.</p>
            """
        } else {
            body = """
            <h1>Traffic reaches your Mac</h1>
            <p>The proxy works. Now check the certificate:</p>
            <a class="btn" href="https://httpdebugger.test/">Test HTTPS</a>
            <a class="btn secondary" href="/cert">Download certificate</a>
            """
        }
        return """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>HTTP Debugger test</title>\(style)</head><body>\(body)</body></html>
        """
    }

    static func needsApprovalPage(clientAddress: String) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>Approve this device</title>\(style)</head><body>
        <h1>Approve this device on your Mac</h1>
        <p>HTTP Debugger blocked <code>\(escape(clientAddress))</code> until you allow it. Open HTTP Debugger on your Mac and choose <b>Allow</b>, then reload.</p>
        </body></html>
        """
    }

    static func errorPage(title: String, message: String) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>\(escape(title))</title>\(style)</head><body>
        <h1>\(escape(title))</h1><p>\(escape(message))</p>
        <p class="muted">Sent by HTTP Debugger</p></body></html>
        """
    }
}
