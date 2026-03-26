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

func saveCache(_ chats: [ChatItem]) {
    let cached = CachedData(
        chats: chats.map { CachedChat(name: $0.name, lastMsg: $0.lastMessage, time: $0.time, unread: $0.unread, isMuted: $0.muted) },
        timestamp: Date().timeIntervalSince1970
    )
    if let data = try? JSONEncoder().encode(cached) {
        try? data.write(to: URL(fileURLWithPath: cacheFile))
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

struct Message {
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

func getChatList(_ sg: AXUIElement) -> [ChatItem] {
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
    saveCache(chats)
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

func cmdList(_ sg: AXUIElement) {
    let chats = getChatList(sg)
    if jsonMode { print("[" + chats.map { $0.toJSON() }.joined(separator: ",") + "]") }
    else { for (i, c) in chats.enumerated() { printChat(c, index: i+1) }; print("\nTotal: \(chats.count) chats") }
}

func cmdUnread(_ sg: AXUIElement) {
    let chats = getChatList(sg).filter { $0.unread > 0 }
    if jsonMode { print("[" + chats.map { $0.toJSON() }.joined(separator: ",") + "]") }
    else { for (i, c) in chats.enumerated() { printChat(c, index: i+1) }; print("\nTotal: \(chats.count) unread chats") }
}

func cmdSearch(_ sg: AXUIElement, query: String) {
    let results = getChatList(sg).filter { $0.name.localizedCaseInsensitiveContains(query) }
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

func cmdRead(_ sg: AXUIElement, query: String, last n: Int = 0) {
    if !query.isEmpty { if !openChat(sg, name: query) { exit(1) } }
    let msgs = readMessages(sg, last: n)
    if jsonMode { print("[" + msgs.map { $0.toJSON() }.joined(separator: ",") + "]") }
    else if msgs.isEmpty { print("No messages (open a chat first)") }
    else { for m in msgs { printMessage(m) } }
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
    let msgs = readMessages(sg, last: count)
    if jsonMode { print("[" + msgs.map { $0.toJSON() }.joined(separator: ",") + "]") }
    else {
        if msgs.isEmpty { print("No messages in \(name)") }
        else { print("Last \(msgs.count) messages from \(name):\n"); for m in msgs { printMessage(m) } }
    }
}

func cmdMonitor(_ sg: AXUIElement, name: String) {
    if !name.isEmpty { if !openChat(sg, name: name) { exit(1) } }
    var lastCount = readMessages(sg).count
    if !jsonMode { print("Monitoring... (Ctrl+C to stop)") }
    while true {
        usleep(2_000_000)
        let msgs = readMessages(sg)
        if msgs.count > lastCount {
            for msg in msgs.suffix(msgs.count - lastCount) {
                let ts = ISO8601DateFormatter().string(from: Date())
                if jsonMode { print("{\"event\":\"message\",\"timestamp\":\"\(ts)\",\"data\":\(msg.toJSON())}") }
                else { printMessage(msg) }
                fflush(stdout)
            }
            lastCount = msgs.count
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
    let msgs = readMessages(sg)
    if msgs.isEmpty { fputs("No messages to export\n", stderr); exit(1) }
    var out = "# Chat Export: \(name)\n# Date: \(ISO8601DateFormatter().string(from: Date()))\n# Messages: \(msgs.count)\n\n"
    for m in msgs {
        if m.isTimestamp { out += "\n--- \(m.content) ---\n" }
        else if !m.sender.isEmpty { out += "\(m.sender): \(m.content)\n" }
        else { out += "\(m.content)\n" }
    }
    if let p = path {
        do { try out.write(toFile: p, atomically: true, encoding: .utf8)
            if jsonMode { print("{\"ok\":true,\"path\":\"\(jesc(p))\",\"messages\":\(msgs.count)}") }
            else { print("Exported \(msgs.count) messages to \(p)") }
        } catch { fputs("Write failed: \(error)\n", stderr); exit(1) }
    } else { print(out) }
}

func cmdCount(_ sg: AXUIElement) {
    let chats = getChatList(sg)
    let ur = chats.filter { $0.unread > 0 }
    let total = ur.reduce(0) { $0 + $1.unread }
    let unmuted = ur.filter { !$0.muted }.reduce(0) { $0 + $1.unread }
    if jsonMode { print("{\"totalChats\":\(chats.count),\"unreadChats\":\(ur.count),\"totalUnread\":\(total),\"unmutedUnread\":\(unmuted)}") }
    else { print("Total chats: \(chats.count)\nUnread chats: \(ur.count)\nTotal unread: \(total)\nUnmuted unread: \(unmuted)") }
}

func cmdMuted(_ sg: AXUIElement) {
    let chats = getChatList(sg).filter { $0.muted }
    if jsonMode { print("[" + chats.map { $0.toJSON() }.joined(separator: ",") + "]") }
    else { for (i, c) in chats.enumerated() { printChat(c, index: i+1) }; print("\nTotal: \(chats.count) muted chats") }
}

func cmdRecent(_ sg: AXUIElement, count: Int) {
    let chats = getChatList(sg).filter { !$0.muted }
    let shown = Array(chats.prefix(count))
    if jsonMode { print("[" + shown.map { $0.toJSON() }.joined(separator: ",") + "]") }
    else { for (i, c) in shown.enumerated() { printChat(c, index: i+1) }; print("\nShowing \(shown.count) of \(chats.count) non-muted chats") }
}

func cmdInfo(_ sg: AXUIElement, name: String) {
    guard let chat = getChatList(sg).first(where: { $0.name.localizedCaseInsensitiveContains(name) }) else {
        fputs("Chat not found: \(name)\n", stderr); exit(1)
    }
    if jsonMode { print(chat.toJSON()) }
    else { print("Name:         \(chat.name)\nLast message: \(chat.lastMessage)\nTime:         \(chat.time)\nUnread:       \(chat.unread)\nMuted:        \(chat.muted)\nPinned:       \(chat.sticky)") }
}

func cmdWatch(_ sg: AXUIElement, interval: UInt32) {
    var lastState: [String: Int] = [:]
    for c in getChatList(sg) { lastState[c.name] = c.unread }
    if !jsonMode { print("Watching for changes... (Ctrl+C to stop)") }
    while true {
        usleep(interval * 1_000_000)
        for c in getChatList(sg) {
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

var args = Array(CommandLine.arguments.dropFirst())
if let ji = args.firstIndex(of: "--json") { jsonMode = true; args.remove(at: ji) }

let command = args.count > 0 ? args[0] : "help"
let restArgs = args.count > 1 ? Array(args[1...]) : []
let query = restArgs.joined(separator: " ")

guard let app = findWeChat() else { fputs("Error: WeChat is not running\n", stderr); exit(1) }
guard let win = getWindow(app) else { fputs("Error: No WeChat window\n", stderr); exit(1) }
guard let sg = getSplitGroup(win) else { fputs("Error: Cannot find main view\n", stderr); exit(1) }

switch command {
case "hide":
    cmdHide()
    exit(0)
case "show":
    cmdShow()
    exit(0)

// Chat commands
case "refresh": let rc = getChatList(sg); print("Cache refreshed (\(rc.count) chats)"); exit(0)
case "list":      if !cachedList(jsonMode) { cmdList(sg) }
case "unread":    if !cachedUnread(jsonMode) { cmdUnread(sg) }
case "search":
    if query.isEmpty { fputs("Usage: wechat search <name>\n", stderr); exit(1) }
    cmdSearch(sg, query: query)
case "open":
    if query.isEmpty { fputs("Usage: wechat open <name>\n", stderr); exit(1) }
    cmdOpen(sg, query: query)
case "read":
    var last = 0; var readName = query
    if let ni = restArgs.firstIndex(of: "-n"), ni + 1 < restArgs.count {
        last = Int(restArgs[ni + 1]) ?? 0
        var f = restArgs; f.remove(at: ni + 1); f.remove(at: ni); readName = f.joined(separator: " ")
    }
    cmdRead(sg, query: readName, last: last)
case "send":
    if restArgs.count < 2 { fputs("Usage: wechat send <name> <msg>\n", stderr); exit(1) }
    cmdSend(sg, name: restArgs[0], message: restArgs[1...].joined(separator: " "))
case "history":
    if restArgs.isEmpty { fputs("Usage: wechat history <name> [count]\n", stderr); exit(1) }
    cmdHistory(sg, name: restArgs[0], count: restArgs.count > 1 ? (Int(restArgs[1]) ?? 20) : 20)
case "monitor":   cmdMonitor(sg, name: query)
case "reply":
    if restArgs.count < 2 { fputs("Usage: wechat reply <name> <msg>\n", stderr); exit(1) }
    cmdReply(sg, name: restArgs[0], message: restArgs[1...].joined(separator: " "))
case "export":
    if restArgs.isEmpty { fputs("Usage: wechat export <name> [file]\n", stderr); exit(1) }
    cmdExport(sg, name: restArgs[0], path: restArgs.count > 1 ? restArgs[1] : nil)
case "count":     if !cachedCount(jsonMode) { cmdCount(sg) }
case "muted":     if !cachedMuted(jsonMode) { cmdMuted(sg) }
case "recent":    cmdRecent(sg, count: restArgs.isEmpty ? 10 : (Int(restArgs[0]) ?? 10))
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
    if query.isEmpty { fputs("Usage: wechat quote <chat> [reply text]\n", stderr); exit(1) }
    // Parse: first arg is chat name, rest is reply
    let parts = query.components(separatedBy: " -- ")
    let chatN = parts[0].trimmingCharacters(in: .whitespaces)
    let replyText = parts.count > 1 ? parts[1] : nil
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
    // Usage: wechat at <chat> -- <member> [message]
    let parts = restArgs
    if parts.count < 3 || !parts.contains("--") {
        fputs("Usage: wechat at <chat> -- <member> [message]\n", stderr)
        exit(1)
    }
    let dashIdx = parts.firstIndex(of: "--")!
    let chatN = parts[..<dashIdx].joined(separator: " ")
    let afterDash = Array(parts[(dashIdx+1)...])
    let memberN = afterDash.first ?? ""
    let msgText = afterDash.count > 1 ? afterDash.dropFirst().joined(separator: " ") : ""
    cmdOpen(sg, query: chatN); usleep(500_000)
    let sg2at = axChildren(sg).first(where: { axRole($0) == "AXSplitGroup" })!
    cmdAt(win, sg: sg, sg2: sg2at, member: memberN, message: msgText)
case "pin", "unpin", "mute", "unmute":
    if query.isEmpty { fputs("Usage: wechat \(command) <chat>\n", stderr); exit(1) }
    cmdOpen(sg, query: query); usleep(500_000)
    let sg2t = axChildren(sg).first(where: { axRole($0) == "AXSplitGroup" })!
    let settingName = (command == "pin" || command == "unpin") ? "Sticky" : "Mute"
    cmdToggleSetting(win, sg: sg, sg2: sg2t, setting: settingName)

case "sendfile":
    if query.isEmpty { fputs("Usage: wechat sendfile <chat> -- <filepath>\n", stderr); exit(1) }
    let parts = query.components(separatedBy: " -- ")
    guard parts.count >= 2 else { fputs("Usage: wechat sendfile <chat> -- <filepath>\n", stderr); exit(1) }
    cmdOpen(sg, query: parts[0]); usleep(500_000)
    let sg2f = axChildren(sg).first(where: { axRole($0) == "AXSplitGroup" })!
    cmdSendFile(win, sg: sg, sg2: sg2f, filePath: parts[1].trimmingCharacters(in: .whitespaces))
case "sendimg":
    if query.isEmpty { fputs("Usage: wechat sendimg <chat> -- <imgpath>\n", stderr); exit(1) }
    let parts = query.components(separatedBy: " -- ")
    guard parts.count >= 2 else { fputs("Usage: wechat sendimg <chat> -- <imgpath>\n", stderr); exit(1) }
    cmdOpen(sg, query: parts[0]); usleep(500_000)
    let sg2i = axChildren(sg).first(where: { axRole($0) == "AXSplitGroup" })!
    cmdSendImg(win, sg: sg, sg2: sg2i, imgPath: parts[1].trimmingCharacters(in: .whitespaces))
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
    if query.isEmpty { fputs("Usage: wechat chatsearch <chat>\n", stderr); exit(1) }
    cmdOpen(sg, query: query); usleep(500_000)
    let sg2ch = axChildren(sg).first(where: { axRole($0) == "AXSplitGroup" })!
    cmdSearchHistory(sg2ch)

case "forward":
    if query.isEmpty { fputs("Usage: wechat forward <chat> -- <target>\n", stderr); exit(1) }
    let parts = query.components(separatedBy: " -- ")
    guard parts.count >= 2 else { fputs("Usage: wechat forward <chat> -- <target>\n", stderr); exit(1) }
    cmdOpen(sg, query: parts[0]); usleep(500_000)
    let sg2fw = axChildren(sg).first(where: { axRole($0) == "AXSplitGroup" })!
    cmdForward(win, sg: sg, sg2: sg2fw, targetChat: parts[1].trimmingCharacters(in: .whitespaces))
case "autoreply":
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
    cmdAutoReply(win, sg: sg, rules: rules, duration: dur)
case "clear":
    if query.isEmpty { fputs("Usage: wechat clear <chat>\n", stderr); exit(1) }
    cmdOpen(sg, query: query); usleep(500_000)
    let sg2cl = axChildren(sg).first(where: { axRole($0) == "AXSplitGroup" })!
    cmdClear(sg2cl)
case "status":
    cmdStatus(win, sg: sg)

default:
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

    send <name> <message>
        Send a text message.
        $ wechat send "老唐" "你好！"
        $ echo "批量消息" | xargs -I{} wechat send "群" "{}"

    history <name> [count]
        Read last N messages (default: 20). Alias for read -n.
        $ wechat history "工作群" 100

    reply <name> <message>
        Open chat + send in one step. Same as open + send.
        $ wechat reply "老唐" "收到，马上处理"

    export <name> [file]
        Export chat history to file or stdout.
        $ wechat export "工作群" ~/Desktop/chat.txt
        $ wechat export "老唐" > backup.txt

    count
        Show unread message statistics across all chats.
        $ wechat count
        $ wechat count --json | jq '.total_unread'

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

    at <chat> -- <member> [message]
        @mention a member in group chat. Use -- to separate chat and member.
        $ wechat at "工作群" -- "张三" "开会了"
        $ wechat at "工作群" -- "All"    # @All (if you have permission)

    ─── MESSAGE ACTIONS ────────────────────────────────────────────

    quote <chat> [-- reply]
        Quote the last message in a chat, optionally with a reply.
        $ wechat quote "工作群"
        $ wechat quote "工作群" -- "同意"

    msgaction <action> <chat>
        Execute context menu action on last message.
        Actions: Copy, Translate, Forward, Favorite, Delete, Quote, Search
        $ wechat msgaction Copy "工作群"       # copy to clipboard
        $ wechat msgaction Translate "老唐"    # translate message
        $ wechat msgaction Favorite "工作群"   # add to favorites

    forward <chat> -- <target>
        Forward last message from one chat to another.
        $ wechat forward "老唐" -- "工作群"
        $ wechat forward "新闻" -- "老唐"     # share news

    ─── MEDIA & FILES ──────────────────────────────────────────────

    sendfile <chat> -- <path>
        Send a file via clipboard paste. Supports any file type.
        $ wechat sendfile "老唐" -- ~/Documents/report.pdf
        $ wechat sendfile "工作群" -- /tmp/data.xlsx

    sendimg <chat> -- <path>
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

    chatsearch <chat>
        Open the search-within-chat panel.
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