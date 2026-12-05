import Foundation

/// Google Tasks REST API v1 client.
public final class GoogleTasksClient: TasksBackend {
    public typealias TokenProvider = (_ forceRefresh: Bool) async throws -> String

    private let token: TokenProvider
    private let session: URLSession
    private let base = URL(string: "https://tasks.googleapis.com/tasks/v1/")!

    public init(session: URLSession = .shared, token: @escaping TokenProvider) {
        self.session = session
        self.token = token
    }

    // MARK: Lists

    public func lists() async throws -> [ListInfo] {
        try await paged("users/@me/lists", query: []).map { item in
            ListInfo(id: item["id"] as? String ?? "", title: item["title"] as? String ?? "")
        }
    }

    public func defaultListID() async throws -> String {
        let json = try await object(try await send("GET", "users/@me/lists/@default"))
        guard let id = json["id"] as? String else { throw GoogleAPIError.badResponse }
        return id
    }

    public func createList(title: String) async throws -> ListInfo {
        let json = try await object(try await send("POST", "users/@me/lists", body: ["title": title]))
        guard let id = json["id"] as? String else { throw GoogleAPIError.badResponse }
        return ListInfo(id: id, title: json["title"] as? String ?? title)
    }

    public func deleteList(id: String) async throws {
        do {
            _ = try await send("DELETE", "users/@me/lists/\(escape(id))")
        } catch GoogleAPIError.notFound {
            // Already gone.
        }
    }

    // MARK: Tasks

    public func tasks(listID: String, updatedMin: Date?) async throws -> [GoogleTask] {
        var query = [
            URLQueryItem(name: "showCompleted", value: "true"),
            // Tasks completed in Google's own apps are "hidden"; without this they'd look deleted.
            URLQueryItem(name: "showHidden", value: "true"),
            URLQueryItem(name: "showDeleted", value: "true"),
        ]
        if let updatedMin {
            query.append(URLQueryItem(name: "updatedMin", value: Self.rfc3339.string(from: updatedMin)))
        }
        return try await paged("lists/\(escape(listID))/tasks", query: query).map { parseTask($0, listID: listID) }
    }

    public func create(_ fields: TaskFields, listID: String) async throws -> GoogleTask {
        let data = try await send("POST", "lists/\(escape(listID))/tasks", body: body(fields))
        return parseTask(try await object(data), listID: listID)
    }

    public func update(taskID: String, listID: String, fields: TaskFields) async throws -> GoogleTask {
        let data = try await send("PATCH", "lists/\(escape(listID))/tasks/\(escape(taskID))", body: body(fields))
        return parseTask(try await object(data), listID: listID)
    }

    public func delete(taskID: String, listID: String) async throws {
        do {
            _ = try await send("DELETE", "lists/\(escape(listID))/tasks/\(escape(taskID))")
        } catch GoogleAPIError.notFound {
            // Already gone.
        }
    }

    // MARK: Encoding

    private func body(_ f: TaskFields) -> [String: Any] {
        var b: [String: Any] = [
            "title": f.title,
            "notes": f.notes.isEmpty ? NSNull() : f.notes,
            "status": f.completed ? "completed" : "needsAction",
            // Google keeps only the date part of `due`.
            "due": f.due.map { "\($0)T00:00:00.000Z" } ?? NSNull(),
        ]
        if !f.completed { b["completed"] = NSNull() }
        return b
    }

    private func parseTask(_ j: [String: Any], listID: String) -> GoogleTask {
        let fields = TaskFields(
            title: j["title"] as? String ?? "",
            notes: j["notes"] as? String ?? "",
            completed: (j["status"] as? String) == "completed",
            due: (j["due"] as? String).flatMap(Day.init(string:))
        )
        return GoogleTask(
            id: j["id"] as? String ?? "",
            listID: listID,
            fields: fields,
            updated: (j["updated"] as? String).flatMap(Self.parseDate),
            deleted: j["deleted"] as? Bool ?? false
        )
    }

    // MARK: Transport

    private func paged(_ path: String, query: [URLQueryItem]) async throws -> [[String: Any]] {
        var items: [[String: Any]] = []
        var pageToken: String?
        repeat {
            var q = query + [URLQueryItem(name: "maxResults", value: "100")]
            if let pageToken { q.append(URLQueryItem(name: "pageToken", value: pageToken)) }
            let json = try await object(try await send("GET", path, query: q))
            items += json["items"] as? [[String: Any]] ?? []
            pageToken = json["nextPageToken"] as? String
        } while pageToken != nil
        return items
    }

    private func send(_ method: String, _ path: String, query: [URLQueryItem] = [],
                      body: [String: Any]? = nil) async throws -> Data {
        var components = URLComponents(url: URL(string: path, relativeTo: base)!, resolvingAgainstBaseURL: true)!
        if !query.isEmpty { components.queryItems = query }
        let url = components.url!

        var forceRefresh = false
        var attempt = 0
        while true {
            attempt += 1
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.timeoutInterval = 20
            request.setValue("Bearer \(try await token(forceRefresh))", forHTTPHeaderField: "Authorization")
            if let body {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
            }

            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw GoogleAPIError.badResponse }
            switch http.statusCode {
            case 200..<300:
                return data
            case 401 where !forceRefresh:
                forceRefresh = true // access token expired early; refresh once and retry
            case 404:
                throw GoogleAPIError.notFound
            case 429 where attempt < 4, 500..<600 where attempt < 4:
                try await Task.sleep(nanoseconds: UInt64(pow(2, Double(attempt))) * 500_000_000)
            default:
                let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])
                    .flatMap { ($0["error"] as? [String: Any])?["message"] as? String }
                    ?? String(decoding: data.prefix(200), as: UTF8.self)
                throw GoogleAPIError.http(status: http.statusCode, message: message)
            }
        }
    }

    private func object(_ data: Data) async throws -> [String: Any] {
        if data.isEmpty { return [:] }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw GoogleAPIError.badResponse
        }
        return json
    }

    private func escape(_ id: String) -> String {
        id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? id
    }

    static let rfc3339: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func parseDate(_ s: String) -> Date? {
        if let d = rfc3339.date(from: s) { return d }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }
}
