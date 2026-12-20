import Combine
import Foundation

struct SavedRoom: Codable, Identifiable, Hashable {
    let username: String
    var isFavorite: Bool
    var lastOpened: Date
    var addedAt: Date

    var id: String { username }
}

final class RoomStore: ObservableObject {
    static let shared = RoomStore()
    private static let defaultsKey = "savedRooms.v1"
    @Published private(set) var rooms: [SavedRoom] = []

    private init() {
        guard let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
              let saved = try? JSONDecoder().decode([SavedRoom].self, from: data) else { return }
        rooms = saved
    }

    var favorites: [SavedRoom] {
        rooms.filter(\.isFavorite).sorted { $0.username.localizedCaseInsensitiveCompare($1.username) == .orderedAscending }
    }

    var history: [SavedRoom] {
        rooms.sorted { $0.lastOpened > $1.lastOpened }
    }

    func isFavorite(_ username: String) -> Bool {
        rooms.first(where: { $0.username == username })?.isFavorite ?? false
    }

    func recordOpen(_ username: String) {
        let now = Date()
        if let index = rooms.firstIndex(where: { $0.username == username }) {
            rooms[index].lastOpened = now
        } else {
            rooms.append(SavedRoom(username: username, isFavorite: false, lastOpened: now, addedAt: now))
        }
        if rooms.count > 50 {
            let keep = Set(rooms.sorted { lhs, rhs in
                if lhs.isFavorite != rhs.isFavorite { return lhs.isFavorite }
                return lhs.lastOpened > rhs.lastOpened
            }.prefix(50).map(\.username))
            rooms.removeAll { !keep.contains($0.username) }
        }
        save()
    }

    func toggleFavorite(_ username: String) {
        if let index = rooms.firstIndex(where: { $0.username == username }) {
            rooms[index].isFavorite.toggle()
        } else {
            let now = Date()
            rooms.append(SavedRoom(username: username, isFavorite: true, lastOpened: now, addedAt: now))
        }
        save()
    }

    func remove(_ username: String) {
        rooms.removeAll { $0.username == username }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(rooms) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}

enum RoomLiveStatus: Equatable, Sendable {
    case live
    case privateShow
    case offline
    case notFound
    case unknown

    var title: String {
        switch self {
        case .live: return "直播中"
        case .privateShow: return "私密直播"
        case .offline: return "未开播"
        case .notFound: return "房间不存在"
        case .unknown: return "状态未知"
        }
    }
}

enum RoomStatusChecker {
    private static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    static func check(_ username: String) async -> RoomLiveStatus {
        let encoded = username.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? username
        for host in ["hu.stripchat.com", "stripchat.com"] {
            guard let url = URL(string: "https://\(host)/api/front/v2/models/username/\(encoded)/cam") else { continue }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
            request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
            request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
            request.setValue("https://\(host)/\(username)", forHTTPHeaderField: "Referer")
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  let http = response as? HTTPURLResponse else { continue }
            if http.statusCode == 404 { return .notFound }
            guard http.statusCode == 200,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if let error = object["error"] as? String, error.lowercased().contains("not found") {
                return .notFound
            }
            guard let user = object["user"] as? [String: Any] else { return .unknown }
            let userInfo = user["user"] as? [String: Any] ?? user
            let status = (userInfo["status"] as? String)?.lowercased() ?? ""
            let camAvailable = object["isCamAvailable"] as? Bool ?? true
            let camActive = object["isCamActive"] as? Bool ?? true
            switch status {
            case "public" where camAvailable && camActive:
                return .live
            case "private", "groupshow", "p2p", "virtualprivate", "p2pvoice":
                return .privateShow
            case "off", "idle":
                return .offline
            default:
                let isLive = (user["isLive"] as? Bool) ?? (userInfo["isLive"] as? Bool) ?? false
                if isLive && camAvailable && camActive { return .live }
                return status.isEmpty ? .unknown : .offline
            }
        }
        return .unknown
    }
}
