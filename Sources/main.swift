import AppKit
import AVFoundation
import Security
@preconcurrency import Speech
import UniformTypeIdentifiers
import WebKit

// MARK: - Where things live

enum Store {
    static let folder: URL = {
        var base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Folio")
        #if TEST
        if let p = ProcessInfo.processInfo.environment["FOLIO_HOME"] { base = URL(fileURLWithPath: p) }
        #endif
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }()
    static var library: URL { folder.appendingPathComponent("library.json") }

    /// The saved library as JSON text. A file that cannot be read is set aside, never overwritten.
    static func load() -> String? {
        guard let data = try? Data(contentsOf: library) else { return nil }
        if (try? JSONSerialization.jsonObject(with: data)) is [String: Any] { return String(data: data, encoding: .utf8) }
        let aside = folder.appendingPathComponent("library-unreadable-\(Int(Date().timeIntervalSince1970)).json")
        try? FileManager.default.moveItem(at: library, to: aside)
        return nil
    }
    static func save(_ json: String) throws { try Data(json.utf8).write(to: library, options: .atomic) }
}

// MARK: - The Gemini key, in the Keychain

enum Key {
    private static let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                               kSecAttrService as String: "Folio Gemini key",
                                               kSecAttrAccount as String: "gemini"]
    static func read() -> String? {
        var q = query; q[kSecReturnData as String] = true
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    /// Known without opening the Keychain, so checking never brings up a prompt.
    static var isSet: Bool { UserDefaults.standard.bool(forKey: "hasKey") }
    @discardableResult static func write(_ value: String) -> Bool {
        SecItemDelete(query as CFDictionary)
        UserDefaults.standard.set(false, forKey: "hasKey")
        if value.isEmpty { return true }
        defer { UserDefaults.standard.set(read() != nil, forKey: "hasKey") }
        var q = query; q[kSecValueData as String] = Data(value.utf8)
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }
}

struct Problem: LocalizedError {
    let text: String
    init(_ t: String) { text = t }
    var errorDescription: String? { text }
}

enum Gemini {
    static var daily: Bool { UserDefaults.standard.object(forKey: "daily") as? Bool ?? true }
    static let defaultModel = "gemini-3-flash-preview"
    static var model: String {
        let m = UserDefaults.standard.string(forKey: "model") ?? ""
        return m.isEmpty ? defaultModel : m
    }

    static func ask(prompt: String, system: String, schema: String) async throws -> String {
        guard let key = Key.read(), !key.isEmpty else { throw Problem("NO_KEY") }
        var body: [String: Any] = ["contents": [["parts": [["text": prompt]]]],
                                   "systemInstruction": ["parts": [["text": system]]]]
        if let s = try? JSONSerialization.jsonObject(with: Data(schema.utf8)) {
            body["generationConfig"] = ["responseMimeType": "application/json", "responseSchema": s]
        }
        let name = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? defaultModel
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(name):generateContent") else { throw Problem("That model name isn't valid") }
        var req = URLRequest(url: url, timeoutInterval: 120)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        for attempt in 0..<3 {
            let data: Data, response: URLResponse
            do { (data, response) = try await URLSession.shared.data(for: req) }
            catch { throw Problem((error as? URLError)?.code == .notConnectedToInternet ? "You're offline" : "Could not reach Gemini") }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if code == 200 {
                let parts = (((json?["candidates"] as? [[String: Any]])?.first?["content"] as? [String: Any])?["parts"] as? [[String: Any]]) ?? []
                let text = parts.compactMap { $0["text"] as? String }.joined()
                if text.isEmpty { throw Problem("Gemini sent back an empty answer") }
                return text
            }
            if [429, 500, 503].contains(code), attempt < 2 {
                try await Task.sleep(for: .seconds(2 * (attempt + 1)))
                continue
            }
            switch code {
            case 400, 401, 403: throw Problem("Gemini refused the request. Check your key in Settings")
            case 404: throw Problem("Gemini has no model called \(model)")
            case 429: throw Problem("Gemini's limit is reached. Try again later")
            default: throw Problem("Gemini had a problem (\(code))")
            }
        }
        throw Problem("Could not reach Gemini")
    }
}

