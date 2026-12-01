import Foundation
import Security

// MARK: ペンに聞く（B案）— 仕様書 goals/4-muse/files/meruma-ask-pen-handoff.md §4 のデータ形式
// 質問は専用リポ RaMamon000/meruma-questions（Private）へ、記事メタ＋引用＋質問だけを送る。
// 本文全文はシートでトグルをONにしたときだけ questions/<id>.md に同梱する。
// newsletter-reader 本体の暗号化（データキー）には一切触れない。

struct PenArticleRef: Codable, Hashable {
    let newsletter: String
    let title: String
    let issueId: String
    let date: String
    let articleIdx: Int?
    let articleTitle: String?
}

struct PenQuestion: Codable, Identifiable, Hashable {
    let id: String
    let createdAt: String
    let article: PenArticleRef
    let question: String
    let quote: String?
    let hasFullText: Bool
    let contextFile: String?
}

struct PenQuestionResult: Codable, Hashable {
    let questionId: String
    let status: String          // answered / failed
    let answeredAt: String?
    let answerFile: String?
}

struct PenQuestionsFile: Codable {
    var version: Int
    var questions: [PenQuestion]
    var questionResults: [PenQuestionResult]
}

// 端末内に持つ1件分の状態（質問＋送信状態＋取り込んだ回答）
struct PenQAEntry: Codable, Identifiable {
    var question: PenQuestion
    var status: String          // queued（送信待ち）/ waiting（回答待ち）/ answered（回答済み）/ failed（送信失敗）
    var answer: String?
    var contextText: String?    // 端末内だけに保持する送信文脈（再送用。リポへは送信時にだけ送る）
    var id: String { question.id }

    var statusLabel: String {
        switch status {
        case "queued": return "送信待ち"
        case "waiting": return "回答待ち"
        case "answered": return "回答済み"
        case "failed": return "送信失敗"
        default: return status
        }
    }
}

enum PenGitHub {
    static let repo = "RaMamon000/meruma-questions"
    static var token: String {
        get { KeychainToken.load() ?? "" }
        set { KeychainToken.save(newValue) }
    }
    static var hasToken: Bool { !token.isEmpty }

    struct GHFile { let content: Data; let sha: String }

    static func getFile(_ path: String) async throws -> GHFile? {
        var req = request("contents/\(path)")
        req.httpMethod = "GET"
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        if code == 404 { return nil }
        guard code == 200 else { throw NSError(domain: "penGH", code: code) }
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let b64 = (obj?["content"] as? String ?? "").replacingOccurrences(of: "\n", with: "")
        guard let sha = obj?["sha"] as? String, let decoded = Data(base64Encoded: b64) else {
            throw NSError(domain: "penGH", code: -2)
        }
        return GHFile(content: decoded, sha: sha)
    }

    static func putFile(_ path: String, content: Data, message: String, sha: String?) async throws {
        var req = request("contents/\(path)")
        req.httpMethod = "PUT"
        var body: [String: Any] = ["message": message, "content": content.base64EncodedString(), "branch": "main"]
        if let sha { body["sha"] = sha }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (_, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard code == 200 || code == 201 else { throw NSError(domain: "penGH", code: code) }
    }

    private static func request(_ sub: String) -> URLRequest {
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/\(sub)")!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        req.timeoutInterval = 25
        return req
    }

    /// 質問を1件送る。contextText がある場合は questions/<id>.md を先に置き、次に questions.json へ追記する。
    /// questions.json の競合（409/422）は読み戻して1回だけリトライする（仕様書 §4.4）。
    static func send(question: PenQuestion, contextText: String?) async throws {
        if let contextText, let path = question.contextFile {
            let existing = try await getFile(path)
            try await putFile(path, content: Data(contextText.utf8),
                              message: "question context \(question.id)", sha: existing?.sha)
        }
        for attempt in 0..<2 {
            let current = try await getFile("questions.json")
            var file: PenQuestionsFile
            if let current, let decoded = try? JSONDecoder().decode(PenQuestionsFile.self, from: current.content) {
                file = decoded
            } else {
                file = PenQuestionsFile(version: 1, questions: [], questionResults: [])
            }
            if file.questions.contains(where: { $0.id == question.id }) { return }  // 送信済み（冪等）
            file.questions.append(question)
            let data = try JSONEncoder.pen.encode(file)
            do {
                try await putFile("questions.json", content: data,
                                  message: "question \(question.id)", sha: current?.sha)
                return
            } catch let e as NSError where (e.code == 409 || e.code == 422) && attempt == 0 {
                continue
            }
        }
        throw NSError(domain: "penGH", code: 409)
    }

    /// 回答の取り込み。questions.json の questionResults を見て、答えが付いた分の本文を返す。
    static func fetchResults() async throws -> [PenQuestionResult] {
        guard let f = try await getFile("questions.json"),
              let decoded = try? JSONDecoder().decode(PenQuestionsFile.self, from: f.content) else { return [] }
        return decoded.questionResults
    }

    static func fetchAnswer(_ path: String) async throws -> String? {
        guard let f = try await getFile(path) else { return nil }
        return String(data: f.content, encoding: .utf8)
    }
}

extension JSONEncoder {
    static var pen: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }
}

// トークンは端末の Keychain にだけ置く（リポ・UserDefaults には置かない）
enum KeychainToken {
    private static let service = "com.ramamon.meruma.pen"
    private static let account = "meruma-questions-token"

    static func save(_ value: String) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        if value.isEmpty { return }
        var attrs = base
        attrs[kSecValueData as String] = Data(value.utf8)
        SecItemAdd(attrs as CFDictionary, nil)
    }

    static func load() -> String? {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: account,
                                    kSecReturnData as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
