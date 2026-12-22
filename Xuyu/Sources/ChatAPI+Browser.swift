import Foundation

// MARK: - 云浏览器数据模型与接口

struct BrowserTabItem: Identifiable, Codable, Equatable {
    var id: String
    var title: String
    var url: String

    var hostDisplay: String {
        guard let u = URL(string: url), let h = u.host, !h.isEmpty else {
            return url.isEmpty ? "新标签页" : url
        }
        return h.hasPrefix("www.") ? String(h.dropFirst(4)) : h
    }
}

struct BrowserStateDTO: Decodable, Equatable {
    var available: Bool
    var error: String?
    var tabs: [BrowserTabItem]?
    var activeTabID: String?
    var url: String?
    var title: String?
    var width: Int?
    var height: Int?
    var seq: Int?

    enum CodingKeys: String, CodingKey {
        case available, error, tabs, url, title, width, height, seq
        case activeTabID = "active_tab_id"
    }
}

enum BrowserFrameResult {
    case notModified(url: String?, title: String?, tabID: String?, seq: Int, width: Int, height: Int)
    case updated(data: Data, url: String?, title: String?, tabID: String?, seq: Int, width: Int, height: Int)
}

extension BackendAPI {
    static func browserState(tabID: String? = nil, config: APIConfig) async throws -> BrowserStateDTO {
        var path = "/browser/state"
        if let tabID, !tabID.isEmpty,
           let encoded = tabID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            path += "?tab_id=\(encoded)"
        }
        var req = try request("GET", path, config: config)
        req.timeoutInterval = 14
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await ChatAPI.session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        if http.statusCode == 503, let dto = try? JSONDecoder().decode(BrowserStateDTO.self, from: data) {
            return dto
        }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.http(http.statusCode, String(decoding: data, as: UTF8.self))
        }
        guard let dto = try? JSONDecoder().decode(BrowserStateDTO.self, from: data) else {
            throw APIError.badResponse
        }
        return dto
    }

    static func browserFrame(tabID: String? = nil, lastSeq: Int = 0, config: APIConfig) async throws -> BrowserFrameResult {
        var queryItems: [String] = []
        if let tabID, !tabID.isEmpty,
           let encoded = tabID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            queryItems.append("tab_id=\(encoded)")
        }
        if lastSeq > 0 {
            queryItems.append("seq=\(lastSeq)")
        }
        let path = queryItems.isEmpty ? "/browser/frame" : "/browser/frame?" + queryItems.joined(separator: "&")
        var req = try request("GET", path, config: config)
        req.timeoutInterval = 14
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if lastSeq > 0 {
            req.setValue("\"cb-\(lastSeq)\"", forHTTPHeaderField: "If-None-Match")
        }
        let (data, response) = try await ChatAPI.session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        let seq = Int(http.value(forHTTPHeaderField: "X-Frame-Seq") ?? "") ?? lastSeq
        let w = Int(http.value(forHTTPHeaderField: "X-Frame-Width") ?? "") ?? 1280
        let h = Int(http.value(forHTTPHeaderField: "X-Frame-Height") ?? "") ?? 720
        let pageURL = http.value(forHTTPHeaderField: "X-Page-URL")?.removingPercentEncoding
        let pageTitle = http.value(forHTTPHeaderField: "X-Page-Title")?.removingPercentEncoding
        let activeTab = http.value(forHTTPHeaderField: "X-Tab-Id")
        if http.statusCode == 304 {
            return .notModified(url: pageURL, title: pageTitle, tabID: activeTab, seq: seq, width: w, height: h)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.http(http.statusCode, String(decoding: data, as: UTF8.self))
        }
        return .updated(data: data, url: pageURL, title: pageTitle, tabID: activeTab, seq: seq, width: w, height: h)
    }

    static func browserAction(_ payload: [String: JSONValue], config: APIConfig) async throws -> BrowserStateDTO {
        let body = try JSONEncoder().encode(payload)
        var req = try request("POST", "/browser/action", config: config, body: body)
        req.timeoutInterval = 15
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await ChatAPI.session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        if http.statusCode == 503, let dto = try? JSONDecoder().decode(BrowserStateDTO.self, from: data) {
            return dto
        }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.http(http.statusCode, String(decoding: data, as: UTF8.self))
        }
        guard let dto = try? JSONDecoder().decode(BrowserStateDTO.self, from: data) else {
            throw APIError.badResponse
        }
        return dto
    }
}