/// Downloads a publication's public feed as text.
enum Feed {
    static func get(_ link: String) async throws -> String {
        guard let url = URL(string: link), url.scheme == "https", url.host?.contains(".") == true else { throw Problem("That isn't a web feed") }
        var req = URLRequest(url: url, timeoutInterval: 25)
        req.setValue("Folio/1.1 (personal reader)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count < 8_000_000 else { throw Problem("The feed didn't open") }
        return String(decoding: data, as: UTF8.self)
    }
    private static let session = URLSession(configuration: .ephemeral)      // no cookies kept
}

// MARK: - Fonts: fetched once from Google Fonts, then kept for offline use

enum Fonts {
    static var file: URL { Store.folder.appendingPathComponent("fonts.css") }
    static func cached() -> String? { try? String(contentsOf: file, encoding: .utf8) }

    static func fetch() async -> String? {
        let link = "https://fonts.googleapis.com/css2?family=DM+Sans:ital,opsz,wght@0,9..40,400..700;1,9..40,400&family=JetBrains+Mono:wght@400..500&family=Newsreader:ital,opsz,wght@0,6..72,400..600;1,6..72,400&display=swap"
        var req = URLRequest(url: URL(string: link)!)
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: req), (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        let css = String(decoding: data, as: UTF8.self)
        var out = ""
        for block in css.components(separatedBy: "/* ") where block.hasPrefix("latin */") || block.hasPrefix("latin-ext */") {
            guard let a = block.range(of: "url("), let b = block.range(of: ")", range: a.upperBound..<block.endIndex),
                  let url = URL(string: String(block[a.upperBound..<b.lowerBound])), url.host == "fonts.gstatic.com",
                  let (font, r) = try? await URLSession.shared.data(from: url), (r as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            out += "/* " + block.replacingCharacters(in: a.upperBound..<b.lowerBound, with: "data:font/woff2;base64," + font.base64EncodedString())
        }
        guard !out.isEmpty else { return nil }
        try? out.write(to: file, atomically: true, encoding: .utf8)
        return out
    }
    static func script(_ css: String) -> String {
        "(()=>{const s=document.createElement('style');s.textContent=\(quoted(css));document.documentElement.append(s)})()"
    }
}

/// Text as a JavaScript string.
func quoted(_ s: String) -> String {
    let d = try! JSONSerialization.data(withJSONObject: [s])
    return String(String(decoding: d, as: UTF8.self).dropFirst().dropLast())
}

// MARK: - Voice

final class Voice: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?

    func start(text: @escaping @Sendable (String) -> Void, ended: @escaping @Sendable (String) -> Void) async throws {
        stop()
        let speech = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            SFSpeechRecognizer.requestAuthorization { @Sendable s in c.resume(returning: s == .authorized) }
        }
        guard speech, await AVCaptureDevice.requestAccess(for: .audio) else {
            throw Problem("Allow Folio under Microphone and Speech Recognition in System Settings")
        }
        guard let rec = SFSpeechRecognizer() ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")), rec.isAvailable else {
            throw Problem("Speech recognition isn't available right now")
        }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = true
        req.requiresOnDeviceRecognition = rec.supportsOnDeviceRecognition
        let input = engine.inputNode, format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw Problem("No microphone found") }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { @Sendable buffer, _ in req.append(buffer) }
        engine.prepare()
        do { try engine.start() } catch { input.removeTap(onBus: 0); throw Problem("Could not start the microphone") }
        request = req
        task = rec.recognitionTask(with: req) { @Sendable result, error in
            if let result { text(result.bestTranscription.formattedString) }
            if error != nil || result?.isFinal == true { ended(error != nil && result == nil ? "Didn't catch that. Try again or type it" : "") }
        }
    }

    func stop() {
        guard let request else { return }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        request.endAudio()
        task?.finish()
        self.request = nil
        task = nil
    }
}

// MARK: - Settings window

@MainActor final class SettingsWindow: NSObject {
    var saved: () -> Void = {}
    private var window: NSWindow?
    private let key = NSSecureTextField(), model = NSTextField(), note = NSTextField(wrappingLabelWithString: "")
    private let daily = NSButton(checkboxWithTitle: "Write me one new essay each morning", target: nil, action: nil)

    func show() {
        if window == nil { build() }
        key.stringValue = ""
        let has = Key.isSet
        daily.state = Gemini.daily ? .on : .off
        key.placeholderString = has ? "Saved. Paste a new key to replace it" : "Paste your Gemini API key"
        model.stringValue = Gemini.model
        note.stringValue = "New reads arrive without a key. It adds essays written for you, briefs, feedback on your thinking and speaking coaching. Google may charge for use. The key stays in this Mac's Keychain. Text you use with AI is sent to Google."
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(key)
    }

