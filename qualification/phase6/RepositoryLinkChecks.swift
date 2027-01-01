import Foundation

@main
struct RepositoryLinkChecks {
    static func main() {
        func accepted(_ raw: String, _ expected: String) {
            precondition(ContinuumRepositoryLink.publicLink(raw)?.absoluteString == expected, raw)
        }
        func refused(_ raw: String) {
            precondition(ContinuumRepositoryLink.publicLink(raw) == nil, "unexpected acceptance")
        }
        accepted("https://example.org/repo.json", "https://example.org/repo.json")
        accepted(" https://EXAMPLE.ORG:443/repo.json ", "https://example.org/repo.json")
        for invalid in ["", "example.org/repo.json", "http://example.org/repo.json",
                        "file:///tmp/repo.json", "https://user:secret@example.org/repo.json",
                        "https://example.org/repo.json?token=secret",
                        "https://example.org/repo.json?",
                        "https://example.org/repo.json#private",
                        "https://example.org/repo.json#",
                        "https://", "https://examp\nle.org/repo.json",
                        "https://example.org/" + String(repeating: "a", count: 4096)] {
            refused(invalid)
        }
        let saved = ContinuumRepositoryLink.savedLinks([
            "https://example.org/repo.json", "https://EXAMPLE.ORG:443/repo.json",
            "http://bad.example/repo.json", "https://another.example/repo.json"
        ])
        precondition(saved.map(\.absoluteString) == [
            "https://example.org/repo.json", "https://another.example/repo.json"
        ])
        print("Repository link policy checks passed")
    }
}
