import Foundation

struct SavedPrompt: Codable, Identifiable {
    var id: UUID = UUID()
    var title: String
    var body: String
    var isStarred: Bool = false
}

extension SavedPrompt {
    /// Prompts written by hand, or before stars existed, have no `isStarred`.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try container.decode(String.self, forKey: .title)
        body = try container.decode(String.self, forKey: .body)
        isStarred = try container.decodeIfPresent(Bool.self, forKey: .isStarred) ?? false
    }
}

func resolvePrompt(_ body: String, branchName: String?, projectName: String?, dir: String) -> String {
    body
        .replacingOccurrences(of: "{{branch}}", with: branchName ?? "")
        .replacingOccurrences(of: "{{project}}", with: projectName ?? "")
        .replacingOccurrences(of: "{{dir}}", with: dir)
}