    private func build() {
        let save = NSButton(title: "Save", target: self, action: #selector(saveAll)); save.keyEquivalent = "\r"
        let remove = NSButton(title: "Remove Key", target: self, action: #selector(removeKey))
        let get = NSButton(title: "Get a Key…", target: self, action: #selector(getKey))
        let gap = NSView(); gap.setContentHuggingPriority(.init(1), for: .horizontal)
        let buttons = NSStackView(views: [get, remove, gap, save])
        note.font = .systemFont(ofSize: 11); note.textColor = .secondaryLabelColor
        let grid = NSGridView(views: [[NSTextField(labelWithString: "Gemini key"), key], [NSTextField(labelWithString: "Model"), model]])
        grid.rowSpacing = 10; grid.column(at: 0).xPlacement = .trailing; grid.rowAlignment = .firstBaseline
        let stack = NSStackView(views: [grid, daily, note, buttons])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 16
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        NSLayoutConstraint.activate([key.widthAnchor.constraint(equalToConstant: 320), model.widthAnchor.constraint(equalToConstant: 320),
                                     note.widthAnchor.constraint(equalTo: grid.widthAnchor), buttons.widthAnchor.constraint(equalTo: grid.widthAnchor)])
        let w = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Folio Settings"; w.contentView = stack; w.isReleasedWhenClosed = false
        w.setContentSize(stack.fittingSize); w.center()
        window = w
    }

    @objc private func saveAll() {
        let k = key.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !k.isEmpty, !Key.write(k) { note.stringValue = "The Keychain didn't accept the key. Please try again."; return }
        UserDefaults.standard.set(model.stringValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "model")
        UserDefaults.standard.set(daily.state == .on, forKey: "daily")
        window?.close()
        saved()
    }
    @objc private func removeKey() { Key.write(""); show() }
    @objc private func getKey() { NSWorkspace.shared.open(URL(string: "https://aistudio.google.com/apikey")!) }
}

// MARK: - App

@MainActor final class App: NSObject, NSApplicationDelegate, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandlerWithReply {
    var window: NSWindow!
    var web: WKWebView!
    let settings = SettingsWindow()
    let voice = Voice()
    var ready = false
    var waiting: [String] = []
    var focusTimer: Timer?
    var activity: NSObjectProtocol?

    func applicationDidFinishLaunching(_ n: Notification) {
        buildMenu()
        settings.saved = { [weak self] in self?.run("writeForToday()") }
        let conf = WKWebViewConfiguration()
        conf.websiteDataStore = .nonPersistent()          // everything worth keeping is in library.json
        conf.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "folio")
        web = WKWebView(frame: .zero, configuration: conf)
        web.navigationDelegate = self
        web.uiDelegate = self
        web.setValue(false, forKey: "drawsBackground")

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1240, height: 840),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "Folio"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 560, height: 560)
        window.contentView = web
        window.delegate = self
        paint(dark: true)
        window.center()
        #if !TEST
        window.setFrameAutosaveName("Folio")
        #endif
        load()
        #if TEST
        if let w = ProcessInfo.processInfo.environment["FOLIO_WIDTH"].flatMap(Double.init) { window.setContentSize(NSSize(width: w, height: 780)) }
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        #else
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        #endif
    }

    func load() {
        ready = false
        let scripts = web.configuration.userContentController
        scripts.removeAllUserScripts()
        scripts.addUserScript(WKUserScript(source: "window.__FOLIO_STATE__ = \(Store.load() ?? "null");", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        if let css = Fonts.cached() {
            scripts.addUserScript(WKUserScript(source: Fonts.script(css), injectionTime: .atDocumentStart, forMainFrameOnly: true))
        } else {
            Task { if let css = await Fonts.fetch() { run(Fonts.script(css)) } }
        }
        let page = Bundle.main.url(forResource: "index", withExtension: "html")!
        web.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
    }

    func run(_ js: String) {
        if ready { web.evaluateJavaScript(js + ";null") } else { waiting.append(js) }
    }

    func paint(dark: Bool) {
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.backgroundColor = dark ? NSColor(srgbRed: 5/255, green: 2/255, blue: 13/255, alpha: 1) : NSColor(srgbRed: 245/255, green: 242/255, blue: 244/255, alpha: 1)
    }

    // Closing the window keeps the focus timer going; the Dock icon brings the window back.
    func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows f: Bool) -> Bool { show(); return true }
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }
    func show() { window.makeKeyAndOrderFront(nil) }

    func application(_ app: NSApplication, open urls: [URL]) { urls.first.map(openText) }

