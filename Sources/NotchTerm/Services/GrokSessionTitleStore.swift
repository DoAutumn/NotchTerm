import Foundation

/// Grok agent-host session titles from `~/.grok/agent-host/sessions/<id>/meta.json`.
/// Hook payloads rarely carry `session_name`; this file is the authoritative title.
enum GrokSessionTitleStore {
    nonisolated static var sessionsRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".grok", isDirectory: true)
            .appendingPathComponent("agent-host", isDirectory: true)
            .appendingPathComponent("sessions", isDirectory: true)
    }

    nonisolated static func metaURL(for conversationId: String) -> URL {
        sessionsRoot
            .appendingPathComponent(conversationId.lowercased(), isDirectory: true)
            .appendingPathComponent("meta.json")
    }

    /// Read `title` from meta.json. Returns nil when missing / empty / unreadable.
    nonisolated static func title(for conversationId: String) -> String? {
        let id = conversationId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return nil }
        let url = metaURL(for: id)
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        guard let title = json["title"] as? String else { return nil }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Batch-read titles for several session ids (skips blanks).
    nonisolated static func titles(for conversationIds: [String]) -> [String: String] {
        var result: [String: String] = [:]
        var seen = Set<String>()
        for raw in conversationIds {
            let id = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !id.isEmpty, !seen.contains(id) else { continue }
            seen.insert(id)
            if let title = title(for: id) {
                result[id] = title
            }
        }
        return result
    }
}
