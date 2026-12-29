import Cocoa
import ApplicationServices

// ══════════════════════════════════════════
// WeChat CLI v3.0 — Full Module Edition
// Modules: Chats, Contacts, Favorites, Search
// ══════════════════════════════════════════

var jsonMode = false

// ── AX Helpers ──
func axValue(_ e: AXUIElement, _ a: String) -> AnyObject? {
    var v: AnyObject?
    AXUIElementCopyAttributeValue(e, a as CFString, &v)
    return v
}

// ══════════════════════════════════════
// CACHE LAYER
// ══════════════════════════════════════
let cacheFile = "/tmp/wechat-cli-cache.json"
let cacheTTL: Double = 300.0  // seconds
var globalFresh = false

struct CachedData: Codable {
    var chats: [CachedChat]
    var timestamp: Double
}
struct CachedChat: Codable {
    var name: String
    var lastMsg: String
    var time: String
    var unread: Int
    var isMuted: Bool
}

func saveCache(_ chats: [ChatItem]) throws {
    let cached = CachedData(
        chats: chats.map { CachedChat(name: $0.name, lastMsg: $0.lastMessage, time: $0.time, unread: $0.unread, isMuted: $0.muted) },
        timestamp: Date().timeIntervalSince1970
    )
    let data = try JSONEncoder().encode(cached)
    // Chat previews must remain private even during an atomic replacement.
    let previousMask = umask(0o077)
    defer { umask(previousMask) }
    try data.write(to: URL(fileURLWithPath: cacheFile), options: .atomic)
}

func refreshCache(_ chats: [ChatItem]) {
    guard !chats.isEmpty else {
        fputs("Error: No readable chats. Cache unchanged. Open the Chats tab and retry.\n", stderr)
        exit(1)
    }
    do {
        try saveCache(chats)
        print("Cache refreshed (\(chats.count) chats)")
    } catch {
        fputs("Error: Cannot refresh cache: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}

func loadCache() -> [CachedChat]? {
    guard !globalFresh else { return nil }
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: cacheFile)),
          let cached = try? JSONDecoder().decode(CachedData.self, from: data) else { return nil }
    let age = Date().timeIntervalSince1970 - cached.timestamp
    if age > cacheTTL { return nil }
    fputs("[cache hit: \(Int(age))s old, \(cached.chats.count) chats]\n", stderr)
    return cached.chats
}

func cachedChatItems() -> [CachedChat]? { loadCache() }

func axChildren(_ e: AXUIElement) -> [AXUIElement] {
    (axValue(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
}
func axRole(_ e: AXUIElement) -> String? { axValue(e, kAXRoleAttribute) as? String }
func axTitle(_ e: AXUIElement) -> String? { axValue(e, kAXTitleAttribute) as? String }
func axAXValue(_ e: AXUIElement) -> String? { axValue(e, kAXValueAttribute) as? String }
func axDesc(_ e: AXUIElement) -> String? { axValue(e, kAXDescriptionAttribute) as? String }
func axName(_ e: AXUIElement) -> String? {
    if let t = axTitle(e), !t.isEmpty { return t }
    if let n = axValue(e, "AXName") as? String, !n.isEmpty { return n }
    return nil
}

func findWeChat() -> AXUIElement? {
    let apps = NSWorkspace.shared.runningApplications
    guard let wc = apps.first(where: { $0.bundleIdentifier == "com.tencent.xinWeChat" }) else { return nil }
    return AXUIElementCreateApplication(wc.processIdentifier)
}

func getWindow(_ app: AXUIElement) -> AXUIElement? { axChildren(app).first(where: { axName($0)?.contains("Chats") == true }) ?? axChildren(app).first(where: { axRole($0) == "AXWindow" }) }

func getSplitGroup(_ win: AXUIElement) -> AXUIElement? {
    axChildren(win).first { axRole($0) == "AXSplitGroup" }
}

// ── JSON Escape ──
func jesc(_ s: String) -> String {
    s.replacingOccurrences(of: "\\", with: "\\\\")
     .replacingOccurrences(of: "\"", with: "\\\"")
     .replacingOccurrences(of: "\n", with: "\\n")
     .replacingOccurrences(of: "\t", with: "\\t")
}

// ── Tab Navigation ──
func clickTab(_ win: AXUIElement, _ prefix: String) -> Bool {
    for child in axChildren(win) {
        let desc = axDesc(child) ?? ""
        if desc.hasPrefix(prefix) || desc == prefix {
            AXUIElementPerformAction(child, kAXPressAction as CFString)
            usleep(800_000)
            return true
        }
    }
    // Fallback: use menu
    return false
}

func ensureChatsTab(_ win: AXUIElement) {
    clickTab(win, "Chats")
}

// ── Get Table from ScrollArea ──
func getTable(_ parent: AXUIElement) -> AXUIElement? {
    for child in axChildren(parent) {
        if axRole(child) == "AXScrollArea" {
            for sc in axChildren(child) {
                if axRole(sc) == "AXTable" { return sc }
            }
        }
    }
    return nil
}

// ══════════════════════════════════════════
// CHATS MODULE (from v2.0)
// ══════════════════════════════════════════

struct ChatItem {
    let name: String
    let lastMessage: String
    let time: String
    let unread: Int
    let muted: Bool
    let sticky: Bool
    let rowElement: AXUIElement?
    let outerRow: AXUIElement?

    func toJSON() -> String {
        "{\"name\":\"\(jesc(name))\",\"lastMessage\":\"\(jesc(lastMessage))\",\"time\":\"\(jesc(time))\",\"unread\":\(unread),\"muted\":\(muted),\"sticky\":\(sticky)}"
    }
}

struct Message: Encodable {
    let sender: String
    let content: String
    let isTimestamp: Bool

    func toJSON() -> String {
        "{\"sender\":\"\(jesc(sender))\",\"content\":\"\(jesc(content))\",\"isTimestamp\":\(isTimestamp)}"
    }
}

func parseChatRow(_ s: String, row: AXUIElement? = nil, outerRow: AXUIElement? = nil) -> ChatItem {
    let parts = s.components(separatedBy: ",")
    var name = "", lastMessage = "", time = ""
    var unread = 0, muted = false, sticky = false, timeIndex = -1
    for (i, part) in parts.enumerated() {
        let t = part.trimmingCharacters(in: .whitespaces)
        if t.range(of: "^[0-9]{1,2}:[0-9]{2}$", options: .regularExpression) != nil ||
           t.range(of: "^[0-9]{4}/[0-9]{2}/[0-9]{2}$", options: .regularExpression) != nil {
            timeIndex = i; time = t; break
        }
    }
    if timeIndex > 0 {
        name = parts[0].trimmingCharacters(in: .whitespaces)
        if timeIndex > 1 { lastMessage = parts[1..<timeIndex].joined(separator: ",").trimmingCharacters(in: .whitespaces) }
    } else {
        name = parts[0].trimmingCharacters(in: .whitespaces)
        if parts.count > 1 { lastMessage = parts[1].trimmingCharacters(in: .whitespaces) }
    }
    if timeIndex >= 0 {
        for i in (timeIndex+1)..<parts.count {
            let p = parts[i].trimmingCharacters(in: .whitespaces)
            if p.contains("unread") { unread = Int(p.components(separatedBy: " ").first ?? "") ?? 0 }
            else if p == "Mute Notifications" { muted = true }
            else if p == "Sticky on Top" { sticky = true }
            else if lastMessage.isEmpty { lastMessage = p }
        }
    }
    return ChatItem(name: name, lastMessage: lastMessage, time: time, unread: unread, muted: muted, sticky: sticky, rowElement: row, outerRow: outerRow)
}

func parseMessage(_ raw: String) -> Message {
    let tsPat = ["^(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) ",
                 "^(Monday|Tuesday|Wednesday|Thursday|Friday|Saturday|Sunday)",
                 "^(Yesterday)", "^[0-9]{1,2}:[0-9]{2}$"]
    for p in tsPat {
        if raw.range(of: p, options: .regularExpression) != nil {
            return Message(sender: "", content: raw, isTimestamp: true)
        }
    }
    if let r = raw.range(of: "Said:") {
        return Message(sender: String(raw[..<r.lowerBound]), content: String(raw[r.upperBound...]), isTimestamp: false)
    }
    if let r = raw.range(of: ":Sent a") {
        return Message(sender: String(raw[..<r.lowerBound]),
                       content: "[" + String(raw[r.upperBound...]).trimmingCharacters(in: .whitespaces) + "]", isTimestamp: false)
    }
    return Message(sender: "", content: raw, isTimestamp: false)
}

func getChatList(_ sg: AXUIElement, cache: Bool = true) -> [ChatItem] {
    guard let table = getTable(sg) else { return [] }
    let rows = axChildren(table).filter { axRole($0) == "AXRow" }
    var chats: [ChatItem] = []
    for row in rows {
        for cell in axChildren(row).filter({ axRole($0) == "AXCell" }) {
            for inner in axChildren(cell) {
                if let nameStr = axName(inner), !nameStr.isEmpty {
                    chats.append(parseChatRow(nameStr, row: inner, outerRow: row))
                }
            }
        }
    }
    if cache { try? saveCache(chats) }
    return chats
}
func findChat(_ sg: AXUIElement, name searchName: String) -> ChatItem? {
    guard let table = getTable(sg) else { return nil }
    let rows = axChildren(table).filter { axRole($0) == "AXRow" }
    for row in rows {
        for cell in axChildren(row).filter({ axRole($0) == "AXCell" }) {
            for inner in axChildren(cell) {
                if let nameStr = axName(inner), !nameStr.isEmpty {
                    let chat = parseChatRow(nameStr, row: inner, outerRow: row)
                    if chat.name.localizedCaseInsensitiveContains(searchName) {
                        return chat
                    }
                }
            }
        }
    }
    return nil
}


func openChat(_ sg: AXUIElement, name searchName: String) -> Bool {
    guard let chat = findChat(sg, name: searchName) else {
        fputs("Chat not found: \(searchName)\n", stderr)
        return false
    }
    if let outerRow = chat.outerRow {
        AXUIElementSetAttributeValue(outerRow, "AXSelected" as CFString, true as CFTypeRef)
        usleep(1_000_000)
        return true
    }
    return false
}

func getRightPanel(_ sg: AXUIElement) -> AXUIElement? {
    axChildren(sg).first { axRole($0) == "AXSplitGroup" }
}

func getMessageTable(_ sg: AXUIElement) -> AXUIElement? {
    guard let panel = getRightPanel(sg) else { return nil }
    for sa in axChildren(panel).filter({ axRole($0) == "AXScrollArea" }) {
        for child in axChildren(sa) {
            if axRole(child) == "AXTable" { return child }
        }
    }
    return nil
}

func readMessages(_ sg: AXUIElement, last n: Int = 0) -> [Message] {
    guard let table = getMessageTable(sg) else { return [] }
    let rows = axChildren(table).filter { axRole($0) == "AXRow" }
    var msgs: [Message] = []
    for row in rows {
        for cell in axChildren(row).filter({ axRole($0) == "AXCell" }) {
            for inner in axChildren(cell) {
                if let s = axName(inner), !s.isEmpty { msgs.append(parseMessage(s)) }
            }
        }
    }
    if n > 0 && msgs.count > n { return Array(msgs.suffix(n)) }
    return msgs
}

func sendMessage(_ text: String) -> Bool {
    let osa = "/usr/bin/osascript"
    let run = { (script: String) in
        let p = Process()
        p.executableURL = URL(fileURLWithPath: osa)
        p.arguments = ["-e", script]
        try? p.run(); p.waitUntilExit()
    }
    let base = "tell application \"System Events\" to tell process \"WeChat\" to tell window 1 to tell splitter group 1 to tell splitter group 1"
    run("\(base) to tell scroll area 2 to tell text area 1 to set focused to true")
    usleep(300_000)
    run("\(base) to tell scroll area 2 to tell text area 1 to set value to \"\(text.replacingOccurrences(of: "\"", with: "\\\""))\"")
    usleep(1_000_000)
    run("tell application \"System Events\" to set frontmost of process \"WeChat\" to true")
    usleep(500_000)
    run("tell application \"System Events\" to tell process \"WeChat\" to key code 36")
    return true
}

// ══════════════════════════════════════════
// CONTACTS MODULE (NEW)
// ══════════════════════════════════════════

struct Contact {
    let name: String
    let group: String  // letter group like A, B, C...
    let isGroupHeader: Bool

    func toJSON() -> String {
        "{\"name\":\"\(jesc(name))\",\"group\":\"\(jesc(group))\",\"isGroupHeader\":\(isGroupHeader)}"
    }
}

struct ContactCategory {
    let name: String
    let count: Int
    let collapsed: Bool

    func toJSON() -> String {
        "{\"name\":\"\(jesc(name))\",\"count\":\(count),\"collapsed\":\(collapsed)}"
    }
}

func getContactList(_ sg: AXUIElement) -> (categories: [ContactCategory], contacts: [Contact]) {
    guard let table = getTable(sg) else { return ([], []) }
    let rows = axChildren(table).filter { axRole($0) == "AXRow" }
    var categories: [ContactCategory] = []
    var contacts: [Contact] = []
    var currentGroup = ""

    for row in rows {
        let cells = axChildren(row).filter { axRole($0) == "AXCell" }
        for cell in cells {
            let children = axChildren(cell)
            let hasGroup = children.contains { axRole($0) == "AXGroup" }
            let hasButton = children.contains { axRole($0) == "AXButton" }

            // Skip manage contacts button
            if hasButton { continue }

            // Collect AXStaticText values
            var texts: [String] = []
            var collapseState: String? = nil
            for child in children {
                if axRole(child) == "AXStaticText" {
                    if let v = axAXValue(child), !v.isEmpty { texts.append(v) }
                }
                if axRole(child) == "AXImage" {
                    if let t = axTitle(child) { collapseState = t }
                }
            }

            if texts.count >= 2, let _ = Int(texts[0]) {
                // Category row: count + name + collapse state
                // texts[0] = count, texts[1] = name
                let catName = texts[1]
                let count = Int(texts[0]) ?? 0
                let collapsed = collapseState == "Collapsed"
                categories.append(ContactCategory(name: catName, count: count, collapsed: collapsed))
            } else if hasGroup && texts.count >= 1 {
                // Letter group header
                currentGroup = texts[0]
                contacts.append(Contact(name: texts[0], group: currentGroup, isGroupHeader: true))
            } else if texts.count >= 1 {
                // Normal contact
                contacts.append(Contact(name: texts[0], group: currentGroup, isGroupHeader: false))
            }
        }
    }
    return (categories, contacts)
}

// ══════════════════════════════════════════
// FAVORITES MODULE (NEW)
// ══════════════════════════════════════════

struct FavCategory {
    let name: String

    func toJSON() -> String {
        "{\"name\":\"\(jesc(name))\"}"
    }
}

func getFavCategories(_ sg: AXUIElement) -> [FavCategory] {
    var cats: [FavCategory] = []
    for child in axChildren(sg) {
        if axRole(child) == "AXScrollArea" {
            for sc in axChildren(child) {
                let role = axRole(sc) ?? ""
                if role == "AXTable" || role == "AXList" || role == "AXOutline" {
                    let rows = axChildren(sc).filter { r in
                        let rl = axRole(r) ?? ""
                        return rl == "AXRow" || rl == "AXGroup"
                    }
                    for row in rows {
                        func gather(_ el: AXUIElement) -> String? {
                            if axRole(el) == "AXStaticText", let v = axAXValue(el), !v.isEmpty { return v }
                            if let n = axName(el), !n.isEmpty { return n }
                            for c in axChildren(el) { if let r = gather(c) { return r } }
                            return nil
                        }
                        if let text = gather(row) {
                            cats.append(FavCategory(name: text))
                        }
                    }
                }
            }
        }
    }
    return cats
}

// ══════════════════════════════════════════
// SEARCH MODULE (NEW) — use the search bar
// ══════════════════════════════════════════

func getSearchField(_ sg: AXUIElement) -> AXUIElement? {
    for child in axChildren(sg) {
        if axRole(child) == "AXTextField" { return child }
    }
    return nil
}

func performSearch(_ sg: AXUIElement, query: String) -> [String] {
    guard let field = getSearchField(sg) else { return [] }
    // Focus and set value
    AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, true as CFTypeRef)
    usleep(300_000)
    AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, query as CFTypeRef)
    usleep(1_500_000)

    // Read results from the table/list that appears
    var results: [String] = []
    // After search, the scroll area content changes
    for child in axChildren(sg) {
        if axRole(child) == "AXScrollArea" {
            func gatherTexts(_ el: AXUIElement, depth: Int = 0) {
                if depth > 6 { return }
                if axRole(el) == "AXStaticText" {
                    if let v = axAXValue(el), !v.isEmpty { results.append(v) }
                    else if let n = axName(el), !n.isEmpty { results.append(n) }
                }
                for c in axChildren(el) { gatherTexts(c, depth: depth + 1) }
            }
            gatherTexts(child)
        }
    }

    // Clear search: set value to empty and press Escape
    AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, "" as CFTypeRef)
    usleep(300_000)
    let osa = Process()
    osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    osa.arguments = ["-e", "tell application \"System Events\" to tell process \"WeChat\" to key code 53"]
    try? osa.run(); osa.waitUntilExit()
    usleep(500_000)

    return results
}

// ══════════════════════════════════════════
// OUTPUT HELPERS
// ══════════════════════════════════════════

func printChat(_ chat: ChatItem, index: Int) {
    if jsonMode { print(chat.toJSON()); return }
    var flags = ""
    if chat.unread > 0 { flags += " [\(chat.unread) unread]" }
    if chat.muted { flags += " [muted]" }
    if chat.sticky { flags += " [pinned]" }
    print("\(index). \(chat.name)\(flags)")
    if !chat.lastMessage.isEmpty { print("   \(chat.lastMessage)") }
    if !chat.time.isEmpty { print("   \(chat.time)") }
}

func printMessage(_ msg: Message) {
    if jsonMode { print(msg.toJSON()); return }
    if msg.isTimestamp { print("\n  --- \(msg.content) ---") }
    else if msg.sender == "Me" { print("  >> Me: \(msg.content)") }
    else if !msg.sender.isEmpty { print("  << \(msg.sender): \(msg.content)") }
    else { print("  \(msg.content)") }
}

// ══════════════════════════════════════════
// COMMAND IMPLEMENTATIONS
// ══════════════════════════════════════════

// -- Chat commands --

// ══════════════════════════════════════
// CACHED FAST-PATH COMMANDS
// ══════════════════════════════════════
func cachedList(_ jsonMode: Bool) -> Bool {
    guard let chats = cachedChatItems() else { return false }
    if jsonMode { print("[" + chats.map { "{\"name\":\"\(jesc($0.name))\",\"lastMsg\":\"\(jesc($0.lastMsg))\",\"time\":\"\(jesc($0.time))\",\"unread\":\($0.unread),\"muted\":\($0.isMuted)}" }.joined(separator:",") + "]"); return true }
    for (i, c) in chats.enumerated() {
        let badge = c.unread > 0 ? " (\(c.unread))" : ""
        let mute = c.isMuted ? " [muted]" : ""
        print("  \(i+1). \(c.name)\(badge)\(mute) — \(c.lastMsg) · \(c.time)")
    }
    print("\nTotal: \(chats.count) chats")
    return true
}

func cachedUnread(_ jsonMode: Bool) -> Bool {
    guard let chats = cachedChatItems() else { return false }
    let ur = chats.filter { $0.unread > 0 }
    if jsonMode { print("[" + ur.map { "{\"name\":\"\(jesc($0.name))\",\"lastMsg\":\"\(jesc($0.lastMsg))\",\"time\":\"\(jesc($0.time))\",\"unread\":\($0.unread)}" }.joined(separator:",") + "]"); return true }
    for (i, c) in ur.enumerated() { print("  \(i+1). \(c.name) (\(c.unread)) — \(c.lastMsg) · \(c.time)") }
    print("\nTotal: \(ur.count) unread chats")
    return true
}