    func openText(_ url: URL) {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 2_000_000,
              let text = (try? String(contentsOf: url, encoding: .utf8)) ?? (try? String(contentsOf: url, encoding: .isoLatin1)) else { NSSound.beep(); return }
        run("addRead(\(quoted(url.deletingPathExtension().lastPathComponent)), \(quoted(text)))")
        if window != nil { show() }
    }

    // MARK: Page

    func webView(_ w: WKWebView, didFinish nav: WKNavigation!) {
        ready = true
        waiting.forEach { run($0) }
        waiting = []
        #if TEST
        Task { await runTest() }
        #endif
    }
    func webViewWebContentProcessDidTerminate(_ w: WKWebView) { load() }

    func webView(_ w: WKWebView, decidePolicyFor a: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        if a.request.url?.isFileURL == true { return decisionHandler(.allow) }
        if a.navigationType == .linkActivated, let u = a.request.url, u.scheme == "https" { NSWorkspace.shared.open(u) }
        decisionHandler(.cancel)
    }

    func webView(_ w: WKWebView, runJavaScriptConfirmPanelWithMessage m: String, initiatedByFrame f: WKFrameInfo, completionHandler done: @escaping @MainActor (Bool) -> Void) {
        let a = NSAlert(); a.messageText = m
        a.addButton(withTitle: "Remove").hasDestructiveAction = true
        a.addButton(withTitle: "Cancel")
        a.beginSheetModal(for: window) { done($0 == .alertFirstButtonReturn) }
    }

    func userContentController(_ c: WKUserContentController, didReceive msg: WKScriptMessage, replyHandler reply: @escaping @MainActor (Any?, String?) -> Void) {
        guard let m = msg.body as? [String: Any], let op = m["op"] as? String else { return reply(nil, "Unknown request") }
        let text = { (k: String) in m[k] as? String ?? "" }
        switch op {
        case "save":
            do { try Store.save(text("state")); reply(true, nil) } catch { reply(nil, "Could not save") }
        case "theme": paint(dark: m["dark"] as? Bool ?? false); reply(true, nil)
        case "copy":
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text("text"), forType: .string)
            reply(true, nil)
        case "settings": settings.show(); reply(true, nil)
        case "timer": schedule(seconds: m["seconds"] as? Double ?? 0); reply(true, nil)
        case "gemini":
            Task {
                do { reply(try await Gemini.ask(prompt: text("prompt"), system: text("system"), schema: text("schema")), nil) }
                catch { reply(nil, error.localizedDescription) }
            }
        case "voiceStart":
            Task {
                do {
                    try await voice.start(text: { t in Task { @MainActor in self.run("onVoiceText(\(quoted(t)))") } },
                                          ended: { e in Task { @MainActor in self.run("onVoiceEnd(\(quoted(e)))") } })
                    reply(true, nil)
                } catch { reply(nil, error.localizedDescription) }
            }
        case "ai": reply(["key": Key.isSet, "daily": Gemini.daily], nil)
        case "feed":
            Task {
                do { reply(try await Feed.get(text("url")), nil) } catch { reply(nil, error.localizedDescription) }
            }
        case "voiceStop": voice.stop(); reply(true, nil)
        default: reply(nil, "Unknown request")
        }
    }

    /// Ends the focus hour on time, even with the window closed.
    func schedule(seconds: Double) {
        focusTimer?.invalidate(); focusTimer = nil
        if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
        guard seconds > 0 else { return }
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Focus timer")
        focusTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                NSSound(named: "Glass")?.play()
                NSApp.requestUserAttention(.informationalRequest)
                self?.run("tickTimer()")
            }
        }
    }

    // MARK: Menus

    func buildMenu() {
        let bar = NSMenu()
        func menu(_ title: String, _ items: [NSMenuItem]) {
            let m = NSMenu(title: title); items.forEach(m.addItem)
            let i = NSMenuItem(); i.submenu = m; bar.addItem(i)
            if title == "Window" { NSApp.windowsMenu = m }
        }
        func item(_ t: String, _ s: Selector?, _ k: String = "", _ mods: NSEvent.ModifierFlags = .command, js: String? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: js == nil ? s : #selector(runItem), keyEquivalent: k)
            i.keyEquivalentModifierMask = mods
            i.representedObject = js
            if js != nil { i.target = self }
            return i
        }
        let line = { NSMenuItem.separator() }
        menu("Folio", [item("About Folio", #selector(NSApplication.orderFrontStandardAboutPanel(_:))), line(),
                       item("Settings…", #selector(openSettings), ","), line(),
                       item("Hide Folio", #selector(NSApplication.hide(_:)), "h"),
                       item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]), line(),
                       item("Quit Folio", #selector(NSApplication.terminate(_:)), "q")])
        menu("File", [item("New Read…", nil, "n", js: "addRead('', '')"),
                      item("Open Text File…", #selector(chooseText), "o"), line(),
                      item("Export Saved Lines…", #selector(exportLines), "e"), line(),
                      item("Close Window", #selector(NSWindow.performClose(_:)), "w")])
        menu("Edit", [item("Undo", Selector(("undo:")), "z"), item("Redo", Selector(("redo:")), "z", [.command, .shift]), line(),
                      item("Cut", #selector(NSText.cut(_:)), "x"), item("Copy", #selector(NSText.copy(_:)), "c"),
                      item("Paste", #selector(NSText.paste(_:)), "v"), item("Select All", #selector(NSText.selectAll(_:)), "a")])
        menu("View", [item("Editorial Paper", nil, "p", [.command, .option], js: "setTheme('paper')"),
                      item("Stark Ink", nil, "i", [.command, .option], js: "setTheme('ink')"), line(),
                      item("Bigger Text", nil, "+", js: "setFontSize(Math.min(24, state.prefs.fontSize + 1))"),
                      item("Smaller Text", nil, "-", js: "setFontSize(Math.max(16, state.prefs.fontSize - 1))"), line(),
                      item("Show or Hide Sidebar", nil, "\\", js: "toggleRail()"),
                      item("Saved Lines Panel", nil, "l", js: "closeStudioMenu(); openHighlightsDrawer()"), line(),
                      item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control])])
        menu("Go", [item("Current Article", nil, "0", js: "closeStudioMenu(); closeHighlightsDrawer()"),
                    item("Shelf", nil, "2", js: "openStudioMenu('shelf')"),
                    item("Saved Lines", nil, "3", js: "openStudioMenu('highlights')"),
                    item("Progress", nil, "4", js: "openStudioMenu('progress')"),
                    item("Focus", nil, "5", js: "openStudioMenu('focus')"), line(),
                    item("Start or Pause Focus Timer", nil, "t", js: "toggleFocusTimer()")])
        menu("Window", [item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"), item("Zoom", #selector(NSWindow.performZoom(_:)))])
        NSApp.mainMenu = bar
    }

    @objc func runItem(_ i: NSMenuItem) { show(); if let js = i.representedObject as? String { run(js) } }
    @objc func openSettings() { settings.show() }
    @objc func chooseText() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.plainText, UTType(filenameExtension: "md") ?? .plainText]
        if p.runModal() == .OK, let u = p.url { openText(u) }
    }
    @objc func exportLines() {
        web.evaluateJavaScript("savedLinesMarkdown()") { out, _ in
            guard let md = out as? String, !md.isEmpty else { self.run("showToast('No saved lines to export yet')"); return }
            let p = NSSavePanel(); p.nameFieldStringValue = "Folio saved lines.md"
            guard p.runModal() == .OK, let u = p.url else { return }
            do { try md.write(to: u, atomically: true, encoding: .utf8) } catch { NSAlert(error: error).runModal() }
        }
    }

    #if TEST
    /// Test build only: runs each step of a JSON list [{name, js}] and saves a picture of the page after it.
    func runTest() async {
        let env = ProcessInfo.processInfo.environment
        guard let f = env["FOLIO_STEPS"], let out = env["FOLIO_OUT"], let d = FileManager.default.contents(atPath: f),
              let steps = try? JSONSerialization.jsonObject(with: d) as? [[String: String]] else { return }
        try? await Task.sleep(for: .seconds(3))
        for s in steps {
            do {
                let r = try await web.callAsyncJavaScript(s["js"]!, contentWorld: .page)
                print(s["name"]!, "→", r ?? "nil")
            } catch { print(s["name"]!, "FAILED", (error as NSError).userInfo["WKJavaScriptExceptionMessage"] ?? error) }
            try? await Task.sleep(for: .seconds(0.7))
            if s["shot"] != nil, let img = try? await web.takeSnapshot(configuration: nil), let t = img.tiffRepresentation {
                try? NSBitmapImageRep(data: t)?.representation(using: .jpeg, properties: [.compressionFactor: 0.8])?.write(to: URL(fileURLWithPath: "\(out)/\(s["name"]!).jpg"))
            }
        }
        fflush(stdout)
        NSApp.terminate(nil)
    }
    #endif
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = App()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    withExtendedLifetime(delegate) { app.run() }
}