func cachedSearch(_ query: String, _ jsonMode: Bool) -> Bool {
    guard let chats = cachedChatItems() else { return false }
    let matched = chats.filter { $0.name.localizedCaseInsensitiveContains(query) }
    if jsonMode { print("[" + matched.map { "{\"name\":\"\(jesc($0.name))\",\"lastMsg\":\"\(jesc($0.lastMsg))\",\"time\":\"\(jesc($0.time))\",\"unread\":\($0.unread)}" }.joined(separator:",") + "]"); return true }
    for (i, c) in matched.enumerated() { print("  \(i+1). \(c.name) — \(c.lastMsg) · \(c.time)") }
    print("\nFound: \(matched.count) chats")
    return true
}

func cachedCount(_ jsonMode: Bool) -> Bool {
    guard let chats = cachedChatItems() else { return false }
    let total = chats.count, unread = chats.filter{$0.unread>0}.count, muted = chats.filter{$0.isMuted}.count
    if jsonMode { print("{\"total\":\(total),\"unread\":\(unread),\"muted\":\(muted)}"); return true }
    print("Total: \(total)  Unread: \(unread)  Muted: \(muted)")
    return true
}

func cachedMuted(_ jsonMode: Bool) -> Bool {
    guard let chats = cachedChatItems() else { return false }
    let m = chats.filter { $0.isMuted }
    if jsonMode { print("[" + m.map { "{\"name\":\"\(jesc($0.name))\",\"lastMsg\":\"\(jesc($0.lastMsg))\",\"time\":\"\(jesc($0.time))\",\"unread\":\($0.unread)}" }.joined(separator:",") + "]"); return true }
    for (i, c) in m.enumerated() { print("  \(i+1). \(c.name) — \(c.lastMsg) · \(c.time)") }
    print("\nTotal: \(m.count) muted chats")
    return true
}

func cachedRecent(_ n: Int, _ jsonMode: Bool) -> Bool {
    guard let chats = cachedChatItems() else { return false }
    let top = Array(chats.prefix(n))
    if jsonMode { print("[" + top.map { "{\"name\":\"\(jesc($0.name))\",\"lastMsg\":\"\(jesc($0.lastMsg))\",\"time\":\"\(jesc($0.time))\",\"unread\":\($0.unread)}" }.joined(separator:",") + "]"); return true }
    for (i, c) in top.enumerated() { print("  \(i+1). \(c.name) — \(c.lastMsg) · \(c.time)") }
    return true
}

// WeChat 4.2 exposes sidebar rows as newline-delimited static text.
func sidebarChat(_ row: AXUIElement) -> ChatItem? {
    guard let label = axName(row) ?? axAXValue(row) else { return nil }
    var fields = label.components(separatedBy: "\n")
    guard fields.count > 1, !fields[0].isEmpty else { return nil }
    let name = fields.removeFirst()
    while fields.last == "" { fields.removeLast() }
    let sticky = fields.first == "已置顶" || fields.first == "Sticky on Top"
    if sticky { fields.removeFirst() }
    let muted = fields.last == "消息免打扰" || fields.last == "Mute Notifications"
    if muted { fields.removeLast() }
    var unread = 0
    if fields.count >= 3, let flag = fields.first?.trimmingCharacters(in: .whitespaces),
       flag.range(of: #"^\[\d+条\]$"#, options: .regularExpression) != nil {
        unread = Int(flag.dropFirst().prefix(while: { $0.isNumber })) ?? 0
        fields.removeFirst()
    } else if let flag = fields.first,
       flag.range(of: #"^\d+(条未读消息|条未读| unread messages?)$"#, options: .regularExpression) != nil {
        unread = Int(flag.prefix(while: { $0.isNumber })) ?? 0
        fields.removeFirst()
    }
    let time = fields.count > 1 ? fields.removeLast() : ""
    return ChatItem(name: name, lastMessage: fields.joined(separator: "\n"), time: time,
                    unread: unread, muted: muted, sticky: sticky, rowElement: row, outerRow: nil)
}

func sidebarPane(_ app: AXUIElement) -> AXUIElement? {
    let windows = axValue(app, kAXWindowsAttribute) as? [AXUIElement] ?? axChildren(app)
    for window in windows where axRole(window) == "AXWindow" {
        for group in axChildren(window) where axRole(group) == "AXGroup" {
            for outer in axChildren(group) where axRole(outer) == "AXSplitGroup" {
                for pane in axChildren(outer) where axRole(pane) == "AXSplitGroup" {
                    if child(pane, "AXList") != nil { return pane }
                }
            }
        }
    }
    return nil
}

func child(_ parent: AXUIElement, _ role: String) -> AXUIElement? {
    axChildren(parent).first { axRole($0) == role }
}

func sidebarChats(_ app: AXUIElement) -> [ChatItem]? {
    guard let pane = sidebarPane(app), let list = child(pane, "AXList") else { return nil }
    return axChildren(list).filter { axRole($0) == "AXStaticText" }.compactMap(sidebarChat)
}

func chatHeader(_ app: AXUIElement) -> AXUIElement? {
    guard let pane = sidebarPane(app), let panel = child(pane, "AXGroup"),
          let split = child(panel, "AXSplitGroup"), let header = child(split, "AXGroup") else { return nil }
    return header
}

// WeChat can append its voice-input hint after a sheet closes.
func editorMatches(_ input: AXUIElement, _ name: String) -> Bool {
    guard let value = axName(input) else { return false }
    return value == name || value == name + "长按鼠标 语音输入"
}

func currentTitle(_ app: AXUIElement) -> String? {
    guard let header = chatHeader(app), let title = child(header, "AXStaticText") else { return nil }
    guard let displayed = axName(title) ?? axAXValue(title) else { return nil }
    // Only strip a group count when the editor independently names that group.
    if let body = child(header, "AXSplitGroup"), let input = child(body, "AXTextArea"),
       let count = displayed.range(of: #" *\([0-9]+\)$"#, options: .regularExpression) {
        let name = String(displayed[..<count.lowerBound])
        if !name.isEmpty && editorMatches(input, name) { return name }
    }
    return displayed
}

func beginSearch(_ app: AXUIElement, pid: pid_t, name: String) -> Bool {
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: 3, keyDown: down)
        event?.flags = .maskCommand
        event?.postToPid(pid)
    }
    usleep(400_000)
    guard let focus = axValue(app, kAXFocusedUIElementAttribute) else { return false }
    let field = focus as! AXUIElement
    guard axRole(field) == "AXTextArea", ["搜索", "Search"].contains(axName(field) ?? ""),
          AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, name as CFString) == .success else { return false }
    usleep(500_000)
    return true
}

func selectSearchResult(_ app: AXUIElement, client: NSRunningApplication, name: String) {
    guard beginSearch(app, pid: client.processIdentifier, name: name) else {
        cliError("Cannot focus the WeChat search field")
    }
    var ambiguous = false
    var previous: AXUIElement?
    for _ in 0..<12 {
        usleep(120_000)
        guard client.isActive else { cliError("WeChat lost focus during search") }
        var frequent: [AXUIElement] = []
        var matches: [AXUIElement] = []
        for window in axChildren(app) where axRole(window) == "AXWindow" {
            guard let results = child(window, "AXList") else { continue }
            var section = ""
            for row in axChildren(results) {
                guard let label = axName(row) else { continue }
                let identifier = axValue(row, "AXIdentifier") as? String ?? ""
                if !identifier.hasPrefix("search_item_") {
                    if ["聊天记录", "Chat History", "更多", "More", "搜索网络", "Search the Web"].contains(label) { break }
                    section = label
                    continue
                }
                guard label == name else { continue }
                if ["最常使用", "Frequently Used", "Most Used"].contains(section) {
                    frequent.append(row)
                } else {
                    matches.append(row)
                }
            }
        }
        // WeChat can repeat the same result in the frequent and regular sections.
        let candidates = matches.isEmpty ? frequent : matches
        ambiguous = candidates.count > 1
        guard candidates.count == 1 else { previous = nil; continue }
        let row = candidates[0]
        if let previous = previous, CFEqual(previous, row), clickChatRow(row) { return }
        previous = row
    }
    dismissPopup(app)
    if ambiguous { cliError("Multiple exact WeChat results for \(name)") }
    if previous != nil { cliError("WeChat search result is not clickable: \(name)") }
    cliError("No exact WeChat search result for \(name)")
}

// WeChat 4.2 rows have no AXPress action. Check the hit target before clicking.
func clickChatRow(_ row: AXUIElement, right: Bool = false, menu: AXUIElement? = nil, bubbleEdge: CGFloat? = nil) -> Bool {
    guard let pos = axValue(row, kAXPositionAttribute), let size = axValue(row, kAXSizeAttribute) else { return false }
    var point = CGPoint.zero
    var bounds = CGSize.zero
    guard AXValueGetValue(pos as! AXValue, .cgPoint, &point),
          AXValueGetValue(size as! AXValue, .cgSize, &bounds) else { return false }
    if let edge = bubbleEdge {
        guard bounds.width > abs(edge), bounds.height > 18 else { return false }
        point.x += edge > 0 ? bounds.width - edge : -edge
        point.y += 18
    } else {
        point.x += bounds.width / 2
        point.y += bounds.height / 2
    }
    var hit: AXUIElement?
    guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
          let hit = hit else { return false }
    if !CFEqual(hit, row) && menu.map({ CFEqual(hit, $0) }) != true {
        // The button caption may be the hit target instead of the containing button.
        guard axRole(row) == "AXButton", ["AXStaticText","AXButton"].contains(axRole(hit) ?? ""),
              let parent = axValue(hit, kAXParentAttribute), CFEqual(parent, row) else { return false }
    }
    let events: [CGEventType] = right ? [.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp]
    for type in events {
        let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: right ? .right : .left)
        event?.setIntegerValueField(.mouseEventClickState, value: 1)
        event?.post(tap: .cghidEventTap)
        usleep(50_000)
    }
    return true
}

func setSidebarChat(_ app: AXUIElement, client: NSRunningApplication, name: String, action: String) {
    func fail(_ message: String) -> Never {
        fputs("Error: \(message) (\(action) \(name))\n", stderr)
        exit(1)
    }
    func target() -> ChatItem? {
        let matches = sidebarChats(app)?.filter { $0.name == name } ?? []
        return matches.count == 1 ? matches[0] : nil
    }
    let labels: [String]
    let key: KeyPath<ChatItem, Bool>
    let desired: Bool
    switch action {
    case "mute": (labels, key, desired) = (["消息免打扰", "Mute Notifications"], \.muted, true)
    case "unmute": (labels, key, desired) = (["允许消息通知", "取消消息免打扰", "Unmute Notifications"], \.muted, false)
    case "pin": (labels, key, desired) = (["置顶", "Sticky on Top"], \.sticky, true)
    case "unpin": (labels, key, desired) = (["取消置顶", "Unstick from Top"], \.sticky, false)
    default: fail("Unknown chat setting")
    }
    func menus() -> [AXUIElement] {
        axChildren(app).filter { axRole($0) == "AXWindow" }.compactMap { child($0, "AXMenu") }
    }
    guard let chat = target(), let row = chat.rowElement else { fail("Expected one exact match in the chat sidebar") }
    if chat[keyPath: key] != desired {
        guard client.isActive, menus().isEmpty, clickChatRow(row, right: true) else { fail("Close any menus and make the chat visible") }
        for _ in 0..<10 {
            usleep(80_000)
            if !menus().isEmpty { break }
        }
        let visible = menus()
        guard visible.count == 1 else { fail("Could not identify the chat menu") }
        let items = axChildren(visible[0]).filter { axRole($0) == "AXMenuItem" && labels.contains(axName($0) ?? "") }
        guard items.count == 1, client.isActive, sidebarChat(row)?.name == name,
              clickChatRow(items[0], menu: visible[0]) else {
            AXUIElementPerformAction(visible[0], kAXCancelAction as CFString)
            fail("Cannot select the requested menu item")
        }
        for _ in 0..<20 {
            usleep(120_000)
            if target()?[keyPath: key] == desired { break }
        }
        guard target()?[keyPath: key] == desired else { fail("Could not verify the new state. Check the chat in WeChat") }
    }
    print(jsonMode ? "{\"ok\":true,\"chat\":\"\(jesc(name))\",\"action\":\"\(action)\"}" : "OK: \(action) \(name)")
}

func openSidebar(_ app: AXUIElement, client: NSRunningApplication, name: String, announce: Bool = true) {
    if currentTitle(app) != name {
        let matches = sidebarChats(app)?.filter { $0.name == name } ?? []
        guard matches.count <= 1 else { cliError("Multiple sidebar chats named \(name)") }
        guard client.isActive else { cliError("WeChat is not in the foreground") }
        // The AX list includes offscreen rows. A failed hit test posts no
        // mouse events, so it is safe to fall back to an exact search.
        if matches.first?.rowElement.map({ clickChatRow($0) }) != true {
            selectSearchResult(app, client: client, name: name)
        }
        for _ in 0..<15 {
            usleep(100_000)
            if currentTitle(app) == name { break }
        }
    }
    guard currentTitle(app) == name else {
        fputs("Error: Could not verify chat title for \(name)\n", stderr)
        exit(1)
    }
    guard announce else { return }
    print(jsonMode ? "{\"ok\":true,\"opened\":\"\(jesc(name))\"}" : "Opened: \(name)")
}

func printChats(_ chats: [ChatItem]) {
    if jsonMode { print("[" + chats.map { $0.toJSON() }.joined(separator: ",") + "]") }
    else { for (i, c) in chats.enumerated() { printChat(c, index: i+1) }; print("\nTotal: \(chats.count) chats") }
}

func printUnread(_ items: [ChatItem]) {
    let chats = items.filter { $0.unread > 0 }
    if jsonMode { print("[" + chats.map { $0.toJSON() }.joined(separator: ",") + "]") }
    else { for (i, c) in chats.enumerated() { printChat(c, index: i+1) }; print("\nTotal: \(chats.count) unread chats") }
}

func cmdSearch(_ sg: AXUIElement, query: String) {
    printSearch(getChatList(sg),query:query)
}

func printSearch(_ chats:[ChatItem], query:String) {
    let results = chats.filter { $0.name.localizedCaseInsensitiveContains(query) }
    if jsonMode { print("[" + results.map { $0.toJSON() }.joined(separator: ",") + "]") }
    else if results.isEmpty { print("No chat found") }
    else { for (i, c) in results.enumerated() { printChat(c, index: i+1) } }
}

func cmdOpen(_ sg: AXUIElement, query: String) {
    if openChat(sg, name: query) {
        if jsonMode { print("{\"ok\":true,\"opened\":\"\(jesc(query))\"}") }
        else { print("Opened: \(query)") }
    }
}

func readSidebar(_ app: AXUIElement, client: NSRunningApplication, name: String, last: Int) -> [Message] {
    if !name.isEmpty { openSidebar(app, client: client, name: name, announce: false) }
    guard let expected = name.isEmpty ? currentTitle(app) : name, !expected.isEmpty else {
        fputs("Error: Select a chat first.\n", stderr)
        exit(1)
    }
    for attempt in 0..<12 {
        usleep(100_000)
        guard let header = chatHeader(app), currentTitle(app) == expected,
              let body = child(header, "AXSplitGroup"), let list = child(body, "AXList") else { continue }
        let rows = axChildren(list).filter { axRole($0) == "AXStaticText" }
        let labels = rows.compactMap { axName($0) ?? axAXValue($0) }.filter { !$0.isEmpty }
        if labels.isEmpty && attempt < 11 { continue }
        guard currentTitle(app) == expected else { break }
        let messages = labels.suffix(last > 0 ? last : labels.count).map { text in
            let timestamp = text.range(of: #"^(?:(?:昨天|前天|星期[一二三四五六日]|周[一二三四五六日]|(?:\d{4}年)?\d{1,2}月\d{1,2}日)\s*)?(?:上午|下午|晚上|凌晨|中午)?\s*\d{1,2}:\d{2}$"#, options: .regularExpression) != nil
            return Message(sender: "", content: text, isTimestamp: timestamp)
        }
        return messages
    }
    fputs("Error: Cannot verify the message list for \(expected).\n", stderr)
    exit(1)
}

func cmdRead(_ sg: AXUIElement, query: String, last n: Int = 0) {
    if !query.isEmpty { if !openChat(sg, name: query) { exit(1) } }
    printMessages(readMessages(sg, last: n))
}

func printMessages(_ msgs: [Message]) {
    if jsonMode { print("[" + msgs.map { $0.toJSON() }.joined(separator: ",") + "]") }
    else if msgs.isEmpty { print("No messages (open a chat first)") }
    else { for m in msgs { printMessage(m) } }
}

// WeChat appends the previous quote to a message row, but only the reply
// body is included when that row is quoted again.
func quoteSource(_ label: String) -> String {
    guard let suffix = label.range(of: #"\n(?:引用 [^\n]+ 的消息\s*[:：]|Quote [^\n]+ : )"#, options: .regularExpression) else { return label }
    return String(label[..<suffix.lowerBound])
}

func matchesQuote(_ preview: String?, source: String) -> Bool {
    let text = quoteSource(source)
    guard let preview = preview, !text.isEmpty,
          let prefix = preview.range(of: #"^(?:引用 [^\n]+ 的消息\s*[:：] ?|Quote [^\n]+ : )"#, options: .regularExpression) else { return false }
    return preview[prefix.upperBound...] == text
}

func quotePreview(_ body: AXUIElement) -> String? {
    for group in axChildren(body) where axRole(group) == "AXGroup" {
        if let label = axName(group), label.contains("引用") || label.contains("Quote") { return label }
    }
    return nil
}

func activateQuote(_ app: AXUIElement, client: NSRunningApplication, name: String,
                   body: AXUIElement, list: AXUIElement, text: String) -> Bool {
    func menus() -> [AXUIElement] {
        axChildren(app).filter { axRole($0) == "AXWindow" }.compactMap { child($0, "AXMenu") }
    }
    guard !text.isEmpty, menus().isEmpty, let row = axChildren(list).last,
          axRole(row) == "AXStaticText", axName(row) == text else { return false }
    if let existing = quotePreview(body) {
        return matchesQuote(existing, source: text)
    }
    guard chooseMessageItem(app,client:client,name:name,list:list,row:row,labels:["引用","Quote"]) else { return false }
    for _ in 0..<10 {
        usleep(100_000)
        if matchesQuote(quotePreview(body), source:text) { return true }
    }
    return false
}

func chooseMessageItem(_ app: AXUIElement, client: NSRunningApplication, name: String,
                       list: AXUIElement, row: AXUIElement, labels: [String]) -> Bool {
    func menus() -> [AXUIElement] {
        axChildren(app).filter { axRole($0) == "AXWindow" }.compactMap { child($0, "AXMenu") }
    }
    // A message row spans the list. Try the outgoing and incoming bubble positions.
    for edge in [90.0, -90.0, 76.0, -76.0] {
        guard client.isActive, currentTitle(app) == name, menus().isEmpty,
              axChildren(list).last.map({ CFEqual($0, row) }) == true else { return false }
        guard clickChatRow(row, right: true, bubbleEdge: edge) else { continue }
        usleep(300_000)
        let opened = menus()
        if opened.isEmpty { continue }
        guard opened.count == 1, client.isActive else { return false }
        let menu = opened[0]
        let items = axChildren(menu).filter { axRole($0) == "AXMenuItem" && labels.contains(axName($0) ?? "") }
        if items.count == 1 {
            guard currentTitle(app) == name, clickChatRow(items[0], menu: menu) else { return false }
            return true
        }
        for down in [true, false] {
            CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: down)?.postToPid(client.processIdentifier)
        }
        usleep(200_000)
    }
    return false
}

func insertMention(_ app: AXUIElement, client: NSRunningApplication, input: AXUIElement,
                   chat: String, member: String, message: String) -> Bool {
    func pickers() -> [AXUIElement] {
        axChildren(app).filter { axRole($0) == "AXWindow" }.compactMap { child($0, "AXList") }
    }
    func typeText(_ text: String, key: CGKeyCode) -> Bool {
        guard client.isActive, currentTitle(app) == chat, let focused = axValue(app, "AXFocusedUIElement"),
              CFEqual(focused, input) else { return false }
        let units = Array(text.utf16)
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down) else { return false }
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            event.postToPid(client.processIdentifier)
        }
        usleep(400_000)
        return true
    }
    guard pickers().isEmpty, axAXValue(input) == "",
          AXUIElementSetAttributeValue(input, kAXFocusedAttribute as CFString, true as CFTypeRef) == .success else { return false }
    usleep(200_000)
    guard typeText("@", key: 19) else { return false }
    for _ in 0..<15 {
        if pickers().contains(where: { axChildren($0).contains(where: { axName($0) == member }) }) { break }
        usleep(100_000)
    }
    let lists = pickers()
    let rows = lists.flatMap { axChildren($0) }.filter { axRole($0) == "AXStaticText" && axName($0) == member }
    guard lists.count == 1, rows.count == 1, client.isActive, currentTitle(app) == chat,
          axAXValue(input) == "@", clickChatRow(rows[0]) else {
        if currentTitle(app) == chat && axAXValue(input) == "@" {
            _ = AXUIElementSetAttributeValue(input, kAXValueAttribute as CFString, "" as CFString)
        }
        return false
    }
    for _ in 0..<15 {
        usleep(100_000)
        if axAXValue(input) == "\u{fffc}" && pickers().isEmpty { break }
    }
    // WeChat represents a selected member as a rich-text attachment. Replacing
    // AXValue would discard it, so append the body at the insertion point.
    guard axAXValue(input) == "\u{fffc}", pickers().isEmpty else { return false }
    return message.isEmpty || (typeText(message, key: 0) && axAXValue(input) == "\u{fffc}" + message)
}

func sendSidebar(_ app: AXUIElement, client: NSRunningApplication, name: String, message: String, dryRun: Bool, reply: Bool, quote: Bool, member: String? = nil) {
    func fail(_ reason: String) -> Never {
        fputs("Error: \(reason)\n", stderr)
        exit(1)
    }
    openSidebar(app, client: client, name: name, announce: false)
    usleep(250_000)
    func matchesRecipient() -> Bool {
        guard client.isActive, currentTitle(app) == name, let chats = sidebarChats(app) else { return false }
        return chats.filter { $0.name == name }.count <= 1
    }
    for _ in 0..<10 {
        if matchesRecipient(), let header = chatHeader(app), let body = child(header,"AXSplitGroup"),
           let input = child(body,"AXTextArea"), editorMatches(input, name), child(body,"AXList") != nil { break }
        usleep(100_000)
    }
    guard matchesRecipient(), let header = chatHeader(app), let body = child(header, "AXSplitGroup"),
          let input = child(body, "AXTextArea"), editorMatches(input, name),
          let list = child(body, "AXList") else { fail("Cannot verify the recipient and message field for \(name)") }
    let buttons = axChildren(body).filter { axRole($0) == "AXButton" && ["发送", "Send"].contains(axName($0) ?? "") }
    guard buttons.count == 1 else { fail("Cannot identify the Send button") }
    let button = buttons[0]
    guard axAXValue(input) == "" else { fail("Message field is not empty. Existing draft preserved.") }
    if member != nil {
        guard let title = child(header, "AXStaticText"), let raw = axName(title) ?? axAXValue(title),
              raw != name, currentTitle(app) == name, quotePreview(body) == nil else { fail("Expected a group chat with no active quote") }
    }
    if dryRun {
        if quote {
            guard let row = axChildren(list).last, let text = axName(row), !quoteSource(text).isEmpty else { fail("No message to quote") }
            if let existing = quotePreview(body), !matchesQuote(existing, source: text) {
                fail("Existing quote does not match the last message. Nothing sent.")
            }
        }
        print(jsonMode ? "{\"dryRun\":true,\"recipient\":\"\(jesc(name))\"}" : "Ready: \(name) (dry run, nothing sent)")
        return
    }
    func messages(_ source: AXUIElement) -> [String] {
        axChildren(source).filter { axRole($0) == "AXStaticText" }.compactMap { axName($0) ?? axAXValue($0) }
    }
    let before = messages(list)
    if quote {
        guard let text = before.last, !text.isEmpty else { fail("No message to quote") }
        if let existing = quotePreview(body), !matchesQuote(existing, source: text) {
            fail("Existing quote does not match the last message. Nothing sent.")
        }
        guard activateQuote(app, client: client, name: name, body: body, list: list, text: text),
              matchesRecipient(), messages(list).last == text else {
            fail("Cannot verify the last message quote. Check for an existing quote. Nothing sent.")
        }
        if message.isEmpty {
            print(jsonMode ? "{\"ok\":true,\"quoted\":true}" : "Quote activated")
            return
        }
    } else if quotePreview(body) != nil { fail("Existing quote preserved. Clear it before sending.") }
    let preview = quotePreview(body)
    let expectedInput: String
    if let member = member {
        guard matchesRecipient(), insertMention(app, client: client, input: input, chat: name, member: member, message: message) else {
            fail("Cannot verify @\(member) and the message. Check the member picker and draft. Nothing sent.")
        }
        if message.isEmpty {
            print(jsonMode ? "{\"ok\":true,\"mentioned\":\"\(jesc(member))\"}" : "Mention inserted. Nothing sent.")
            return
        }
        expectedInput = "\u{fffc}" + message
    } else {
        guard matchesRecipient(), axAXValue(input) == "",
              AXUIElementSetAttributeValue(input, kAXValueAttribute as CFString, message as CFString) == .success else {
            fail("Cannot fill the message field")
        }
        expectedInput = message
    }
    usleep(300_000)
    guard matchesRecipient(), editorMatches(input, name), axAXValue(input) == expectedInput,
          quotePreview(body) == preview, !quote || (matchesQuote(preview, source: before.last ?? "") && messages(list).last == before.last),
          clickChatRow(button) else { fail("Send stopped before clicking. Check the draft in WeChat.") }
    // Never retry a send when the UI has not confirmed the first click.
    for _ in 0..<40 {
        usleep(150_000)
        guard let title = currentTitle(app) else { continue }
        guard title == name else { continue }
        guard let newHeader = chatHeader(app), let newBody = child(newHeader, "AXSplitGroup"),
              let editor = child(newBody, "AXTextArea"), editorMatches(editor, name),
              axAXValue(editor) == "", let updated = child(newBody, "AXList") else { continue }
        let after = messages(updated)
        guard after != before, let latest = after.last(where: { !$0.isEmpty }) else { continue }
        if quote {
            // WeChat appends the source to the reply in the same accessibility label.
            guard let original = before.last,
                  latest.hasPrefix(message + "\n"),
                  matchesQuote(String(latest.dropFirst(message.count + 1)), source: original),
                  quotePreview(newBody) == nil else { continue }
        }
        if let member = member {
            // The picker uses the contact remark, but the sent row can show
            // the group nickname followed by WeChat's four-per-em space.
            let suffix = "\u{2005}" + message
            let exact = latest.hasPrefix("@" + member) && latest.dropFirst(member.count + 1).drop(while: { $0.isWhitespace }) == message
            let nickname = latest.dropLast(suffix.count)
            guard exact || (latest.hasSuffix(suffix) && nickname.first == "@" && nickname.count > 1 &&
                            !nickname.contains("\n") && !nickname.contains("\u{2005}")) else { continue }
        }
        if member != nil || quote || latest == message {
            let key = reply ? "replied" : "sent"
            if let member = member {
                print(jsonMode ? "{\"ok\":true,\"sent\":\"\(jesc(name))\",\"mentioned\":\"\(jesc(member))\"}" : "Sent to \(name): @\(member) \(message)")
                return
            }
            let verb = reply ? "Replied" : "Sent"
            print(jsonMode ? "{\"ok\":true,\"\(key)\":\"\(jesc(name))\"}" : "\(verb) to \(name): \(message)")
            return
        }
    }
    fail("Send status unknown. Check WeChat before retrying to avoid duplicates.")
}

func cmdSend(_ sg: AXUIElement, name: String, message: String) {
    if !openChat(sg, name: name) { exit(1) }
    if sendMessage(message) {
        if jsonMode { print("{\"ok\":true,\"sent\":\"\(jesc(name))\"}") }
        else { print("Sent to \(name): \(message)") }
    } else { fputs("Failed to send\n", stderr); exit(1) }
}

func cmdHistory(_ sg: AXUIElement, name: String, count: Int) {
    if !openChat(sg, name: name) { exit(1) }
    printHistory(readMessages(sg, last: count), name: name)
}

func printHistory(_ msgs: [Message], name: String) {
    if jsonMode { print("[" + msgs.map { $0.toJSON() }.joined(separator: ",") + "]") }
    else {
        if msgs.isEmpty { print("No messages in \(name)") }
        else { print("Last \(msgs.count) messages from \(name):\n"); for m in msgs { printMessage(m) } }
    }
}

func cmdMonitor(_ sg: AXUIElement, name: String) {
    if !name.isEmpty { if !openChat(sg, name: name) { exit(1) } }
    monitorMessages { readMessages(sg) }
}

func monitorMessages(_ load: () -> [Message]) {
    var previous = load().map { $0.toJSON() }
    if !jsonMode { print("Monitoring... (Ctrl+C to stop)") }
    while true {
        usleep(2_000_000)
        let msgs = load()
        let current = msgs.map { $0.toJSON() }
        if current != previous {
            var overlap = min(previous.count,current.count)
            while overlap > 0 && !previous.suffix(overlap).elementsEqual(current.prefix(overlap)) { overlap -= 1 }
            for msg in msgs.dropFirst(overlap) {
                let ts = ISO8601DateFormatter().string(from: Date())
                if jsonMode { print("{\"event\":\"message\",\"timestamp\":\"\(ts)\",\"data\":\(msg.toJSON())}") }
                else { printMessage(msg) }
                fflush(stdout)
            }
            previous = current
        }
    }
}

func cmdReply(_ sg: AXUIElement, name: String, message: String) {
    if !openChat(sg, name: name) { exit(1) }
    if sendMessage(message) {
        if jsonMode { print("{\"ok\":true,\"replied\":\"\(jesc(name))\"}") }
        else { print("Replied to \(name): \(message)") }
    } else { fputs("Failed to reply\n", stderr); exit(1) }
}

func cmdExport(_ sg: AXUIElement, name: String, path: String?) {
    if !openChat(sg, name: name) { exit(1) }
    exportMessages(readMessages(sg), name: name, path: path)
}

func exportMessages(_ msgs: [Message], name: String, path: String?) {
    if msgs.isEmpty { fputs("No messages to export\n", stderr); exit(1) }
    struct ChatExport: Encodable {
        let chat: String
        let date: String
        let count: Int
        let messages: [Message]
    }
    let date = ISO8601DateFormatter().string(from: Date())
    do {
        let data: Data
        if jsonMode {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            data = try encoder.encode(ChatExport(chat: name, date: date, count: msgs.count, messages: msgs))
        } else {
            var out = "# Chat Export: \(name)\n# Date: \(date)\n# Messages: \(msgs.count)\n\n"
            for m in msgs {
                if m.isTimestamp { out += "\n--- \(m.content) ---\n" }
                else if !m.sender.isEmpty { out += "\(m.sender): \(m.content)\n" }
                else { out += "\(m.content)\n" }
            }
            data = Data(out.utf8)
        }
        if let p = path {
            try data.write(to: URL(fileURLWithPath: p), options: .atomic)
            if jsonMode {
                let status = try JSONSerialization.data(withJSONObject: ["ok": true, "path": p, "messages": msgs.count], options: .withoutEscapingSlashes)
                print(String(decoding: status, as: UTF8.self))
            } else { print("Exported \(msgs.count) messages to \(p)") }
        } else { print(String(decoding: data, as: UTF8.self)) }
    } catch { fputs("Export failed: \(error)\n", stderr); exit(1) }
}

func printCount(_ chats: [ChatItem]) {
    let ur = chats.filter { $0.unread > 0 }
    let total = ur.reduce(0) { $0 + $1.unread }
    let unmuted = ur.filter { !$0.muted }.reduce(0) { $0 + $1.unread }
    if jsonMode { print("{\"totalChats\":\(chats.count),\"unreadChats\":\(ur.count),\"totalUnread\":\(total),\"unmutedUnread\":\(unmuted)}") }
    else { print("Total chats: \(chats.count)\nUnread chats: \(ur.count)\nTotal unread: \(total)\nUnmuted unread: \(unmuted)") }
}

func printMuted(_ items: [ChatItem]) {
    let chats = items.filter { $0.muted }
    if jsonMode { print("[" + chats.map { $0.toJSON() }.joined(separator: ",") + "]") }
    else { for (i, c) in chats.enumerated() { printChat(c, index: i+1) }; print("\nTotal: \(chats.count) muted chats") }
}

func printRecent(_ items: [ChatItem], count: Int) {
    let chats = items.filter { !$0.muted }
    let shown = Array(chats.prefix(count))
    if jsonMode { print("[" + shown.map { $0.toJSON() }.joined(separator: ",") + "]") }
    else { for (i, c) in shown.enumerated() { printChat(c, index: i+1) }; print("\nShowing \(shown.count) of \(chats.count) non-muted chats") }
}

func cmdInfo(_ sg: AXUIElement, name: String) {
    printInfo(getChatList(sg),name:name)
}

func printInfo(_ chats:[ChatItem], name:String) {
    guard let chat = chats.first(where: { $0.name.localizedCaseInsensitiveContains(name) }) else {
        fputs("Chat not found: \(name)\n", stderr); exit(1)
    }
    if jsonMode { print(chat.toJSON()) }
    else { print("Name:         \(chat.name)\nLast message: \(chat.lastMessage)\nTime:         \(chat.time)\nUnread:       \(chat.unread)\nMuted:        \(chat.muted)\nPinned:       \(chat.sticky)") }
}

func cmdWatch(_ sg: AXUIElement, interval: UInt32) {
    watchChats(interval:interval) { getChatList(sg) }
}

func watchChats(interval: UInt32, load: () -> [ChatItem]) {
    var lastState: [String: Int] = [:]
    for c in load() { lastState[c.name] = c.unread }
    if !jsonMode { print("Watching for changes... (Ctrl+C to stop)") }
    while true {
        sleep(max(1,interval))
        for c in load() {
            let prev = lastState[c.name] ?? 0
            if c.unread > prev {
                let ts = ISO8601DateFormatter().string(from: Date())
                if jsonMode { print("{\"event\":\"unread\",\"timestamp\":\"\(ts)\",\"chat\":\"\(jesc(c.name))\",\"newUnread\":\(c.unread - prev),\"total\":\(c.unread),\"lastMessage\":\"\(jesc(c.lastMessage))\"}") }
                else { print("[\(ts)] +\(c.unread - prev) in \(c.name): \(c.lastMessage)") }
                fflush(stdout)
            }
            lastState[c.name] = c.unread
        }
    }
}

// -- Contact commands --
func cmdContacts(_ win: AXUIElement, sg: AXUIElement, searchQuery: String?) {
    clickTab(win, "Contacts")
    defer { ensureChatsTab(win) }
    usleep(500_000)

    guard let contactSG = getSplitGroup(win) else {
        fputs("Cannot find contacts view\n", stderr); exit(1)
    }
    let (categories, contacts) = getContactList(contactSG)

    printContacts(categories,contacts,searchQuery:searchQuery)
}

func printContacts(_ categories:[ContactCategory], _ contacts:[Contact], searchQuery:String?) {
    if let q = searchQuery, !q.isEmpty {
        // Filter contacts
        let filtered = contacts.filter { !$0.isGroupHeader && $0.name.localizedCaseInsensitiveContains(q) }
        if jsonMode { print("[" + filtered.map { $0.toJSON() }.joined(separator: ",") + "]") }
        else {
            if filtered.isEmpty { print("No contact found for: \(q)") }
            else { for (i, c) in filtered.enumerated() { print("\(i+1). \(c.name)") } }
        }
    } else {
        // Show all
        if jsonMode {
            let obj = contacts.filter { !$0.isGroupHeader }.map { $0.toJSON() }.joined(separator: ",")
            print("{\"categories\":[" + categories.map { $0.toJSON() }.joined(separator: ",") + "],\"contacts\":[" + obj + "]}")
        } else {
            print("Categories:")
            for cat in categories {
                print("  \(cat.name) (\(cat.count)) \(cat.collapsed ? "[collapsed]" : "[expanded]")")
            }
            print("")
            let realContacts = contacts.filter { !$0.isGroupHeader }
            var currentGrp = ""
            for c in realContacts {
                if c.group != currentGrp {
                    currentGrp = c.group
                    print("\n[\(currentGrp)]")
                }
                print("  \(c.name)")
            }
            print("\nTotal: \(realContacts.count) contacts")
        }
    }
}

func cmdGroups(_ win: AXUIElement) {
    clickTab(win, "Contacts")
    defer { ensureChatsTab(win) }
    usleep(500_000)

    guard let contactSG = getSplitGroup(win) else { return }
    let (categories, contacts) = getContactList(contactSG)

    printContactGroups(categories,contacts)
}

func printContactGroups(_ categories:[ContactCategory], _ contacts:[Contact]) {
    // Letter groups
    let groups = contacts.filter { $0.isGroupHeader }

    if jsonMode {
        let catsJSON = categories.map { $0.toJSON() }.joined(separator: ",")
        let grpsJSON = groups.map { "{\"letter\":\"\(jesc($0.name))\"}" }.joined(separator: ",")
        print("{\"categories\":[\(catsJSON)],\"letterGroups\":[\(grpsJSON)]}")
    } else {
        print("Contact Categories:")
        for cat in categories {
            print("  \(cat.name) (\(cat.count)) \(cat.collapsed ? "[collapsed]" : "[expanded]")")
        }
        print("\nLetter Groups: \(groups.map { $0.name }.joined(separator: ", "))")
    }
}

// -- Favorites commands --
func cmdFavorites(_ win: AXUIElement) {
    clickTab(win, "Favorites")
    defer { ensureChatsTab(win) }
    usleep(500_000)

    guard let favSG = getSplitGroup(win) else {
        fputs("Cannot find favorites view\n", stderr); exit(1)
    }
    let cats = getFavCategories(favSG)

    if jsonMode { print("[" + cats.map { $0.toJSON() }.joined(separator: ",") + "]") }
    else {
        print("Favorites Categories:")
        for (i, c) in cats.enumerated() { print("  \(i+1). \(c.name)") }
    }
}

// -- Global search (inner TextField + popup) --
func cmdGlobalSearch(_ win: AXUIElement, sg: AXUIElement, query: String) {
    // Find outer > inner text field
    guard let outerTF = axChildren(sg).first(where: { axRole($0) == "AXTextField" }) else {
        fputs("Search field not found\n", stderr); exit(1)
    }
    // Activate search field first (inner TF only appears after press)
    AXUIElementPerformAction(outerTF, kAXPressAction as CFString)
    usleep(1_000_000)

    guard let innerTF = axChildren(outerTF).first(where: { axRole($0) == "AXTextField" }) else {
        fputs("Inner search field not found\n", stderr); exit(1)
    }

    // Set value to trigger search
    AXUIElementSetAttributeValue(innerTF, kAXValueAttribute as CFString, query as CFTypeRef)
    usleep(2_000_000)

    // Find unnamed popup window with results
    let app = axValue(win, kAXTopLevelUIElementAttribute)
    // Re-get app from running apps
    let apps = NSWorkspace.shared.runningApplications
    guard let wc = apps.first(where: { $0.bundleIdentifier == "com.tencent.xinWeChat" }) else { return }
    let appEl = AXUIElementCreateApplication(wc.processIdentifier)

    var results: [[String: String]] = []
    var currentSection = ""

    for w in axChildren(appEl) {
        if axRole(w) == "AXWindow" && (axName(w) ?? "").isEmpty {
            // Found popup
            for sa in axChildren(w) {
                if axRole(sa) == "AXScrollArea" {
                    for tbl in axChildren(sa) {
                        if axRole(tbl) == "AXTable" {
                            for row in axChildren(tbl).filter({ axRole($0) == "AXRow" }) {
                                for cell in axChildren(row).filter({ axRole($0) == "AXCell" }) {
                                    let children = axChildren(cell)
                                    var texts: [String] = []
                                    for child in children {
                                        if axRole(child) == "AXStaticText" {
                                            if let v = axAXValue(child), !v.isEmpty { texts.append(v) }
                                        }
                                    }
                                    let hasImage = children.contains { axRole($0) == "AXImage" }

                                    if texts.count == 1 && !hasImage {
                                        // Section header or suggestion
                                        let t = texts[0]
                                        if t == "Contacts" || t == "Group Chat" || t == "Chat History" || t == "More" {
                                            currentSection = t
                                        } else if !t.hasPrefix("Search ") {
                                            results.append(["section": "suggestion", "text": t])
                                        }
                                    } else if texts.count >= 1 && hasImage {
                                        var entry: [String: String] = ["section": currentSection, "name": texts[0]]
                                        if texts.count >= 2 { entry["detail"] = texts[1] }
                                        results.append(entry)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            break
        }
    }

    // Clear search and close popup
    AXUIElementSetAttributeValue(innerTF, kAXValueAttribute as CFString, "" as CFTypeRef)
    usleep(300_000)
    let osa = Process()
    osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    osa.arguments = ["-e", "tell application \"System Events\" to tell process \"WeChat\" to key code 53"]
    try? osa.run(); osa.waitUntilExit()

    // Output
    if jsonMode {
        let items = results.map { dict -> String in
            let pairs = dict.map { "\"\(jesc($0.key))\":\"\(jesc($0.value))\"" }.joined(separator: ",")
            return "{\(pairs)}"
        }
        print("[" + items.joined(separator: ",") + "]")
    } else {
        if results.isEmpty { print("No results for: \(query)"); return }
        var lastSection = ""
        for r in results {
            let sec = r["section"] ?? ""
            if sec != lastSection && sec != "suggestion" {
                if !sec.isEmpty { print("\n[\(sec)]") }
                lastSection = sec
            }
            if sec == "suggestion" {
                print("  ~ \(r["text"] ?? "")")
            } else if let name = r["name"] {
                if let detail = r["detail"] { print("  \(name) — \(detail)") }
                else { print("  \(name)") }
            }
        }
    }
}

// ══════════════════════════════════════════
// GROUP MANAGEMENT MODULE
// ══════════════════════════════════════════

func isGroupChat(_ sg2: AXUIElement) -> Bool {
    for child in axChildren(sg2) {
        if axRole(child) == "AXImage" {
            if let d = axValue(child, kAXDescriptionAttribute) as? String, d.contains("group icon") {
                return true
            }
        }
    }
    return false
}

func getGroupMemberCount(_ sg2: AXUIElement) -> Int {
    for child in axChildren(sg2) {
        if axRole(child) == "AXStaticText" {
            if let v = axValue(child, kAXValueAttribute) as? String {
                let trimmed = v.trimmingCharacters(in: CharacterSet(charactersIn: "()"))
                if let n = Int(trimmed) { return n }
            }
        }
    }
    return 0
}

func clickDetailsButton(_ sg2: AXUIElement) -> Bool {
    for child in axChildren(sg2) {
        if let d = axValue(child, kAXDescriptionAttribute) as? String, d == "Details" {
            AXUIElementPerformAction(child, kAXPressAction as CFString)
            return true
        }
    }
    return false
}

func findDetailsTable(_ sg: AXUIElement) -> AXUIElement? {
    for child in axChildren(sg) {
        if axRole(child) == "AXScrollArea" {
            for inner in axChildren(child) {
                if axRole(inner) == "AXTable" {
                    let rows = axChildren(inner).filter { axRole($0) == "AXRow" }
                    for row in rows {
                        for cell in axChildren(row) {
                            for el in axChildren(cell) {
                                if let d = axValue(el, kAXDescriptionAttribute) as? String, d.hasPrefix("Group Members:") {
                                    return inner
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    return nil
}

struct GroupMember {
    var name: String
    var company: String?
}

struct GroupInfo {
    var name: String
    var memberCount: Int
    var members: [GroupMember]
    var notice: String
    var isMuted: Bool
    var isSticky: Bool
    var isSaved: Bool
    var showNames: Bool
}

func parseDetailsTable(_ table: AXUIElement, headerName: String, headerCount: Int) -> GroupInfo {
    var info = GroupInfo(name: headerName, memberCount: headerCount, members: [], notice: "", isMuted: false, isSticky: false, isSaved: false, showNames: false)
    let rows = axChildren(table).filter { axRole($0) == "AXRow" }
    for row in rows {
        let cells = axChildren(row).filter { axRole($0) == "AXCell" }
        for cell in cells {
            let els = axChildren(cell)
            var pendingMember: GroupMember?
            for el in els {
                let desc = axValue(el, kAXDescriptionAttribute) as? String ?? ""
                let val = axValue(el, kAXValueAttribute) as? String ?? ""
                if desc.hasPrefix("Group Members:") {
                    if let m = pendingMember, m.name != "Add" { info.members.append(m) }
                    let memberName = String(desc.dropFirst("Group Members:".count))
                    pendingMember = GroupMember(name: memberName, company: nil)
                } else if val.hasPrefix("@") && pendingMember != nil {
                    pendingMember!.company = val
                } else {
                    if let m = pendingMember, m.name != "Add" { info.members.append(m) }
                    pendingMember = nil
                }
            }
            if let m = pendingMember, m.name != "Add" { info.members.append(m) }
        }
    }
    for row in rows {
        for cell in axChildren(row) {
            let els = axChildren(cell)
            var foundNotice = false
            for el in els {
                let val = axValue(el, kAXValueAttribute) as? String ?? ""
                if val == "Group Notice" { foundNotice = true; continue }
                if foundNotice && !val.isEmpty { info.notice = val; break }
            }
        }
    }
    for row in rows {
        for cell in axChildren(row) {
            let els = axChildren(cell)
            let labels = els.compactMap { axValue($0, kAXValueAttribute) as? String }
            if let cb = els.first(where: { axRole($0) == "AXCheckBox" }) {
                let isOn = (axValue(cb, kAXValueAttribute) as? Int ?? 0) == 1
                if labels.contains("Mute Notifications") { info.isMuted = isOn }
                if labels.contains("Sticky on Top") { info.isSticky = isOn }
                if labels.contains("Save to Contacts") { info.isSaved = isOn }
                if labels.contains("On-screen Names") { info.showNames = isOn }
            }
        }
    }
    return info
}

func cmdMembers(_ win: AXUIElement, sg: AXUIElement, sg2: AXUIElement, chatName: String) {
    guard isGroupChat(sg2) else { fputs("'\(chatName)' is not a group chat\n", stderr); exit(1) }
    let count = getGroupMemberCount(sg2)
    guard clickDetailsButton(sg2) else { fputs("Cannot find Details button\n", stderr); exit(1) }
    usleep(1_000_000)
    defer {
        if let newSg2 = axChildren(sg).first(where: { axRole($0) == "AXSplitGroup" }) {
            clickDetailsButton(newSg2)
        }
    }
    guard let table = findDetailsTable(sg) else { fputs("Cannot find details panel\n", stderr); exit(1) }
    let info = parseDetailsTable(table, headerName: chatName, headerCount: count)
    if jsonMode {
        let mj = info.members.map { m in
            var s = "{\"name\":\"\(jesc(m.name))\""
            if let c = m.company { s += ",\"company\":\"\(jesc(c))\"" }
            s += "}"; return s
        }.joined(separator: ",")
        print("{\"group\":\"\(jesc(info.name))\",\"count\":\(info.memberCount),\"members\":[\(mj)]}")
    } else {
        print("Group: \(info.name) (\(info.memberCount) members)\n")
        for (i, m) in info.members.enumerated() {
            var line = "  \(i+1). \(m.name)"
            if let c = m.company { line += " \(c)" }
            print(line)
        }
    }
}

func cmdGroupInfo(_ win: AXUIElement, sg: AXUIElement, sg2: AXUIElement, chatName: String) {
    guard isGroupChat(sg2) else { fputs("'\(chatName)' is not a group chat\n", stderr); exit(1) }
    let count = getGroupMemberCount(sg2)
    guard clickDetailsButton(sg2) else { fputs("Cannot find Details button\n", stderr); exit(1) }
    usleep(1_000_000)
    defer {
        if let newSg2 = axChildren(sg).first(where: { axRole($0) == "AXSplitGroup" }) {
            clickDetailsButton(newSg2)
        }
    }
    guard let table = findDetailsTable(sg) else { fputs("Cannot find details panel\n", stderr); exit(1) }
    let info = parseDetailsTable(table, headerName: chatName, headerCount: count)
    if jsonMode {
        print("{\"name\":\"\(jesc(info.name))\",\"members\":\(info.memberCount),\"notice\":\"\(jesc(info.notice))\",\"muted\":\(info.isMuted),\"sticky\":\(info.isSticky),\"saved\":\(info.isSaved),\"showNames\":\(info.showNames)}")
    } else {
        print("Group: \(info.name)")
        print("Members: \(info.memberCount)")
        print("Notice: \(info.notice.isEmpty ? "(none)" : info.notice)")
        print("Muted: \(info.isMuted ? "Yes" : "No")")
        print("Sticky: \(info.isSticky ? "Yes" : "No")")
        print("Saved: \(info.isSaved ? "Yes" : "No")")
        print("Show Names: \(info.showNames ? "Yes" : "No")")
        print("\nMembers:")
        for (i, m) in info.members.enumerated() {
            var line = "  \(i+1). \(m.name)"
            if let c = m.company { line += " \(c)" }
            print(line)
        }
    }
}


// ══════════════════════════════════════════
// CONTEXT MENU MODULE
// ══════════════════════════════════════════

func findMsgTable(_ sg2: AXUIElement) -> AXUIElement? {
    for child in axChildren(sg2) {
        if axRole(child) == "AXScrollArea" {
            for inner in axChildren(child) {
                if axRole(inner) == "AXTable" {
                    if let d = axValue(inner, kAXDescriptionAttribute) as? String, d == "Messages" {
                        return inner
                    }
                }
            }
        }
    }
    return nil
}

func findMsgElements(_ table: AXUIElement) -> [(el: AXUIElement, name: String)] {
    var msgs: [(el: AXUIElement, name: String)] = []
    let rows = axChildren(table).filter { axRole($0) == "AXRow" }
    for row in rows {
        for cell in axChildren(row) {
            for el in axChildren(cell) {
                if let n = axName(el), n.contains("Said:") {
                    msgs.append((el: el, name: n))
                }
            }
        }
    }
    return msgs
}

func findMenuInTree(_ root: AXUIElement, depth: Int = 0) -> AXUIElement? {
    if depth > 12 { return nil }
    if axRole(root) == "AXMenu" {
        if axChildren(root).filter({ axRole($0) == "AXMenuItem" }).count >= 5 { return root }
    }
    for c in axChildren(root) { if let m = findMenuInTree(c, depth: depth+1) { return m } }
    return nil
}

func openContextMenu(_ el: AXUIElement) -> Bool {
    let result = AXUIElementPerformAction(el, "AXShowMenu" as CFString)
    return result == .success
}

func clickMenuItem(_ win: AXUIElement, action: String) -> Bool {
    guard let menu = findMenuInTree(win) else { return false }
    let items = axChildren(menu).filter { axRole($0) == "AXMenuItem" }
    // Use contains for matching (handles trailing spaces like "Copy        ")
    if let item = items.first(where: { 
        guard let n = axName($0) else { return false }
        return n.trimmingCharacters(in: .whitespaces) == action
    }) {
        AXUIElementPerformAction(item, kAXPressAction as CFString)
        return true
    }
    return false
}

func dismissMenu() {
    let p = Process(); p.executableURL = URL(fileURLWithPath:"/usr/bin/osascript")
    p.arguments = ["-e","tell application \"System Events\" to key code 53"]
    try? p.run(); p.waitUntilExit()
}

func performMenuAction(win: AXUIElement, sg: AXUIElement, sg2: AXUIElement, msgIndex: Int, action: String) -> Bool {
    guard let table = findMsgTable(sg2) else { fputs("No message table\n", stderr); return false }
    let msgs = findMsgElements(table)
    guard !msgs.isEmpty else { fputs("No messages found\n", stderr); return false }
    
    // msgIndex: -1 = last, -2 = second to last, 1 = first, etc.
    let idx: Int
    if msgIndex < 0 {
        idx = msgs.count + msgIndex
    } else {
        idx = msgIndex - 1
    }
    guard idx >= 0, idx < msgs.count else { fputs("Message index out of range (\(msgs.count) messages)\n", stderr); return false }
    
    let target = msgs[idx]
    
    // Try AXShowMenu on target, if fails try nearby messages
    var opened = false
    if openContextMenu(target.el) {
        opened = true
    } else {
        // Try adjacent messages
        for offset in [-1, 1, -2, 2] {
            let altIdx = idx + offset
            if altIdx >= 0, altIdx < msgs.count {
                if openContextMenu(msgs[altIdx].el) {
                    fputs("Note: menu opened on adjacent message: \(msgs[altIdx].name.prefix(40))\n", stderr)
                    opened = true
                    break
                }
            }
        }
    }
    
    guard opened else { fputs("Cannot open context menu\n", stderr); return false }
    usleep(600_000)
    
    if clickMenuItem(win, action: action) {
        usleep(300_000)
        return true
    } else {
        dismissMenu()
        fputs("'\(action)' not found in menu\n", stderr)
        return false
    }
}

// -- CMD: quote <chat> [msgIndex] [reply] --
func cmdQuote(_ win: AXUIElement, sg: AXUIElement, sg2: AXUIElement, chatName: String, msgIndex: Int = -1, reply: String? = nil) {
    guard performMenuAction(win: win, sg: sg, sg2: sg2, msgIndex: msgIndex, action: "Quote") else { exit(1) }
    print("Quote activated")
    
    // If reply provided, type it and send
    if let text = reply, !text.isEmpty {
        usleep(300_000)
        // Find text input and type
        let inputArea = findTextInput(sg2)
        if let input = inputArea {
            AXUIElementSetAttributeValue(input, kAXValueAttribute as CFString, text as CFTypeRef)
            usleep(200_000)
            // Press Enter to send
            let p = Process(); p.executableURL = URL(fileURLWithPath:"/usr/bin/osascript")
            p.arguments = ["-e","tell application \"System Events\" to key code 36"]
            try? p.run(); p.waitUntilExit()
            print("Reply sent: \(text)")
        } else {
            print("Quote set. Type your reply manually.")
        }
    }
}

func findTextInput(_ sg2: AXUIElement) -> AXUIElement? {
    for child in axChildren(sg2) {
        if axRole(child) == "AXTextArea" || axRole(child) == "AXTextField" {
            return child
        }
        // Search one level deeper
        for sub in axChildren(child) {
            if axRole(sub) == "AXTextArea" || axRole(sub) == "AXTextField" {
                return sub
            }
        }
    }
    return nil
}

// -- CMD: msgaction <chat> <action> [msgIndex] --
func cmdMsgAction(_ win: AXUIElement, sg: AXUIElement, sg2: AXUIElement, chatName: String, action: String, msgIndex: Int = -1) {
    let validActions = ["Copy", "Enlarge", "Translate", "Forward", "Favorite", "Select", "Quote", "Search", "Delete"]
    // Map shorthand to full name
    let mapped: String
    switch action.lowercased() {
    case "forward": mapped = "Forward..."
    case "select": mapped = "Select..."
    default: mapped = action.prefix(1).uppercased() + action.dropFirst().lowercased()
    }
    
    if performMenuAction(win: win, sg: sg, sg2: sg2, msgIndex: msgIndex, action: mapped) {
        print("\(mapped) executed")
    } else {
        exit(1)
    }
}


// ══════════════════════════════════════════
// TAB NAVIGATION MODULE
// ══════════════════════════════════════════

let tabMap: [(name: String, help: String, index: Int)] = [
    ("chats", "WeChat", 1),
    ("contacts", "Contacts", 2),
    ("favorites", "Favorites", 3),
    ("files", "Chat Files", 6),
    ("channels", "Channels", 7),
    ("search", "Search", 8),
    ("phone", "Phone", 5),
    ("mini", "Mini Programs", 9),
    ("settings", "Settings", 4),
]

func cmdTab(_ win: AXUIElement, tabName: String) {
    let children = axChildren(win)
    let name = tabName.lowercased()
    
    if name == "list" {
        print("Available tabs:")
        for t in tabMap {
            let child = t.index < children.count ? children[t.index] : nil
            let desc = child != nil ? (axValue(child!, kAXDescriptionAttribute) as? String ?? "") : ""
            print("  \(t.name.padding(toLength: 12, withPad: " ", startingAt: 0)) \(desc.isEmpty ? t.help : desc)")
        }
        return
    }
    
    guard let tab = tabMap.first(where: { $0.name == name || $0.help.lowercased() == name }) else {
        fputs("Unknown tab: \(tabName). Use 'wechat tab list' to see available tabs.\n", stderr)
        exit(1)
    }
    
    guard tab.index < children.count else {
        fputs("Tab index \(tab.index) out of range\n", stderr)
        exit(1)
    }
    
    let btn = children[tab.index]
    AXUIElementPerformAction(btn, kAXPressAction as CFString)
    usleep(300_000)
    print("Switched to \(tab.name)")
}

// ══════════════════════════════════════════
// @ MENTION MODULE
// ══════════════════════════════════════════

// Paste text via clipboard + Cmd+V (works with any language/input method)
func pasteText(_ text: String) {
    // Save current clipboard
    let saveTask = Process()
    saveTask.executableURL = URL(fileURLWithPath: "/usr/bin/pbpaste")
    let savePipe = Pipe()
    saveTask.standardOutput = savePipe
    try? saveTask.run(); saveTask.waitUntilExit()
    let savedClip = savePipe.fileHandleForReading.readDataToEndOfFile()
    
    // Copy text to clipboard
    let copyTask = Process()
    copyTask.executableURL = URL(fileURLWithPath: "/usr/bin/pbcopy")
    let copyPipe = Pipe()
    copyTask.standardInput = copyPipe
    try? copyTask.run()
    copyPipe.fileHandleForWriting.write(text.data(using: .utf8)!)
    copyPipe.fileHandleForWriting.closeFile()
    copyTask.waitUntilExit()
    usleep(100_000)
    
    // Cmd+V to paste
    let osa = Process()
    osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    osa.arguments = ["-e", "tell application \"System Events\" to keystroke \"v\" using command down"]
    try? osa.run(); osa.waitUntilExit()
    usleep(300_000)
    
    // Restore clipboard
    let restoreTask = Process()
    restoreTask.executableURL = URL(fileURLWithPath: "/usr/bin/pbcopy")
    let restorePipe = Pipe()
    restoreTask.standardInput = restorePipe
    try? restoreTask.run()
    restorePipe.fileHandleForWriting.write(savedClip)
    restorePipe.fileHandleForWriting.closeFile()
    restoreTask.waitUntilExit()
}

func cmdAt(_ win: AXUIElement, sg: AXUIElement, sg2: AXUIElement, member: String, message: String) {
    // Find input area
    var inputEl: AXUIElement?
    for child in axChildren(sg2) {
        let r = axRole(child) ?? ""
        if r == "AXTextArea" || r == "AXTextField" { inputEl = child; break }
        for sub in axChildren(child) {
            let sr = axRole(sub) ?? ""
            if sr == "AXTextArea" || sr == "AXTextField" { inputEl = sub; break }
            for sub2 in axChildren(sub) {
                if axRole(sub2) == "AXTextArea" || axRole(sub2) == "AXTextField" { inputEl = sub2; break }
            }
            if inputEl != nil { break }
        }
        if inputEl != nil { break }
    }
    
    guard inputEl != nil else {
        fputs("Cannot find input area\n", stderr)
        exit(1)
    }
    
    // Focus the input
    AXUIElementSetAttributeValue(inputEl!, kAXFocusedAttribute as CFString, true as CFTypeRef)
    usleep(200_000)
    
    // Type @ via clipboard paste (works regardless of input method)
    pasteText("@")
    usleep(800_000)
    
    // Type member name via clipboard paste (supports Chinese)
    if !member.isEmpty {
        pasteText(member)
        usleep(600_000)
        
        // Press Enter to select the member from picker
        let osa3 = Process()
        osa3.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        osa3.arguments = ["-e", "tell application \"System Events\" to key code 36"]
        try? osa3.run(); osa3.waitUntilExit()
        usleep(300_000)
    }
    
    // Type the message via clipboard paste and send
    if !message.isEmpty {
        pasteText(message)
        usleep(200_000)
        
        // Press Enter to send
        let osa5 = Process()
        osa5.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        osa5.arguments = ["-e", "tell application \"System Events\" to key code 36"]
        try? osa5.run(); osa5.waitUntilExit()
        print("Sent @\(member) \(message)")
    } else {
        print("@\(member) inserted. Type your message.")
    }
}
// ══════════════════════════════════════════
// PIN/MUTE TOGGLE MODULE  
// ══════════════════════════════════════════

func cmdToggleSetting(_ win: AXUIElement, sg: AXUIElement, sg2: AXUIElement, setting: String) {
    // Open details panel
    let topBar = axChildren(sg2)
    var detailsBtn: AXUIElement?
    for el in topBar {
        if axRole(el) == "AXButton" {
            let d = axValue(el, kAXDescriptionAttribute) as? String ?? ""
            if d.contains("Details") || d.contains("detail") || d.contains("Chat Info") {
                detailsBtn = el
                break
            }
        }
    }
    
    guard let btn = detailsBtn else {
        fputs("Cannot find Details button\n", stderr)
        exit(1)
    }
    
    AXUIElementPerformAction(btn, kAXPressAction as CFString)
    usleep(800_000)
    
    // Find the toggle in details panel
    let outerSG = axChildren(sg).first(where: { axRole($0) == "AXSplitGroup" }) ?? sg2
    let allSGs = axChildren(sg).filter { axRole($0) == "AXSplitGroup" || axRole($0) == "AXScrollArea" }
    
    var found = false
    for container in axChildren(sg) {
        func searchToggle(_ root: AXUIElement, depth: Int = 0) {
            if depth > 8 || found { return }
            let r = axRole(root) ?? ""
            let n = axName(root) ?? ""
            let d = axValue(root, kAXDescriptionAttribute) as? String ?? ""
            
            if (r == "AXCheckBox" || r == "AXSwitch") && 
               (n.lowercased().contains(setting.lowercased()) || d.lowercased().contains(setting.lowercased())) {
                AXUIElementPerformAction(root, kAXPressAction as CFString)
                print("Toggled \(setting)")
                found = true
                return
            }
            for child in axChildren(root) { searchToggle(child, depth: depth + 1) }
        }
        searchToggle(container)
        if found { break }
    }
    
    if !found {
        fputs("'\(setting)' toggle not found\n", stderr)
    }
    
    // Close details panel
    AXUIElementPerformAction(btn, kAXPressAction as CFString)
}


// ══════════════════════════════════════════
// FILE SEND MODULE
// ══════════════════════════════════════════

func cmdSendFile(_ win: AXUIElement, sg: AXUIElement, sg2: AXUIElement, filePath: String) {
    let fm = FileManager.default
    let expandedPath = NSString(string: filePath).expandingTildeInPath
    guard fm.fileExists(atPath: expandedPath) else {
        fputs("File not found: \(expandedPath)\n", stderr)
        exit(1)
    }
    
    let url = URL(fileURLWithPath: expandedPath)
    
    // Copy file to clipboard
    let pb = NSPasteboard.general
    pb.clearContents()
    pb.writeObjects([url as NSURL])
    print("File copied to clipboard: \(url.lastPathComponent)")
    
    // Focus input area
    var inputEl: AXUIElement?
    for child in axChildren(sg2) {
        if axRole(child) == "AXScrollArea" {
            for sub in axChildren(child) {
                if axRole(sub) == "AXTextArea" { inputEl = sub; break }
            }
        }
        if inputEl != nil { break }
    }
    guard let input = inputEl else { fputs("Cannot find input area\n", stderr); exit(1) }
    AXUIElementSetAttributeValue(input, kAXFocusedAttribute as CFString, true as CFTypeRef)
    usleep(200_000)
    
    // Paste (Cmd+V)
    let osa = Process()
    osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    osa.arguments = ["-e", "tell application \"System Events\" to keystroke \"v\" using command down"]
    try? osa.run(); osa.waitUntilExit()
    usleep(500_000)
    
    // Press Enter to send
    let osa2 = Process()
    osa2.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    osa2.arguments = ["-e", "tell application \"System Events\" to key code 36"]
    try? osa2.run(); osa2.waitUntilExit()
    print("File sent: \(url.lastPathComponent)")
}

// ══════════════════════════════════════════
// SENDIMG - send image with clipboard paste
// ══════════════════════════════════════════

func cmdSendImg(_ win: AXUIElement, sg: AXUIElement, sg2: AXUIElement, imgPath: String) {
    let expandedPath = NSString(string: imgPath).expandingTildeInPath
    guard let img = NSImage(contentsOfFile: expandedPath) else {
        fputs("Cannot load image: \(expandedPath)\n", stderr)
        exit(1)
    }
    
    let pb = NSPasteboard.general
    pb.clearContents()
    pb.writeObjects([img])
    print("Image copied to clipboard")
    
    var inputEl: AXUIElement?
    for child in axChildren(sg2) {
        if axRole(child) == "AXScrollArea" {
            for sub in axChildren(child) {
                if axRole(sub) == "AXTextArea" { inputEl = sub; break }
            }
        }
        if inputEl != nil { break }
    }
    guard let input = inputEl else { fputs("Cannot find input area\n", stderr); exit(1) }
    AXUIElementSetAttributeValue(input, kAXFocusedAttribute as CFString, true as CFTypeRef)
    usleep(200_000)
    
    let osa = Process()
    osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    osa.arguments = ["-e", "tell application \"System Events\" to keystroke \"v\" using command down"]
    try? osa.run(); osa.waitUntilExit()
    usleep(500_000)
    
    let osa2 = Process()
    osa2.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    osa2.arguments = ["-e", "tell application \"System Events\" to key code 36"]
    try? osa2.run(); osa2.waitUntilExit()
    print("Image sent")
}

// ══════════════════════════════════════════
// STICKER - open sticker panel
// ══════════════════════════════════════════

func cmdSticker(_ sg2: AXUIElement) {
    for child in axChildren(sg2) {
        if axRole(child) == "AXButton" {
            let n = axName(child) ?? ""
            if n == "Stickers" {
                AXUIElementPerformAction(child, kAXPressAction as CFString)
                print("Sticker panel opened")
                return
            }
        }
    }
    fputs("Sticker button not found\n", stderr)
}

// ══════════════════════════════════════════
// SCREENSHOT - trigger screenshot
// ══════════════════════════════════════════

func cmdScreenshot(_ sg2: AXUIElement) {
    for child in axChildren(sg2) {
        if axRole(child) == "AXButton" {
            let n = axName(child) ?? ""
            if n == "Screenshot" {
                AXUIElementPerformAction(child, kAXPressAction as CFString)
                print("Screenshot mode activated")
                return
            }
        }
    }
    fputs("Screenshot button not found\n", stderr)
}

// ══════════════════════════════════════════
// VOICE CALL
// ══════════════════════════════════════════

func cmdVoiceCall(_ sg2: AXUIElement) {
    for child in axChildren(sg2) {
        if axRole(child) == "AXButton" {
            let n = axName(child) ?? ""
            if n == "Voice Call" {
                AXUIElementPerformAction(child, kAXPressAction as CFString)
                print("Voice call initiated")
                return
            }
        }
    }
    fputs("Voice Call button not found\n", stderr)
}

// ══════════════════════════════════════════
// SEARCH CHAT HISTORY
// ══════════════════════════════════════════

func cmdSearchHistory(_ sg2: AXUIElement) {
    for child in axChildren(sg2) {
        if axRole(child) == "AXButton" {
            let n = axName(child) ?? ""
            if n == "Search Chat History" {
                AXUIElementPerformAction(child, kAXPressAction as CFString)
                print("Chat history search opened")
                return
            }
        }
    }
    fputs("Search Chat History button not found\n", stderr)
}


// ══════════════════════════════════════════
// FORWARD MODULE
// ══════════════════════════════════════════

func cmdForward(_ win: AXUIElement, sg: AXUIElement, sg2: AXUIElement, targetChat: String) {
    // Step 1: Right-click last message -> Forward
    guard let table = axChildren(sg2).first(where: { axRole($0) == "AXScrollArea" }) else {
        fputs("Cannot find messages area\n", stderr); exit(1)
    }
    let rows = axChildren(axChildren(table).first(where: { axRole($0) == "AXTable" }) ?? table)
    
    var menuOpened = false
    for row in rows.reversed() {
        let msgs = axChildren(row)
        for msg in msgs {
            let r = axRole(msg) ?? ""
            if r == "AXCell" || r == "AXUnknown" || r == "AXGroup" {
                let err = AXUIElementPerformAction(msg, "AXShowMenu" as CFString)
                if err == .success {
                    usleep(600_000)
                    menuOpened = true
                    break
                }
                for sub in axChildren(msg) {
                    let e2 = AXUIElementPerformAction(sub, "AXShowMenu" as CFString)
                    if e2 == .success {
                        usleep(600_000)
                        menuOpened = true
                        break
                    }
                }
            }
            if menuOpened { break }
        }
        if menuOpened { break }
    }
    
    guard menuOpened else { fputs("Cannot open context menu\n", stderr); exit(1) }
    
    // Find Forward menu item
    guard let wins = axValue(AXUIElementCreateApplication(
        NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.tencent.xinWeChat" })!.processIdentifier
    ), kAXWindowsAttribute) as? [AXUIElement] else { exit(1) }
    
    var forwardItem: AXUIElement?
    func findMenuItem(_ el: AXUIElement, depth: Int = 0) {
        if depth > 6 || forwardItem != nil { return }
        let r = axRole(el) ?? ""
        if r == "AXMenuItem" {
            let n = axName(el) ?? ""
            if n.trimmingCharacters(in: .whitespaces).hasPrefix("Forward") {
                forwardItem = el
                return
            }
        }
        for c in axChildren(el) { findMenuItem(c, depth: depth + 1) }
    }
    for w in wins { findMenuItem(w) }
    
    guard let fwd = forwardItem else {
        // Dismiss menu
        let osa = Process()
        osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        osa.arguments = ["-e", "tell application \"System Events\" to key code 53"]
        try? osa.run(); osa.waitUntilExit()
        fputs("Forward menu item not found\n", stderr); exit(1)
    }
    
    AXUIElementPerformAction(fwd, kAXPressAction as CFString)
    usleep(800_000)
    
    // Now a forward dialog should appear - type target chat name
    let osa = Process()
    osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    osa.arguments = ["-e", "tell application \"System Events\" to keystroke \"\(targetChat)\""]
    try? osa.run(); osa.waitUntilExit()
    usleep(800_000)
    
    // Press Enter to select, then Enter to confirm
    let osa2 = Process()
    osa2.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    osa2.arguments = ["-e", "tell application \"System Events\" to key code 36"]
    try? osa2.run(); osa2.waitUntilExit()
    usleep(500_000)
    
    let osa3 = Process()
    osa3.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    osa3.arguments = ["-e", "tell application \"System Events\" to key code 36"]
    try? osa3.run(); osa3.waitUntilExit()
    
    print("Forwarded to \(targetChat)")
}

// ══════════════════════════════════════════
// AUTOREPLY MODULE
// ══════════════════════════════════════════

func cmdAutoReply(_ win: AXUIElement, sg: AXUIElement, rules: [(keyword: String, reply: String)], duration: Int = 60) {
    print("AutoReply active for \(duration)s with \(rules.count) rule(s):")
    for r in rules { print("  \"\(r.keyword)\" -> \"\(r.reply)\"") }
    
    var seen = Set<String>()
    let startTime = Date()
    
    while Date().timeIntervalSince(startTime) < Double(duration) {
        // Check for unread chats
        let chatList = axChildren(sg).first(where: { axRole($0) == "AXScrollArea" })
        guard let cl = chatList else { usleep(2_000_000); continue }
        let table = axChildren(cl).first(where: { axRole($0) == "AXTable" }) ?? cl
        
        for row in axChildren(table) {
            var chatName = ""
            var lastMsg = ""
            var hasUnread = false
            
            func scan(_ el: AXUIElement, d: Int = 0) {
                if d > 4 { return }
                let r = axRole(el) ?? ""
                let v = axValue(el, kAXValueAttribute) as? String ?? ""
                let desc = axValue(el, kAXDescriptionAttribute) as? String ?? ""
                
                if r == "AXStaticText" && !v.isEmpty {
                    if chatName.isEmpty { chatName = v }
                    else if lastMsg.isEmpty { lastMsg = v }
                }
                if desc.contains("unread") || desc.contains("New Messages") { hasUnread = true }
                for c in axChildren(el) { scan(c, d: d + 1) }
            }
            scan(row)
            
            if hasUnread && !chatName.isEmpty {
                let msgKey = "\(chatName):\(lastMsg)"
                if seen.contains(msgKey) { continue }
                seen.insert(msgKey)
                
                for rule in rules {
                    if lastMsg.lowercased().contains(rule.keyword.lowercased()) {
                        print("[\(chatName)] matched \"\(rule.keyword)\" -> replying \"\(rule.reply)\"")
                        // Open chat, send reply
                        cmdOpen(sg, query: chatName)
                        usleep(500_000)
                        cmdSend(sg, name: chatName, message: rule.reply)
                        usleep(300_000)
                        break
                    }
                }
            }
        }
        usleep(2_000_000) // Check every 2s
    }
    print("AutoReply ended after \(duration)s")
}

// ══════════════════════════════════════════
// CLEAR INPUT
// ══════════════════════════════════════════

func cmdClear(_ sg2: AXUIElement) {
    var inputEl: AXUIElement?
    for child in axChildren(sg2) {
        if axRole(child) == "AXScrollArea" {
            for sub in axChildren(child) {
                if axRole(sub) == "AXTextArea" { inputEl = sub; break }
            }
        }
        if inputEl != nil { break }
    }
    guard let input = inputEl else { fputs("Cannot find input area\n", stderr); exit(1) }
    AXUIElementSetAttributeValue(input, kAXFocusedAttribute as CFString, true as CFTypeRef)
    usleep(100_000)
    // Select all + delete
    let osa = Process()
    osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    osa.arguments = ["-e", "tell application \"System Events\"\nkeystroke \"a\" using command down\nkey code 51\nend tell"]
    try? osa.run(); osa.waitUntilExit()
    print("Input cleared")
}

// ══════════════════════════════════════════
// STATUS - show WeChat window status
// ══════════════════════════════════════════

func cmdStatus(_ win: AXUIElement, sg: AXUIElement) {
    let children = axChildren(win)
    var unreadCount = ""
    for c in children {
        let d = axValue(c, kAXDescriptionAttribute) as? String ?? ""
        if d.contains("unread") { unreadCount = d; break }
    }
    
    let chatList = axChildren(sg).first(where: { axRole($0) == "AXScrollArea" })
    let table = chatList.flatMap { axChildren($0).first(where: { axRole($0) == "AXTable" }) }
    let totalChats = table.map { axChildren($0).count } ?? 0
    
    // Current chat
    let sg2 = axChildren(sg).first(where: { axRole($0) == "AXSplitGroup" })
    var currentChat = "none"
    if let s = sg2 {
        for c in axChildren(s) {
            if axRole(c) == "AXStaticText" {
                let v = axValue(c, kAXValueAttribute) as? String ?? ""
                if !v.isEmpty { currentChat = v; break }
            }
        }
    }
    
    print("WeChat Status:")
    print("  Current chat: \(currentChat)")
    print("  Total chats: \(totalChats)")
    let unreadStr = unreadCount.isEmpty ? "No unread" : unreadCount
    print("  \(unreadStr)")
}

// ══════════════════════════════════════════
// HIDE/SHOW MODULE
// ══════════════════════════════════════════

func cmdHide() {
    let osa = Process()
    osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    osa.arguments = ["-e", "tell app \"System Events\" to set visible of process \"WeChat\" to false"]
    try? osa.run(); osa.waitUntilExit()
    print("WeChat hidden (background mode). All read commands still work.")
}

func cmdShow() {
    let osa = Process()
    osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    osa.arguments = ["-e", "tell app \"System Events\" to set visible of process \"WeChat\" to true"]
    try? osa.run(); osa.waitUntilExit()
    let osa2 = Process()
    osa2.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    osa2.arguments = ["-e", "tell app \"WeChat\" to activate"]
    try? osa2.run(); osa2.waitUntilExit()
    print("WeChat visible and focused.")
}

// WeChat 4.2: resolve the main window by its navigation buttons, regardless
// of which tab is active. Never treat Contacts or Favorites as chat rows.
func navigation(_ app: AXUIElement) -> AXUIElement? {
    for win in axChildren(app) where axRole(win) == "AXWindow" {
        for group in axChildren(win) where axRole(group) == "AXGroup" {
            if axChildren(group).contains(where: { axRole($0) == "AXButton" && ["微信","WeChat","Chats"].contains(axName($0) ?? "") }),
               child(group, "AXSplitGroup") != nil { return group }
        }
    }
    return nil
}

func cliError(_ message: String) -> Never {
    fputs("Error: \(message)\n", stderr)
    exit(1)
}

func outputJSON(_ object: Any) {
    guard let data = try? JSONSerialization.data(withJSONObject: object) else { cliError("Invalid JSON output") }
    print(String(decoding: data, as: UTF8.self))
}

let modernTabs = ["chats":["微信","WeChat","Chats"],"contacts":["通讯录","Contacts"],
                  "favorites":["收藏","Favorites"],"discover":["发现","Discover"],
                  "phone":["手机","Phone"],"settings":["更多","More"]]

func selectTab(_ nav: AXUIElement, _ tab: String) {
    guard let labels = modernTabs[tab],
          let button = axChildren(nav).first(where: { axRole($0) == "AXButton" && labels.contains(axName($0) ?? "") }),
          clickChatRow(child(button,"AXButton") ?? button) || clickChatRow(button) else {
        cliError("Cannot select tab '\(tab)'. Use wechat tab list.")
    }
    usleep(500_000)
}

// The directory list is virtualized. Search rows have identifiers, while
// section headers and "show more" links are also exposed as static text.
func contactMatches(_ rows: [(label: String, item: Bool)], query: String) -> [Contact] {
    let sections = ["联系人", "Contacts", "最常使用", "Frequently Used", "Most Used"]
    var section: String?
    var exact: [Contact] = []
    var partial: [Contact] = []
    for row in rows {
        if !row.item {
            section = sections.contains(row.label) ? row.label : nil
            continue
        }
        guard let group = section, row.label.localizedCaseInsensitiveContains(query) else { continue }
        let contact = Contact(name:row.label, group:group, isGroupHeader:false)
        if row.label.localizedCaseInsensitiveCompare(query) == .orderedSame {
            exact.append(contact)
        } else {
            partial.append(contact)
        }
    }
    // A frequent result can also be listed in Contacts. Preserve distinct
    // contacts with identical display names within the Contacts section.
    let all = exact + partial
    let names = Set(all.filter { ["联系人","Contacts"].contains($0.group) }.map { $0.name })
    return all.filter { ["联系人","Contacts"].contains($0.group) || !names.contains($0.name) }
}

func searchDirectory(_ app: AXUIElement, client: NSRunningApplication, query: String) -> [Contact]? {
    guard client.isActive, beginSearch(app, pid:client.processIdentifier, name:query) else { return nil }
    defer { dismissPopup(app) }
    var previous: [String] = []
    var matches: [Contact]?
    for _ in 0..<12 {
        usleep(150_000)
        guard let field = axValue(app,kAXFocusedUIElementAttribute),
              axAXValue(field as! AXUIElement) == query else { continue }
        let lists = axChildren(app).compactMap { child($0,"AXList") }
        guard lists.count == 1 else { continue }
        let rows = axChildren(lists[0]).compactMap { row -> (label:String,item:Bool)? in
            guard let title = axName(row), !title.isEmpty else { return nil }
            let id = axValue(row,"AXIdentifier") as? String ?? ""
            return (title,id.hasPrefix("search_item_"))
        }
        let labels = rows.map { $0.label }
        let found = contactMatches(rows, query:query)
        if !found.isEmpty && labels == previous { return found }
        if !rows.isEmpty { matches = found }
        previous = labels
    }
    return matches
}

func modernDirectory(_ app: AXUIElement, client: NSRunningApplication, nav: AXUIElement, command: String, query: String) {
    let favorites = command == "favorites"
    selectTab(nav, favorites ? "favorites" : "contacts")
    if command == "contacts" && !query.isEmpty {
        let results = searchDirectory(app, client:client, query:query)
        selectTab(nav, "chats")
        guard let results = results else { cliError("WeChat contact search unavailable. Retry after opening Contacts.") }
        printContacts([],results,searchQuery:query)
        return
    }
    guard let pane = sidebarPane(app), let list = child(pane, "AXList") else { cliError("Directory is unavailable") }
    let labels = axChildren(list).compactMap(axName).filter { !$0.isEmpty }
    selectTab(nav, "chats")
    if favorites {
        if jsonMode { outputJSON(labels.map { ["name": $0] }) }
        else { for label in labels { print(label) } }
        return
    }
    var categories: [ContactCategory] = []
    var contacts: [Contact] = []
    var group = ""
    for label in labels {
        if group.isEmpty, let range = label.range(of: #"[0-9]+$"#, options: .regularExpression),
           let count = Int(label[range]), range.lowerBound != label.startIndex {
            categories.append(ContactCategory(name:String(label[..<range.lowerBound]), count:count, collapsed:true))
            continue
        }
        let section = label.range(of: #"^[A-Z#]$"#, options:.regularExpression) != nil
        if section { group = label }
        contacts.append(Contact(name:label, group:group, isGroupHeader:section))
    }
    if command == "groups" { printContactGroups(categories, contacts) }
    else { printContacts(categories, contacts, searchQuery: query.isEmpty ? nil : query) }
}

func modernGroup(_ app: AXUIElement, name: String, command: String) {
    guard let header = chatHeader(app), let label = child(header, "AXStaticText"),
          let title = axName(label) ?? axAXValue(label) else { cliError("Missing chat header") }
    let count = Int(title.dropFirst(name.count).filter { $0.isNumber }) ?? 0
    if command == "isgroup" {
        if jsonMode { outputJSON(["isGroup": count > 0,"members":count]) }
        else { print(count > 0 ? "Yes - group chat (\(count) members)" : "No - private chat") }
        return
    }
    guard count > 0 else { cliError("Not a group: \(name)") }
    let chat = sidebarChats(app)?.first { $0.name == name }
    if command == "groupinfo" {
        var info: [String:Any] = ["name":name,"members":count]
        if let chat = chat { info["muted"] = chat.muted; info["sticky"] = chat.sticky }
        if jsonMode { outputJSON(info) }
        else { print("Group: \(name)\nMembers: \(count)"); if let chat = chat { print("Muted: \(chat.muted)\nSticky: \(chat.sticky)") } }
        return
    }
    let opened = child(header,"AXList") == nil
    if opened {
        guard let button = axChildren(header).first(where:{ ["聊天信息","Chat Info"].contains(axName($0) ?? "") }),
              clickChatRow(child(button,"AXButton") ?? button) || clickChatRow(button) else { cliError("Cannot open Chat Info") }
        usleep(600_000)
    }
    guard let list = child(header,"AXList") else { cliError("Group member list unavailable") }
    let names = axChildren(list).compactMap(axName).filter { !["添加","移出","Add","Remove"].contains($0) }
    if opened { dismissPopup(app) }
    if jsonMode { outputJSON(["group":name,"count":count,"members":names.map{["name":$0]}]) }
    else { print("Group: \(name) (\(count) members)"); for (i,n) in names.enumerated() { print("\(i+1). \(n)") } }
}

func dismissPopup(_ app: AXUIElement) {
    var pid: pid_t = 0
    guard AXUIElementGetPid(app, &pid) == .success else { return }
    for down in [true,false] { CGEvent(keyboardEventSource:nil, virtualKey:53, keyDown:down)?.postToPid(pid) }
    usleep(200_000)
}

func activeSheet(_ app: AXUIElement) -> AXUIElement? {
    axChildren(app).compactMap { child($0,"AXSheet") }.first
}

func confirmSheet(_ app: AXUIElement, sheet: AXUIElement, client: NSRunningApplication) {
    guard client.isActive, let button = axChildren(sheet).first(where: {
        axRole($0) == "AXButton" && ["发送","Send"].contains(axName($0) ?? "")
    }), axValue(button,kAXEnabledAttribute) as? Bool == true, clickChatRow(button) else {
        cliError("Cannot confirm the Send button. Check the dialog.")
    }
    for _ in 0..<20 { usleep(100_000); if activeSheet(app) == nil { return } }
    cliError("Submission status unknown. Check WeChat before retrying.")
}

func forwardPicker(_ app: AXUIElement, client: NSRunningApplication, target: String?, dry: Bool) {
    for _ in 0..<12 { usleep(100_000); if activeSheet(app) != nil { break } }
    guard let sheet = activeSheet(app), let field = child(sheet,"AXTextArea"),
          ["搜索","Search"].contains(axName(field) ?? "") else { cliError("Forward dialog unavailable") }
    func abortForward(_ reason: String) -> Never {
        if let cancel = axChildren(sheet).first(where:{ ["取消","Cancel"].contains(axName($0) ?? "") }) {
            _ = clickChatRow(cancel)
        }
        cliError(reason)
    }
    if let target = target {
        guard AXUIElementSetAttributeValue(field,kAXValueAttribute as CFString,target as CFString) == .success else { abortForward("Cannot search recipients") }
        usleep(700_000)
        guard let list = child(sheet,"AXList") else { abortForward("No recipient results") }
        let rows = axChildren(list).filter { axRole($0) == "AXCheckBox" && axName($0) == target }
        guard rows.count == 1 else { abortForward("Expected one exact recipient. Nothing forwarded.") }
        guard client.isActive, axName(rows[0]) == target, clickChatRow(rows[0]) else { abortForward("Cannot select recipient") }
        usleep(400_000)
        let selected = axChildren(list).filter {
            axRole($0) == "AXCheckBox" && axValue($0, kAXValueAttribute) as? Bool == true
        }
        guard selected.count == 1, axName(selected[0]) == target else {
            abortForward("Cannot verify selected recipient. Nothing forwarded.")
        }
        if !dry {
            confirmSheet(app, sheet:sheet, client:client)
            if jsonMode { outputJSON(["ok":true,"forwarded":target]) } else { print("Forward submitted to \(target)") }
            return
        }
    }
    if dry {
        guard let cancel = axChildren(sheet).first(where:{ ["取消","Cancel"].contains(axName($0) ?? "") }), clickChatRow(cancel) else { cliError("Close the forward dialog manually. Nothing forwarded.") }
        for _ in 0..<15 { usleep(100_000); if activeSheet(app) == nil { break } }
        guard activeSheet(app) == nil else { cliError("Forward dialog still open. Nothing sent.") }
    }
    if jsonMode { outputJSON(["picker":!dry,"dryRun":dry,"sent":false]) }
    else { print(dry ? "Forward check passed. Nothing sent." : "Select a recipient in WeChat. Nothing sent yet.") }
}

func modernMessageAction(_ app: AXUIElement, client: NSRunningApplication, chat: String, action: String, target: String?, dry: Bool) {
    let labels = ["forward":["转发...","转发…","转发","Forward...","Forward…"], "copy":["复制","Copy"],
                  "enlarge":["放大阅读","Enlarge"], "translate":["翻译","Translate"], "favorite":["收藏","Favorite"],
                  "select":["多选","Select..."], "quote":["引用","Quote"], "search":["搜一搜","Search"], "delete":["删除","Delete"]]
    guard let options = labels[action] else { cliError("Unknown message action: \(action)") }
    guard activeSheet(app) == nil, let header = chatHeader(app), let body = child(header,"AXSplitGroup"),
          let list = child(body,"AXList"), let row = axChildren(list).last, let text = axName(row),
          !text.isEmpty, axRole(row) == "AXStaticText" else { cliError("Close open dialogs and select a chat with messages") }
    if action == "quote" {
        guard activateQuote(app,client:client,name:chat,body:body,list:list,text:text) else { cliError("Cannot verify quote") }
    } else if !chooseMessageItem(app,client:client,name:chat,list:list,row:row,labels:options) {
        cliError("No \(action) menu item on the last visible message")
    }
    if action == "forward" { forwardPicker(app,client:client,target:target,dry:dry); return }
    if jsonMode { outputJSON(["action":action,"ok":true]) } else { print("Selected \(action)") }
}

struct ChatSearchRequest {
    let name: String
    let keyword: String

    init?(_ args: [String]) {
        let separator = args.firstIndex(of: "--")
        let end = separator ?? 1
        name = args.prefix(end).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        keyword = args.dropFirst(separator.map { $0 + 1 } ?? 1).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, separator == nil || !keyword.isEmpty else { return nil }
    }

    func matchesWindow(_ title: String) -> Bool {
        // WeChat 4.2 appends the member count to group history titles.
        let base = title.replacingOccurrences(of: #"\s*\([0-9]+\)$"#, with: "", options: .regularExpression)
        return ["\"\(name)\"的聊天记录", "“\(name)”的聊天记录", "Chat History with \(name)",
                "Chat History of \"\(name)\""].contains(base)
    }
}

func searchChatHistory(_ app: AXUIElement, client: NSRunningApplication, request: ChatSearchRequest) {
    func historyWindow() -> AXUIElement? {
        axChildren(app).first { axRole($0) == "AXWindow" && request.matchesWindow(axName($0) ?? "") }
    }
    if historyWindow() == nil {
        openSidebar(app, client: client, name: request.name, announce: false)
        guard let header = chatHeader(app), let button = axChildren(header).first(where: {
            axRole($0) == "AXButton" && ["聊天记录","Search Chat History","Chat History"].contains(axName($0) ?? "")
        }), currentTitle(app) == request.name, clickChatRow(button) else {
            cliError("Cannot open Chat History for \(request.name)")
        }
    }
    for _ in 0..<20 {
        if let window = historyWindow(), child(window,"AXTextArea") != nil { break }
        usleep(100_000)
    }
    guard let window = historyWindow() else { cliError("Cannot verify the Chat History window for \(request.name)") }
    AXUIElementPerformAction(window, kAXRaiseAction as CFString)
    if request.keyword.isEmpty {
        if jsonMode { outputJSON(["ok":true, "chat":request.name, "action":"chatsearch"]) }
        else { print("Opened Chat History: \(request.name)") }
        return
    }
    // Never type into the conversation composer or submit a Return keystroke.
    guard let field = child(window,"AXTextArea"), ["搜索","Search"].contains(axName(field) ?? ""),
          AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, request.keyword as CFString) == .success else {
        cliError("Cannot fill the Chat History search field")
    }
    usleep(650_000)
    var previous: [String]?
    for _ in 0..<15 {
        usleep(150_000)
        guard let panel = historyWindow(), let search = child(panel,"AXTextArea"),
              axAXValue(search) == request.keyword else { continue }
        // Changing the keyword replaces the list itself. Resolve it again on each poll.
        let rows = child(panel,"AXList").map(axChildren) ?? []
        let matches = rows.compactMap { axName($0) ?? axAXValue($0) }
            .filter { $0.localizedCaseInsensitiveContains(request.keyword) }
        if !matches.isEmpty && matches == previous { break }
        previous = matches
    }
    guard let results = previous else { cliError("Cannot verify the Chat History search keyword") }
    if jsonMode { outputJSON(["chat":request.name, "keyword":request.keyword, "results":results]) }
    else if results.isEmpty { print("已在「\(request.name)」中搜索「\(request.keyword)」，请在微信聊天记录窗口查看结果。") }
    else { for (i, text) in results.enumerated() { print("\(i+1). \(text)") } }
}

func modernTools(_ app: AXUIElement, name: String, command: String) {
    guard let header = chatHeader(app), let body = child(header,"AXSplitGroup"), currentTitle(app) == name else { cliError("Chat toolbar unavailable") }
    if command == "clear" {
        guard let field = child(body,"AXTextArea"), editorMatches(field, name),
              AXUIElementSetAttributeValue(field,kAXValueAttribute as CFString,"" as CFString) == .success,
              axAXValue(field) == "" else { cliError("Cannot clear the message input") }
    } else {
        let labels = ["call":["语音通话","Voice Call"],
                      "sticker":["发送表情","Stickers"],"screenshot":["截图","Screenshot"]]
        guard let prefixes = labels[command], let button = (axChildren(header)+axChildren(body)).first(where:{ item in
            axRole(item) == "AXButton" && prefixes.contains(where:{ (axName(item) ?? "").hasPrefix($0) })
        }), clickChatRow(button) || child(button,"AXButton").map({clickChatRow($0)}) == true else { cliError("No accessible \(command) button in this chat") }
    }
    if jsonMode { outputJSON(["ok":true,"action":command]) } else { print("Activated \(command)") }
}
func replyRules() -> ([(keyword:String,reply:String)],Int) {
    // Usage: wechat autoreply <keyword1>:<reply1> [keyword2:reply2] [--duration 60]
    var dur = 60
    var ruleArgs = restArgs
    if let di = ruleArgs.firstIndex(of: "--duration"), di + 1 < ruleArgs.count {
        dur = Int(ruleArgs[di + 1]) ?? 60
        ruleArgs.remove(at: di + 1)
        ruleArgs.remove(at: di)
    }
    let rules: [(keyword: String, reply: String)] = ruleArgs.compactMap {
        let p = $0.components(separatedBy: ":")
        guard p.count >= 2 else { return nil }
        return (p[0], p.dropFirst().joined(separator: ":"))
    }
    if rules.isEmpty { fputs("Usage: wechat autoreply <keyword>:<reply> [--duration 60]\n", stderr); exit(1) }
    return (rules,dur)
}

struct AttachmentRequest {
    let name: String
    let path: String
    let dry: Bool

    init(_ arguments: [String]) {
        dry = arguments.contains("--dry-run")
        let args = arguments.filter { $0 != "--dry-run" }
        let separator = args.firstIndex(of: "--")
        let end = separator ?? 1
        let start = separator.map { $0 + 1 } ?? 1
        guard end > 0, start < args.count, separator != nil || args.count == 2 else {
            cliError("Usage: wechat \(command) [--dry-run] <chat> [--] <file>")
        }
        name = args.prefix(end).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        path = NSString(string: args.dropFirst(start).joined(separator: " ")).expandingTildeInPath
        guard !name.isEmpty, !path.isEmpty else { cliError("Usage: wechat \(command) <chat> [--] <file>") }
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &directory), !directory.boolValue,
              FileManager.default.isReadableFile(atPath: path) else { cliError("File unreadable: \(path)") }
    }
}

func sameImage(_ a: NSImage, _ b: NSImage) -> Bool {
    guard let first = a.cgImage(forProposedRect:nil, context:nil, hints:nil),
          let second = b.cgImage(forProposedRect:nil, context:nil, hints:nil),
          first.width == second.width, first.height == second.height else { return false }
    func pixels(_ image: CGImage) -> Data? {
        guard let ctx = CGContext(data:nil, width:image.width, height:image.height, bitsPerComponent:8,
                                  bytesPerRow:image.width * 4, space:CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(image, in:CGRect(x:0, y:0, width:image.width, height:image.height))
        guard let data = ctx.data else { return nil }
        return Data(bytes:data, count:image.width * image.height * 4)
    }
    guard let original = pixels(first) else { return false }
    return pixels(second) == original
}

func sendAttachment(_ app: AXUIElement, client: NSRunningApplication, request: AttachmentRequest, imageMode: Bool) {
    let name = request.name
    let url = URL(fileURLWithPath:request.path)
    let image = imageMode ? NSImage(contentsOf:url) : nil
    if imageMode && image == nil { cliError("Invalid image") }
    openSidebar(app,client:client,name:name,announce:false)
    usleep(300_000)
    guard let header = chatHeader(app), let body = child(header,"AXSplitGroup"),
          let input = child(body,"AXTextArea"), let list = child(body,"AXList"),
          let button = axChildren(body).first(where:{axRole($0) == "AXButton" && ["发送","Send"].contains(axName($0) ?? "")})
          else { cliError("Cannot locate the attachment editor") }
    func recipientOK() -> Bool {
        client.isActive && currentTitle(app) == name && editorMatches(input,name) &&
        quotePreview(body) == nil && sidebarChats(app)?.filter { $0.name == name }.count == 1
    }
    guard recipientOK(), let draft = axAXValue(input), draft.isEmpty || (imageMode && draft == "\u{fffc}") else {
        cliError("Check the recipient or existing draft. Nothing sent.")
    }
    let board = NSPasteboard.general
    func shortcut(_ key: CGKeyCode) {
        guard recipientOK(), let focus = axValue(app,"AXFocusedUIElement"), CFEqual(focus,input) else {
            cliError("Editor focus changed. Nothing sent.")
        }
        for down in [true,false] {
            let event = CGEvent(keyboardEventSource:nil,virtualKey:key,keyDown:down)
            event?.flags = .maskCommand
            event?.postToPid(client.processIdentifier)
        }
        usleep(200_000)
    }
    guard AXUIElementSetAttributeValue(input,kAXFocusedAttribute as CFString,true as CFTypeRef) == .success else {
        cliError("Cannot focus the message editor")
    }
    usleep(200_000)
    if !draft.isEmpty {
        // A prior invocation may have staged the image without clicking Send.
        // Only reuse one attachment after a fresh copy and exact pixel match.
        shortcut(0)
        let old = board.changeCount
        shortcut(8)
        guard board.changeCount != old, let image = image, let copied = NSImage(pasteboard:board),
              sameImage(image,copied), axAXValue(input) == draft else {
            cliError("Existing draft does not match the image. Nothing sent.")
        }
    }
    if request.dry {
        if jsonMode { outputJSON(["dryRun":true,"recipient":name,"matchingDraft":!draft.isEmpty]) }
        else { print("Ready: \(name) (dry run, nothing sent)") }
        return
    }
    let before = axChildren(list).compactMap(axName)
    if draft.isEmpty {
        let object:NSPasteboardWriting
        if let image = image { object = image } else { object = url as NSURL }
        board.clearContents()
        guard board.writeObjects([object]), axAXValue(input) == "" else { cliError("Cannot prepare attachment") }
        let version = board.changeCount
        shortcut(9)
        for _ in 0..<20 {
            usleep(100_000)
            if activeSheet(app) != nil || axAXValue(input) == "\u{fffc}" { break }
        }
        guard board.changeCount == version else { cliError("Clipboard changed. Inspect the draft before sending.") }
    }
    guard recipientOK() else { cliError("Recipient changed. Nothing sent.") }
    if let sheet = activeSheet(app) {
        guard axChildren(sheet).contains(where:{axName($0) == name}) else { cliError("Cannot verify attachment dialog recipient. Nothing sent.") }
        confirmSheet(app,sheet:sheet,client:client)
    } else {
        guard axAXValue(input) == "\u{fffc}", axValue(button,kAXEnabledAttribute) as? Bool == true,
              recipientOK(), clickChatRow(button) else { cliError("Attachment not ready. Inspect the draft. Nothing sent.") }
    }
    for _ in 0..<40 {
        usleep(150_000)
        guard currentTitle(app) == name, let h = chatHeader(app), let b = child(h,"AXSplitGroup"),
              let editor = child(b,"AXTextArea"), editorMatches(editor,name), axAXValue(editor) == "",
              let updated = child(b,"AXList") else { continue }
        let rows = axChildren(updated).compactMap(axName)
        let preview = sidebarChats(app)?.first(where:{$0.name == name})?.lastMessage ?? ""
        let markers = imageMode ? ["图片","Image","Photo"] : [url.lastPathComponent]
        guard rows != before, markers.contains(where: { rows.last?.contains($0) == true || preview.contains($0) }) else { continue }
        if jsonMode { outputJSON(["ok":true,"sent":name,"file":url.lastPathComponent]) }
        else { print("Sent \(url.lastPathComponent) to \(name)") }
        return
    }
    cliError("Submission unconfirmed. Check WeChat before retrying to avoid duplicates.")
}

func modernCommand(_ app: AXUIElement, client: NSRunningApplication, nav: AXUIElement) {
    let passive = ["list","refresh","recent","count","muted","unread","status","watch","search","info"]
    if !passive.contains(command) {
        client.activate(options:[])
        for _ in 0..<15 {
            usleep(100_000)
            if client.isActive { break }
        }
        usleep(300_000)
    }
    if command == "tab" {
        if query.isEmpty || query == "list" {
            let tabs = modernTabs.keys.sorted()
            if jsonMode { outputJSON(tabs) } else { print(tabs.joined(separator:" ")) }
            return
        }
        selectTab(nav,query.lowercased())
        print("Selected \(query)")
        return
    }
    if ["contacts","groups","favorites"].contains(command) {
        modernDirectory(app,client:client,nav:nav,command:command,query:query)
        return
    }
    if activeSheet(app) != nil && !passive.contains(command) { cliError("Close the current WeChat dialog first") }
    if sidebarPane(app) == nil || (chatHeader(app) == nil && sidebarChats(app)?.isEmpty == true) {
        client.activate(options:[.activateIgnoringOtherApps])
        usleep(250_000)
        selectTab(nav,"chats")
    }
    guard let chats = sidebarChats(app) else { cliError("Open the Chats tab and retry \(command)") }
    if isSendCommand {
        sendSidebar(app,client:client,name:sendArgs[0],message:messageText,dryRun:drySend,reply:command == "reply" || command == "quote",quote:command == "quote",member:mentionMember)
        return
    }
    switch command {
    case "list": printChats(chats)
    case "refresh": refreshCache(chats)
    case "unread": printUnread(chats)
    case "muted": printMuted(chats)
    case "count": printCount(chats)
    case "recent": printRecent(chats,count:recentCount)
    case "search": printSearch(chats,query:query)
    case "info": printInfo(chats,name:query)
    case "status":
        let title = currentTitle(app) ?? "none"
        let unread = chats.reduce(0){$0+$1.unread}
        if jsonMode { outputJSON(["currentChat":title,"totalChats":chats.count,"totalUnread":unread]) }
        else { print("WeChat Status:\n  Current chat: \(title)\n  Total chats: \(chats.count)\n  Unread: \(unread)") }
    case "watch":
        watchChats(interval: max(1, UInt32(query) ?? 5)) { sidebarChats(app) ?? [] }
    case "monitor":
        if !query.isEmpty { openSidebar(app,client:client,name:query,announce:false) }
        guard let title = currentTitle(app) else { cliError("Select a chat to monitor") }
        monitorMessages {
            guard currentTitle(app) == title else { cliError("Chat changed. Monitoring stopped.") }
            return readSidebar(app,client:client,name:"",last:0)
        }
    case "read": printMessages(readSidebar(app,client:client,name:readName,last:last))
    case "export","history":
        let name = restArgs[0]
        let messages = readSidebar(app,client:client,name:name,last:command == "history" ? historyCount : 0)
        if command == "export" { exportMessages(messages,name:name,path:restArgs.dropFirst().first) }
        else { printHistory(messages,name:name) }
    case "open": openSidebar(app,client:client,name:query)
    case "pin","unpin","mute","unmute": setSidebarChat(app,client:client,name:query,action:command)
    case "forward","msgaction":
        let name = command == "forward" ? forwardSource : restArgs.dropFirst().joined(separator:" ")
        openSidebar(app,client:client,name:name,announce:false)
        usleep(300_000)
        modernMessageAction(app,client:client,chat:name,action:command == "forward" ? "forward" : restArgs[0].lowercased(),target:forwardTarget,dry:forwardDry)
    case "isgroup","groupinfo","members":
        openSidebar(app,client:client,name:query,announce:false)
        modernGroup(app,name:query,command:command)
    case "chatsearch":
        guard let request = chatSearch else { cliError("Usage: wechat chatsearch <chat> [keyword]") }
        searchChatHistory(app, client:client, request:request)
    case "sticker","screenshot","call","clear":
        openSidebar(app,client:client,name:query,announce:false)
        modernTools(app,name:query,command:command)
    case "gsearch":
        guard beginSearch(app,pid:client.processIdentifier,name:query) else { cliError("Search unavailable") }
        var section = "suggestion"
        var results: [[String:String]] = []
        for list in axChildren(app).compactMap({child($0,"AXList")}) {
            for label in axChildren(list).compactMap(axName) {
                if ["联系人","群聊","聊天记录","最常使用","Contacts","Group Chat","Chat History"].contains(label) { section = label; continue }
                if ["更多","More","搜索网络"].contains(label) { break }
                results.append(["section":section,"name":label])
            }
        }
        dismissPopup(app)
        if jsonMode { outputJSON(results) } else { for item in results { print("[\(item["section"] ?? "")] \(item["name"] ?? "")") } }
    case "autoreply":
        let (rules,duration) = replyRules()
        let start = Date()
        var seen = Set<String>()
        while Date().timeIntervalSince(start) < Double(duration) {
            for chat in sidebarChats(app) ?? [] where chat.unread > 0 {
                guard let rule = rules.first(where:{ chat.lastMessage.localizedCaseInsensitiveContains($0.keyword) }),
                      seen.insert(chat.name+"\n"+chat.lastMessage).inserted else { continue }
                sendSidebar(app,client:client,name:chat.name,message:rule.reply,dryRun:false,reply:true,quote:false)
            }
            sleep(2)
        }
    case "sendfile","sendimg":
        guard let request = attachment else { cliError("Missing attachment") }
        sendAttachment(app,client:client,request:request,imageMode:command == "sendimg")
    default: cliError("Unknown command: \(command). Use wechat help.")
    }
}

var args = Array(CommandLine.arguments.dropFirst())
if let ji = args.firstIndex(of: "--json") { jsonMode = true; args.remove(at: ji) }

let command = args.count > 0 ? args[0] : "help"
let restArgs = args.count > 1 ? Array(args[1...]) : []
let query = restArgs.joined(separator: " ")


let chatSearch = command == "chatsearch" ? ChatSearchRequest(restArgs) : nil
if command == "chatsearch" && chatSearch == nil { cliError("Usage: wechat chatsearch <chat> [keyword]") }
let recentCount = restArgs.first.flatMap { Int($0) } ?? 10
if command == "recent" && recentCount < 0 {
    fputs("Usage: wechat recent [non-negative count]\n", stderr)
    exit(1)
}
var readName = query
var last = 0
if command == "read", let i = restArgs.firstIndex(of: "-n") {
    guard i + 1 < restArgs.count, let count = Int(restArgs[i + 1]), count >= 0 else {
        fputs("Usage: wechat read [name] [-n count]\n", stderr)
        exit(1)
    }
    last = count
    var parts = restArgs
    parts.removeSubrange(i...i + 1)
    readName = parts.joined(separator: " ")
}
let isSendCommand = ["send", "reply", "quote", "at"].contains(command)
let drySend = isSendCommand && restArgs.first == "--dry-run"
var sendArgs = Array(restArgs.dropFirst(drySend ? 1 : 0))
var mentionMember: String?
if command == "at" {
    if let sep = sendArgs.firstIndex(of: "--") {
        sendArgs = [sendArgs.prefix(sep).joined(separator: " ")] + Array(sendArgs.dropFirst(sep + 1))
    }
    guard sendArgs.count >= 2 else { fputs("Usage: wechat at <chat> @member [message]\n", stderr); exit(1) }
    let token = sendArgs.remove(at: 1)
    let member = token.hasPrefix("@") ? String(token.dropFirst()) : token
    guard !member.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { fputs("Error: Missing member\n", stderr); exit(1) }
    mentionMember = member
}
if command == "quote", sendArgs.dropFirst().first == "--" { sendArgs.remove(at: 1) }
let messageText = sendArgs.dropFirst().joined(separator: " ")
if isSendCommand && ((sendArgs.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
    ((command != "quote" && command != "at" || sendArgs.count > 1) && messageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)) {
    fputs("Usage: wechat \(command) [--dry-run] <name> <message>\n", stderr)
    exit(1)
}
let historyCount = restArgs.dropFirst().first.flatMap { Int($0) } ?? 20
if command == "history" && (restArgs.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
    fputs("Usage: wechat history <name> [count]\n", stderr)
    exit(1)
}
if command == "export" && ((restArgs.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || restArgs.count > 2) {
    fputs("Usage: wechat export <name> [file]\n", stderr)
    exit(1)
}
let attachment = ["sendfile","sendimg"].contains(command) ? AttachmentRequest(restArgs) : nil
if ["help","--help","-h"].contains(command) { printHelp(); exit(0) }
if ["search","info","gsearch","open","members","groupinfo","isgroup","sticker","screenshot","call","chatsearch","clear","pin","unpin","mute","unmute"].contains(command) && query.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
    cliError("Usage: wechat \(command) <name>")
}
if command == "msgaction" && restArgs.count < 2 { cliError("Usage: wechat msgaction <action> <chat>") }
let forwardDry = command == "forward" && restArgs.contains("--dry-run")
let forwardArgs = restArgs.filter { $0 != "--dry-run" }
let separator = forwardArgs.firstIndex(of:"--")
let forwardSource = forwardArgs.prefix(separator ?? forwardArgs.count).joined(separator:" ").trimmingCharacters(in:.whitespacesAndNewlines)
let forwardTarget = separator.map { forwardArgs.dropFirst($0+1).joined(separator:" ").trimmingCharacters(in:.whitespacesAndNewlines) }
if command == "forward" && (forwardSource.isEmpty || forwardTarget == "" || forwardArgs.filter({$0 == "--"}).count > 1) {
    cliError("Usage: wechat forward [--dry-run] <chat> [-- <target>]")
}
guard let app = findWeChat() else { cliError("WeChat is not running") }
if command == "hide" { cmdHide(); exit(0) }
if command == "show" { cmdShow(); exit(0) }
import Vision

struct EditorError: Error { let reason: String }

// Clipboard round-trip checks the exact draft, including line breaks, before Return.
func montereyReply(_ client: NSRunningApplication, id: UInt32, bounds: [String:Double],
                   headerX: Double, headerY: Double, imageForReply: CGImage, dry: Bool) throws {
    func fail(_ s:String) throws -> Never { throw EditorError(reason:s) }
    guard let x=bounds["X"], let y=bounds["Y"], let w=bounds["Width"], let h=bounds["Height"],
          headerX > 260, headerX < w-230 else { try fail("Unsupported chat layout") }
    let point=CGPoint(x:x+headerX+105,y:y+h-96)
    func capture() throws -> CGImage {
        let rows=CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],0) as? [[String:Any]] ?? []
        let front=rows.first { row in
            guard row["kCGWindowLayer"] as? Int == 0,
                  let b=row["kCGWindowBounds"] as? [String:Double],
                  let l=b["X"],let t=b["Y"],let width=b["Width"],let height=b["Height"] else {return false}
            return CGRect(x:l,y:t,width:width,height:height).contains(point)
        }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == client.processIdentifier,
              front?["kCGWindowNumber"] as? UInt32 == id,
              front?["kCGWindowBounds"] as? [String:Double] == bounds,
              let img=CGWindowListCreateImage(.null,.optionIncludingWindow,id,[.boundsIgnoreFraming,.bestResolution])
        else {try fail("WeChat focus or geometry changed")}
        return img
    }
    func header(_ image:CGImage) throws -> Data {
        let scale=Double(image.width)/w
        guard let crop=image.cropping(to:CGRect(x:(headerX-4)*scale,y:(headerY-13)*scale,
                                               width:(w-headerX-160)*scale,height:26*scale)),
              let data=crop.dataProvider?.data else {try fail("Cannot check title")}
        return NSBitmapImageRep(cgImage:crop).representation(using:.png,properties:[:]) ?? (data as Data)
    }
    client.activate(options:[.activateIgnoringOtherApps])
    usleep(400000)
    let original=try header(imageForReply)
    func check() throws {
        guard try header(capture()) == original else {try fail("Chat changed during reply")}
    }
    try check()
    if dry {return}
    let board=NSPasteboard.general
    let saved=(board.pasteboardItems ?? []).map { item -> NSPasteboardItem in
        let copy=NSPasteboardItem()
        for type in item.types {if let data=item.data(forType:type){copy.setData(data,forType:type)}}
        return copy
    }
    var owned=board.changeCount
    defer {
        if board.changeCount == owned {
            board.clearContents()
            if !saved.isEmpty {board.writeObjects(saved)}
        }
    }
    func key(_ code:CGKeyCode, cmd:Bool=true) throws {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == client.processIdentifier else {try fail("Focus lost")}
        for down in [true,false] {
            guard let e=CGEvent(keyboardEventSource:nil,virtualKey:code,keyDown:down) else {try fail("Keyboard unavailable")}
            e.flags=cmd ? .maskCommand : []
            e.postToPid(client.processIdentifier)
        }
        usleep(180000)
    }
    func setClipboard(_ s:String) throws {
        guard board.changeCount == owned else {try fail("Clipboard changed")}
        board.clearContents()
        guard board.setString(s,forType:.string) else {try fail("Clipboard unavailable")}
        owned=board.changeCount
    }
    func draft() throws -> String {
        try setClipboard(UUID().uuidString)
        try key(0)
        try key(8)
        usleep(180000)
        if board.changeCount == owned {return ""}
        owned=board.changeCount
        return board.string(forType:.string) ?? "<attachment>"
    }
    for type in [CGEventType.mouseMoved,.leftMouseDown,.leftMouseUp] {
        guard let e=CGEvent(mouseEventSource:nil,mouseType:type,mouseCursorPosition:point,mouseButton:.left) else {try fail("Cannot focus editor")}
        e.setIntegerValueField(.mouseEventClickState,value:1)
        e.post(tap:.cghidEventTap)
        usleep(60000)
    }
    try check()
    guard try draft().isEmpty else {try fail("Existing draft; left untouched")}
    try check()
    try setClipboard(messageText)
    try key(9)
    usleep(250000)
    try check()
    guard try draft() == messageText else {try fail("Draft verification failed; nothing submitted")}
    try key(124,cmd:false)
    try check()
    try key(36,cmd:false)
    usleep(750000)
    try check()
    guard try draft().isEmpty else {try fail("Editor not cleared; do not retry")}
}

// Monterey can expose only the three standard window buttons for WeChat 4.2.
// Never infer a recipient for a write operation from recognized text.
func montereyRead(_ client: NSRunningApplication, maySelectChat: Bool = true) {
    guard ["status", "list", "read", "reply"].contains(command) else {
        cliError("WeChat controls unavailable. Monterey OCR supports status, list, read and reply.")
    }
    guard CGPreflightScreenCaptureAccess() else {
        cliError("Allow Screen Recording for Terminal in Security & Privacy, then restart Terminal.")
    }
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements], kCGNullWindowID) as? [[String:Any]] ?? []
    let candidates = windows.filter { row in
        guard row["kCGWindowOwnerPID"] as? Int32 == client.processIdentifier,
              row["kCGWindowLayer"] as? Int == 0,
              let bounds = row["kCGWindowBounds"] as? [String:Double] else { return false }
        return (bounds["Width"] ?? 0) >= 680 && (bounds["Height"] ?? 0) >= 460
    }
    guard candidates.count == 1, let row = candidates.first,
          let id = row["kCGWindowNumber"] as? UInt32,
          let bounds = row["kCGWindowBounds"] as? [String:Double],
          let width = bounds["Width"], let height = bounds["Height"],
          let image = CGWindowListCreateImage(.null,.optionIncludingWindow,id,[.boundsIgnoreFraming,.bestResolution])
    else { cliError("Open a single WeChat main window and select a chat.") }
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.recognitionLanguages = ["zh-Hans","en-US"]
    request.usesLanguageCorrection = false
    do { try VNImageRequestHandler(cgImage:image,options:[:]).perform([request]) }
    catch { cliError("Vision OCR failed: \(error)") }
    struct Line {
        let text: String
        let x,y: Double
    }
    let lines = (request.results ?? []).compactMap { obs -> Line? in
        guard let text = obs.topCandidates(1).first?.string else { return nil }
        return Line(text:text,x:Double(obs.boundingBox.minX)*width,y:(1-Double(obs.boundingBox.midY))*height)
    }.sorted { $0.y < $1.y }
    let titles = lines.filter { $0.y < 52 && $0.x > 280 && $0.x < width-165 }
    // The bridge explicitly requests an allowed conversation. Never click a preview,
    // another chat, or a second time if verification after the click fails.
    let helper = "文件传输助手"
    let target = command == "reply" ? (sendArgs.first ?? "") : readName
    let env = ProcessInfo.processInfo.environment
    let group = env["WECHAT_OCR_GROUP"] ?? ""
    func matches(_ text:String) -> Bool {
        if text == target {return true}
        return !group.isEmpty && target == group && text.replacingOccurrences(of:#"\s*[(（]\d+[)）]$"#,with:"",options:.regularExpression) == group
    }
    let authorized = target == helper || (!target.isEmpty && target == env["WECHAT_OCR_TARGET"])
    let sidebar = lines.filter { (90...150).contains($0.x) && $0.y > 55 && abs(($0.y-75).remainder(dividingBy:65)) < 8 }
    if command == "list", env["WECHAT_OCR_POLL"] == "1", jsonMode {
        outputJSON(sidebar.map { row -> [String:Any] in
            let preview = lines.first { abs($0.x-row.x)<12 && (12...28).contains($0.y-row.y) }
            return ["name":row.text,"preview":preview?.text ?? "","unread":0]
        })
        return
    }
    if command == "read", authorized, maySelectChat,
       !titles.contains(where: { matches($0.text) }) {
        let hits = lines.filter { line in
            guard line.text == target, (90...150).contains(line.x),
                  line.y > 55, line.y < height-12 else { return false }
            // WeChat 4.2 default layout: title at 75pt, then every 65pt.
            let offset = (line.y-75).remainder(dividingBy: 65)
            return abs(offset) < 8
        }
        guard hits.count == 1, let hit = hits.first,
              let left = bounds["X"], let top = bounds["Y"] else {
            cliError("请让目标会话在微信侧栏可见，或手动打开该会话。")
        }
        let point = CGPoint(x:left+hit.x+20, y:top+hit.y)
        client.activate(options:[.activateIgnoringOtherApps])
        usleep(500000)
        let fresh = CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements], kCGNullWindowID) as? [[String:Any]] ?? []
        let front = fresh.first { item in
            guard item["kCGWindowLayer"] as? Int == 0,
                  let rect = item["kCGWindowBounds"] as? [String:Double],
                  let x = rect["X"], let y = rect["Y"],
                  let w = rect["Width"], let h = rect["Height"] else { return false }
            return CGRect(x:x,y:y,width:w,height:h).contains(point)
        }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == client.processIdentifier, front?["kCGWindowNumber"] as? UInt32 == id,
              front?["kCGWindowBounds"] as? [String:Double] == bounds else {
            cliError("微信主窗口已移动或被遮挡，请重试。")
        }
        for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
            guard let event = CGEvent(mouseEventSource:nil,mouseType:type,mouseCursorPosition:point,mouseButton:.left) else {
                cliError("Cannot select File Transfer.")
            }
            event.setIntegerValueField(.mouseEventClickState,value:1)
            event.post(tap:.cghidEventTap)
            usleep(60000)
        }
        usleep(600000)
        return montereyRead(client, maySelectChat:false)
    }
    guard titles.count == 1, let header = titles.first else { cliError("Cannot verify chat header. Select a chat and retry.") }
    let title = matches(header.text) ? target : header.text
    if env["WECHAT_OCR_TARGET"] != nil && (command == "reply" || command == "read") {
        guard sidebar.filter({$0.text == target}).count == 1 else {cliError("Target absent or ambiguous")}
        if target == group && header.text == target {cliError("Missing group member count")}
    }
    if command == "reply" {
        guard authorized, target == title, sidebar.filter({$0.text == target}).count == 1 else {
            cliError("Recipient not authorized or chat mismatch")
        }
        guard !lines.contains(where: {$0.x > header.x-10 && $0.y > height-135 && $0.y < height-55}) else {cliError("Draft detected")}
        do {
            try montereyReply(client,id:id,bounds:bounds,headerX:header.x,headerY:header.y,imageForReply:image,dry:drySend)
        } catch let err as EditorError {cliError(err.reason)} catch {cliError("Reply verification failed")}
        outputJSON(["sent":!drySend,"dryRun":drySend])
        return
    }
    let metadata: [String:Any] = ["source":"ocr","scope":"currentChat","unreadKnown":false]
    switch command {
    case "status":
        var status = metadata
        status["currentChat"] = title
        if jsonMode { outputJSON(status) } else { print("Current chat (OCR): \(title)") }
    case "list":
        var chat = metadata
        chat["name"] = title
        if jsonMode { outputJSON([chat]) } else { print(title) }
    default:
        guard readName.isEmpty || readName == title else { cliError("当前微信标题与请求会话不一致，已停止读取。请手动打开目标会话。") }
        // Keep the sidebar, centered timestamps and draft input out of the result.
        let visible = lines.filter { line in
            guard line.x >= header.x-12, line.y > 65, line.y < height-150 else { return false }
            return line.text.range(of: #"^(今天|昨天|星期[一二三四五六日])?\s*([上下]午)?\s*\d{1,2}[:：]\d{2}$"#, options: .regularExpression) == nil
        }
        let rows = visible.suffix(last > 0 ? last : visible.count)
        if jsonMode {
            let bitmap = NSBitmapImageRep(cgImage:image)
            outputJSON(rows.map { line -> [String:Any] in
                // Incoming text begins near the left avatar. Right-aligned
                // bubbles and green outgoing bubbles must never trigger replies.
                let px = Int((line.x-5)*Double(image.width)/width)
                let py = Int(line.y*Double(image.height)/height)
                let color = bitmap.colorAt(x:px,y:py)?.usingColorSpace(.deviceRGB)
                let green = (color?.greenComponent ?? 0) - (color?.redComponent ?? 0) > 0.09
                let incoming = (59...86).contains(line.x-header.x) && !green
                return ["content":line.text,"source":"ocr","incoming":incoming]
            })
        }
        else { for line in rows { print(line.text) } }
    }
}

guard AXIsProcessTrusted() else { cliError("Enable Accessibility for your terminal in System Settings > Privacy & Security.") }
guard let client = NSRunningApplication.runningApplications(withBundleIdentifier:"com.tencent.xinWeChat").first else { cliError("WeChat is not running") }
if ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 12,
   ProcessInfo.processInfo.environment["WECHAT_OCR_POLL"] == "1",
   ["list","read","reply"].contains(command) {
    if command != "list" {
        client.activate(options:[.activateIgnoringOtherApps])
        usleep(400000)
    }
    montereyRead(client)
    exit(0)
}
if navigation(app) == nil && getWindow(app).flatMap(getSplitGroup) == nil {
    client.activate(options:[.activateIgnoringOtherApps])
    for _ in 0..<10 { usleep(100_000); if navigation(app) != nil { break } }
}
if let nav = navigation(app) {
    modernCommand(app,client:client,nav:nav)
    exit(0)
}
if (drySend && !(command == "reply" && ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 12)) || forwardDry || attachment?.dry == true { cliError("Dry run requires the WeChat 4.2 chat view. Nothing sent.") }
if ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 12,
   !axChildren(app).contains(where: { axRole($0) == "AXWindow" && getSplitGroup($0) != nil }) {
    montereyRead(client)
    exit(0)
}
if drySend { cliError("Dry run requires a verified chat") }
guard let win = axChildren(app).first(where:{ axRole($0) == "AXWindow" && getSplitGroup($0) != nil }),
      let sg = getSplitGroup(win) else { cliError("No accessible WeChat chat window. Sign in and open the main window.") }

switch command {
// Chat commands
case "refresh": refreshCache(getChatList(sg, cache: false))
case "list":      if !cachedList(jsonMode) { printChats(getChatList(sg)) }
case "unread":    if !cachedUnread(jsonMode) { printUnread(getChatList(sg)) }
case "search":
    if query.isEmpty { fputs("Usage: wechat search <name>\n", stderr); exit(1) }
    cmdSearch(sg, query: query)
case "open":
    if query.isEmpty { fputs("Usage: wechat open <name>\n", stderr); exit(1) }
    cmdOpen(sg, query: query)
case "read":
    cmdRead(sg, query: readName, last: last)
case "send":
    if restArgs.count < 2 { fputs("Usage: wechat send <name> <msg>\n", stderr); exit(1) }
    cmdSend(sg, name: restArgs[0], message: restArgs[1...].joined(separator: " "))
case "history":
    cmdHistory(sg, name: restArgs[0], count: historyCount)
case "monitor":   cmdMonitor(sg, name: query)
case "reply":
    if restArgs.count < 2 { fputs("Usage: wechat reply <name> <msg>\n", stderr); exit(1) }
    cmdReply(sg, name: restArgs[0], message: restArgs[1...].joined(separator: " "))
case "export":
    cmdExport(sg, name: restArgs[0], path: restArgs.dropFirst().first)
case "count":     if !cachedCount(jsonMode) { printCount(getChatList(sg)) }
case "muted":     if !cachedMuted(jsonMode) { printMuted(getChatList(sg)) }
case "recent":    printRecent(getChatList(sg), count: recentCount)
case "info":
    if query.isEmpty { fputs("Usage: wechat info <name>\n", stderr); exit(1) }
    cmdInfo(sg, name: query)
case "watch":     cmdWatch(sg, interval: restArgs.isEmpty ? UInt32(5) : (UInt32(restArgs[0]) ?? 5))

// Contact commands
case "contacts":  cmdContacts(win, sg: sg, searchQuery: query.isEmpty ? nil : query)
case "groups":    cmdGroups(win)

// Favorites command
case "favorites": cmdFavorites(win)

// Global search
case "gsearch":
    if query.isEmpty { fputs("Usage: wechat gsearch <query>\n", stderr); exit(1) }
    cmdGlobalSearch(win, sg: sg, query: query)

// Group commands
case "members":
    if query.isEmpty { fputs("Usage: wechat members <name>\n", stderr); exit(1) }
    cmdOpen(sg, query: query); usleep(500_000)
    let sg2m = axChildren(sg).first(where: { axRole($0) == "AXSplitGroup" })!
    cmdMembers(win, sg: sg, sg2: sg2m, chatName: query)
case "groupinfo":
    if query.isEmpty { fputs("Usage: wechat groupinfo <name>\n", stderr); exit(1) }
    cmdOpen(sg, query: query); usleep(500_000)
    let sg2g = axChildren(sg).first(where: { axRole($0) == "AXSplitGroup" })!
    cmdGroupInfo(win, sg: sg, sg2: sg2g, chatName: query)
case "isgroup":
    if query.isEmpty { fputs("Usage: wechat isgroup <name>\n", stderr); exit(1) }
    cmdOpen(sg, query: query); usleep(500_000)
    let sg2i = axChildren(sg).first(where: { axRole($0) == "AXSplitGroup" })!
    let ig = isGroupChat(sg2i)
    let mc = getGroupMemberCount(sg2i)
    if jsonMode { print("{\"isGroup\":\(ig),\"members\":\(mc)}") }
    else { print(ig ? "Yes - group chat (\(mc) members)" : "No - private chat") }

case "quote":
    let chatN = sendArgs[0]
    let replyText = messageText.isEmpty ? nil : messageText
    cmdOpen(sg, query: chatN); usleep(500_000)
    let sg2q = axChildren(sg).first(where: { axRole($0) == "AXSplitGroup" })!
    cmdQuote(win, sg: sg, sg2: sg2q, chatName: chatN, reply: replyText)
case "msgaction":
    let parts = restArgs
    if parts.count < 2 { fputs("Usage: wechat msgaction <action> <chat>\n", stderr); exit(1) }
    let act = parts[0]
    let chatN = parts.dropFirst().joined(separator: " ")
    cmdOpen(sg, query: chatN); usleep(500_000)
    let sg2a = axChildren(sg).first(where: { axRole($0) == "AXSplitGroup" })!
    cmdMsgAction(win, sg: sg, sg2: sg2a, chatName: chatN, action: act)

case "tab":
    cmdTab(win, tabName: query.isEmpty ? "list" : query)
case "at":
    guard let member = mentionMember, openChat(sg, name: sendArgs[0]), let panel = getRightPanel(sg) else { exit(1) }
    cmdAt(win, sg: sg, sg2: panel, member: member, message: messageText)
case "pin", "unpin", "mute", "unmute":
    if query.isEmpty { fputs("Usage: wechat \(command) <chat>\n", stderr); exit(1) }
    cmdOpen(sg, query: query); usleep(500_000)
    let sg2t = axChildren(sg).first(where: { axRole($0) == "AXSplitGroup" })!
    let settingName = (command == "pin" || command == "unpin") ? "Sticky" : "Mute"
    cmdToggleSetting(win, sg: sg, sg2: sg2t, setting: settingName)

case "sendfile","sendimg":
    guard let request = attachment, openChat(sg,name:request.name), let panel = getRightPanel(sg) else { cliError("Cannot open attachment recipient") }
    if command == "sendimg" { cmdSendImg(win,sg:sg,sg2:panel,imgPath:request.path) }
    else { cmdSendFile(win,sg:sg,sg2:panel,filePath:request.path) }
case "sticker":
    if query.isEmpty { fputs("Usage: wechat sticker <chat>\n", stderr); exit(1) }
    cmdOpen(sg, query: query); usleep(500_000)
    let sg2s = axChildren(sg).first(where: { axRole($0) == "AXSplitGroup" })!
    cmdSticker(sg2s)
case "screenshot":
    if query.isEmpty { fputs("Usage: wechat screenshot <chat>\n", stderr); exit(1) }
    cmdOpen(sg, query: query); usleep(500_000)
    let sg2ss = axChildren(sg).first(where: { axRole($0) == "AXSplitGroup" })!
    cmdScreenshot(sg2ss)
case "call":
    if query.isEmpty { fputs("Usage: wechat call <chat>\n", stderr); exit(1) }
    cmdOpen(sg, query: query); usleep(500_000)
    let sg2c = axChildren(sg).first(where: { axRole($0) == "AXSplitGroup" })!
    cmdVoiceCall(sg2c)
case "chatsearch":
    guard let request = chatSearch, openChat(sg,name:request.name), let panel = getRightPanel(sg) else { cliError("Cannot open chat history") }
    cmdSearchHistory(panel)
    if !request.keyword.isEmpty { cliError("Automatic keyword entry requires WeChat 4.2. Enter the keyword in Chat History.") }

case "forward":
    guard openChat(sg,name:forwardSource), let panel = getRightPanel(sg) else { cliError("Source chat unavailable") }
    if let target = forwardTarget { cmdForward(win,sg:sg,sg2:panel,targetChat:target) }
    else if !performMenuAction(win:win,sg:sg,sg2:panel,msgIndex:-1,action:"Forward...") { exit(1) }
case "autoreply":
    let (rules,dur) = replyRules()
    cmdAutoReply(win, sg: sg, rules: rules, duration: dur)
case "clear":
    if query.isEmpty { fputs("Usage: wechat clear <chat>\n", stderr); exit(1) }
    cmdOpen(sg, query: query); usleep(500_000)
    let sg2cl = axChildren(sg).first(where: { axRole($0) == "AXSplitGroup" })!
    cmdClear(sg2cl)
case "status":
    cmdStatus(win, sg: sg)

default: printHelp()
}

func printHelp() {
    let h = """
    WeChat CLI v4.0 — Full-Stack WeChat Automation
    ===============================================

    USAGE
        wechat <command> [arguments] [--json]

    ─── CHAT MANAGEMENT ────────────────────────────────────────────

    list
        List all chats in sidebar.
        $ wechat list
        $ wechat list --json              # JSON output for scripting
        $ wechat list --json | jq '.[].name'  # extract chat names

    unread
        Show only chats with unread messages.
        $ wechat unread
        $ wechat unread --json | jq '.[] | select(.unread > 3)'

    search <name>
        Fuzzy search chats by name.
        $ wechat search "豆豆"
        $ wechat search work              # partial match

    open <name>
        Open (navigate to) a chat. Used internally by most commands.
        $ wechat open "顶峰资本发财群"

    read [name] [-n count]
        Read messages from current or specified chat.
        $ wechat read                     # current chat, last 10
        $ wechat read "老唐" -n 50        # last 50 messages
        $ wechat read --json | jq '.[-1].text'  # last message text

    send [--dry-run] <name> <message>
        Send a text message.
        $ wechat send "老唐" "你好！"
        $ echo "批量消息" | xargs -I{} wechat send "群" "{}"

    history <name> [count]
        Read last N messages (default: 20). Alias for read -n.
        $ wechat history "工作群" 100

    reply [--dry-run] <name> <message>
        Open chat + send in one step. Same as open + send.
        $ wechat reply "老唐" "收到，马上处理"

    export <name> [file] [--json]
        --json writes JSON content regardless of the file extension.
        Export chat history to file or stdout.
        $ wechat export "工作群" ~/Desktop/chat.txt
        $ wechat export "老唐" > backup.txt

    count
        Show unread message statistics across all chats.
        $ wechat count
        $ wechat count --json | jq '.totalUnread'

    muted
        List all muted chats.
        $ wechat muted

    recent [n]
        Show N most recent non-muted chats (default: 10).
        $ wechat recent 20

    info <name>
        Show detailed chat info (type, messages, status).
        $ wechat info "工作群"
        $ wechat info "老唐" --json

    ─── CONTACTS ───────────────────────────────────────────────────

    contacts [search]
        List all contacts, optionally filter by name.
        $ wechat contacts
        $ wechat contacts "张"
        $ wechat contacts --json | jq 'length'  # total contacts

    groups
        Show contact categories and letter groups.
        $ wechat groups

    ─── GROUP CHAT ─────────────────────────────────────────────────

    isgroup <name>
        Check if a chat is a group (by member count indicator).
        $ wechat isgroup "中文学习群"
        $ if wechat isgroup "某群" | grep -q Yes; then echo "群聊"; fi

    members <name>
        List all members in a group chat.
        $ wechat members "中文学习群"
        $ wechat members "工作群" --json | jq '.[].name'
        $ wechat members "群" --json | jq 'length'  # member count

    groupinfo <name>
        Show full group details: name, notice, members, settings.
        $ wechat groupinfo "中文学习群"
        $ wechat groupinfo "群" --json | jq '.notice'

    at <chat> @member [message]
    at <chat> -- <member> [message]
        @mention a member in group chat. Use -- to separate chat and member.
        $ wechat at "工作群" -- "张三" "开会了"
        $ wechat at "工作群" -- "All"    # @All (if you have permission)

    ─── MESSAGE ACTIONS ────────────────────────────────────────────

    quote [--dry-run] <chat> [reply]
        Quote the last message in a chat, optionally with a reply.
        $ wechat quote "工作群"
        $ wechat quote "工作群" -- "同意"

    msgaction <action> <chat>
        Execute context menu action on last message.
        Actions: Copy, Translate, Forward, Favorite, Delete, Quote, Search
        $ wechat msgaction Copy "工作群"       # copy to clipboard
        $ wechat msgaction Translate "老唐"    # translate message
        $ wechat msgaction Favorite "工作群"   # add to favorites

    forward [--dry-run] <chat> [-- <target>]
        Omit the target to open the recipient picker without sending.
        Forward last message from one chat to another.
        $ wechat forward "老唐"
        $ wechat forward --dry-run "老唐" -- "工作群"
        $ wechat forward "老唐" -- "工作群"
        $ wechat forward "新闻" -- "老唐"     # share news

    ─── MEDIA & FILES ──────────────────────────────────────────────

    sendfile [--dry-run] <chat> [--] <path>
        Send a file via clipboard paste. Supports any file type.
        $ wechat sendfile "老唐" -- ~/Documents/report.pdf
        $ wechat sendfile "工作群" -- /tmp/data.xlsx

    sendimg [--dry-run] <chat> [--] <path>
        Send an image (rendered as image, not file attachment).
        $ wechat sendimg "老唐" -- ~/Pictures/photo.jpg
        $ wechat sendimg "群" -- /private/tmp/chart.png

    sticker <chat>
        Open the sticker/emoji panel for a chat.
        $ wechat sticker "老唐"

    screenshot <chat>
        Activate WeChat screenshot mode (⌃⌘A).
        $ wechat screenshot "工作群"

    call <chat>
        Initiate a voice call with a contact.
        $ wechat call "老唐"

    ─── NAVIGATION ─────────────────────────────────────────────────

    tab [name]
        Switch WeChat sidebar tab.
        Tabs: chats, contacts, favorites, files, channels, search,
              settings, phone, mini
        $ wechat tab contacts
        $ wechat tab favorites
        $ wechat tab list                 # show all available tabs
        $ wechat tab chats                # go back to chat list

    chatsearch <chat> [keyword]
        Open Chat History and optionally filter by keyword.
        $ wechat chatsearch "工作群" "接龙"
        $ wechat chatsearch "工作群"

    ─── CHAT SETTINGS ──────────────────────────────────────────────

    pin <chat>
        Toggle pin/sticky for a chat (stays at top of list).
        $ wechat pin "工作群"

    mute <chat>
        Toggle mute/do-not-disturb for a chat.
        $ wechat mute "闲聊群"

    ─── AUTOMATION ─────────────────────────────────────────────────

    autoreply <keyword>:<reply> [...] [--duration N]
        Auto-reply to messages matching keywords for N seconds.
        $ wechat autoreply "你好:你好！我在忙，稍后回复"
        $ wechat autoreply "hi:hello" "价格:请看官网" --duration 300
        $ wechat autoreply "urgent:I'll check ASAP" --duration 3600

    monitor [name]
        Watch for new messages in a specific chat (real-time).
        $ wechat monitor "工作群"
        $ wechat monitor                  # monitor current chat

    watch [interval]
        Watch ALL chats for new unread messages.
        $ wechat watch                    # default interval
        $ wechat watch 5                  # check every 5 seconds

    ─── UTILITY ────────────────────────────────────────────────────

    status
        Show WeChat window status: current chat, total chats, unreads.
        $ wechat status

    clear <chat>
        Clear the input box of a chat.
        $ wechat clear "工作群"

    favorites
        List favorites categories.
        $ wechat favorites

    gsearch <query>
        Global search using WeChat's search bar.
        $ wechat gsearch "合同"
        $ wechat gsearch "张三"

    ─── PIPELINE & SCRIPTING ───────────────────────────────────────

    --json flag works with most commands for machine-readable output.

    Pipeline Examples:

        # Get all unread group chats
        wechat unread --json | jq '.[] | select(.name | contains("群"))'

        # Auto-backup: export all unread chats
        wechat unread --json | jq -r '.[].name' | while read c; do
            wechat export "$c" ~/backup/"$c".txt
        done

        # Batch send to multiple chats
        for chat in "群1" "群2" "群3"; do
            wechat send "$chat" "会议提醒：今天下午3点开会"
        done

        # Monitor + auto-forward important messages
        wechat monitor "VIP客户" | while read line; do
            echo "$line" | grep -q "urgent" && \
                wechat send "老板" "VIP消息: $line"
        done

        # Daily digest: count by chat
        wechat list --json | jq -r '.[] | .name + ": " + (.unread|tostring)' | sort -t: -k2 -rn

        # Check if someone is in a group
        wechat members "工作群" --json | jq '.[] | select(.name | contains("张三"))'

        # Conditional reply based on group type
        chat="某聊天"
        if wechat isgroup "$chat" | grep -q Yes; then
            wechat at "$chat" -- "All" "注意！"
        else
            wechat send "$chat" "你好"
        fi

        # Screenshot + send workflow
        wechat screenshot "工作群"  # take screenshot manually
        sleep 3
        wechat sendimg "老板" -- ~/Desktop/screenshot.png

        # Chain: read last message, translate, forward
        wechat msgaction Copy "英文群"    # copy to clipboard
        wechat msgaction Translate "英文群"  # see translation

    ─── FLAGS ──────────────────────────────────────────────────────

    --json      Output in JSON format (for jq/scripting)
    print("")
    print("Window:")
    print("  hide                           Hide WeChat (background mode, all read cmds work)")
    print("  show                           Show and focus WeChat window")

    ─── NOTES ──────────────────────────────────────────────────────

    • Chat names support fuzzy matching — partial names usually work
    • Group detection uses member count indicator "(N)" in header
    • File/image sending uses clipboard — your clipboard will be overwritten
    • autoreply runs in foreground — use & or nohup for background
    • AX permission required: System Settings > Privacy > Accessibility
    """
    print(h)
}