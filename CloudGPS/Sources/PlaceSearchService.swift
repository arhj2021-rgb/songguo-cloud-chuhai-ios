import Foundation
import MapKit
import CoreLocation

struct PlaceHit: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let context: String
    let lat: Double
    let lon: Double
    let priority: Int
    let order: Int

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    var subtitle: String {
        let coords = String(format: "%.5f, %.5f", lat, lon)
        return context.isEmpty ? coords : "\(context) · \(coords)"
    }
}

/// 地点搜索：移植松果网络安卓版 map_page.dart 的本地精选城市/国家、
/// 中国省市区表、英文别名和 Photon 在线地名源，并补充 iOS 原生 MapKit 搜索。
@MainActor
final class PlaceSearchService {
    static let shared = PlaceSearchService()

    private struct CatalogEntry: Decodable {
        let name: String
        let lat: Double
        let lon: Double
    }

    private struct Catalog: Decodable {
        let cities: [CatalogEntry]
        let countries: [CatalogEntry]
        let aliases: [String: String]
    }

    private struct ChinaPlace {
        let name: String
        let short: String
        let level: Int
        let province: String
        let city: String
        let lat: Double
        let lon: Double
        let pinyin: String
    }

    private var catalog: Catalog?
    private var chinaPlaces: [ChinaPlace] = []
    private var loaded = false

    private init() {}

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true

        if let url = Bundle.main.url(forResource: "place_catalog", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(Catalog.self, from: data) {
            catalog = decoded
        }

        if let url = Bundle.main.url(forResource: "china_admin", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let rows = try? JSONSerialization.jsonObject(with: data) as? [[Any]] {
            chinaPlaces.reserveCapacity(rows.count)
            for row in rows {
                guard row.count >= 8,
                      let name = row[0] as? String,
                      let level = (row[2] as? NSNumber)?.intValue,
                      let lat = (row[5] as? NSNumber)?.doubleValue,
                      let lon = (row[6] as? NSNumber)?.doubleValue else { continue }
                let short = row[1] as? String ?? name
                let province = row[3] as? String ?? ""
                let city = row[4] as? String ?? ""
                let pinyin = row[7] as? String ?? ""
                chinaPlaces.append(ChinaPlace(
                    name: name,
                    short: short,
                    level: level,
                    province: province,
                    city: city,
                    lat: lat,
                    lon: lon,
                    pinyin: pinyin
                ))
            }
        }
    }

    func randomCity() -> (name: String, lat: Double, lon: Double) {
        loadIfNeeded()
        let cities = catalog?.cities ?? []
        guard let hit = cities.randomElement() else {
            return ("随机位置", 31.2304, 121.4737)
        }
        let city = hit.name.components(separatedBy: " · ").first ?? hit.name
        return (city, hit.lat, hit.lon)
    }

    func search(_ rawQuery: String) async -> [PlaceHit] {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        loadIfNeeded()

        let normalized = query.lowercased()
        let alias = catalog?.aliases[normalized] ?? query
        let queryNorm = Self.normalizePlaceQuery(alias)

        // 1. 内置精选国家/城市（与安卓版一致的匹配与优先级）。
        var curated: [PlaceHit] = []
        let entries = (catalog?.countries ?? []) + (catalog?.cities ?? [])
        for entry in entries {
            let place = entry.name.components(separatedBy: " · ").first ?? entry.name
            let placeNorm = Self.normalizePlaceQuery(place)
            let lowerName = entry.name.lowercased()
            let exact = placeNorm == queryNorm || lowerName == normalized || lowerName == alias.lowercased()
            let prefix = queryNorm.count >= 2 &&
                (placeNorm.hasPrefix(queryNorm) || queryNorm.hasPrefix(placeNorm))
            let match = exact || lowerName.contains(query.lowercased()) ||
                lowerName.contains(alias.lowercased()) || prefix
            guard match else { continue }
            curated.append(PlaceHit(
                id: "curated-\(curated.count)-\(entry.name)",
                name: entry.name,
                context: "内置地点",
                lat: entry.lat,
                lon: entry.lon,
                priority: exact ? 0 : 400,
                order: curated.count
            ))
        }

        // 2. 中国省市区表（含拼音和简称）。
        var chinaHits: [PlaceHit] = []
        for variant in [alias, query] {
            for hit in Self.matchChinaPlaces(variant, places: chinaPlaces) {
                if chinaHits.contains(where: { Self.samePoint($0.lat, $0.lon, hit.lat, hit.lon) }) { continue }
                chinaHits.append(hit)
            }
        }

        var local = chinaHits + curated
        local.sort { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            return lhs.order < rhs.order
        }

        var combined = local
        // 精确命中本地时不再在线请求，避免同名河流/村寨压掉正主。
        if !local.contains(where: { $0.priority == 0 }) {
            async let photon = Self.photonExpanded(query)
            async let apple = Self.appleSearch(query)
            let remotePhoton = await photon
            let remoteApple = await apple
            for hit in remotePhoton + remoteApple {
                if combined.contains(where: { Self.samePoint($0.lat, $0.lon, hit.lat, hit.lon) }) { continue }
                combined.append(hit)
            }
        }

        combined.sort { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            return lhs.order < rhs.order
        }
        return Array(combined.prefix(10))
    }

    private static func normalizePlaceQuery(_ input: String) -> String {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        text = text.components(separatedBy: .whitespacesAndNewlines).joined()
        let suffixes = [
            "特别行政区", "维吾尔自治区", "壮族自治区", "回族自治区",
            "自治区", "自治州", "自治县", "自治旗", "地区", "省", "市", "县", "区", "旗"
        ]
        for suffix in suffixes where text.count > suffix.count && text.hasSuffix(suffix) {
            text = String(text.dropLast(suffix.count))
            break
        }
        return text
    }

    private static func matchChinaPlaces(_ query: String, places: [ChinaPlace]) -> [PlaceHit] {
        let normalized = normalizePlaceQuery(query)
        guard !normalized.isEmpty else { return [] }

        var scored: [(place: ChinaPlace, score: Int)] = []
        for place in places {
            let name = place.name.lowercased()
            let short = place.short.lowercased()
            let pinyin = place.pinyin.lowercased()
            var score = 0
            if normalized == name || normalized == short {
                score = 1000
            } else if !pinyin.isEmpty && normalized == pinyin {
                score = 900
            } else if name.hasPrefix(normalized) || short.hasPrefix(normalized) {
                score = 800
            } else if !pinyin.isEmpty && pinyin.hasPrefix(normalized) {
                score = 700
            } else if normalized.count >= 2 && (name.contains(normalized) || short.contains(normalized)) {
                score = 600
            } else if normalized.count >= 2 && !pinyin.isEmpty && pinyin.contains(normalized) {
                score = 500
            }
            if score > 0 { scored.append((place, score)) }
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            // 同名时省 > 地级市 > 县区。
            if lhs.place.level != rhs.place.level { return lhs.place.level < rhs.place.level }
            if lhs.place.name.count != rhs.place.name.count { return lhs.place.name.count < rhs.place.name.count }
            return lhs.place.name < rhs.place.name
        }

        var hits: [PlaceHit] = []
        var seen = Set<String>()
        for entry in scored {
            let place = entry.place
            let key = "\(place.name)|\(place.province)|\(place.city)"
            guard seen.insert(key).inserted else { continue }
            var parts: [String] = []
            for value in [place.province, place.city] {
                if value.isEmpty || value == place.name || value == place.short || parts.contains(value) { continue }
                parts.append(value)
            }
            hits.append(PlaceHit(
                id: "cn-\(hits.count)-\(place.name)-\(place.city)",
                name: place.name,
                context: parts.joined(separator: " · "),
                lat: place.lat,
                lon: place.lon,
                priority: 1000 - entry.score,
                order: hits.count
            ))
            if hits.count >= 12 { break }
        }
        return hits
    }

    private static func samePoint(_ lat1: Double, _ lon1: Double, _ lat2: Double, _ lon2: Double) -> Bool {
        abs(lat1 - lat2) < 0.00025 && abs(lon1 - lon2) < 0.00025
    }

    private static func photonExpanded(_ query: String) async -> [PlaceHit] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        var variants = [q]
        let looksChinese = q.unicodeScalars.contains { $0.value >= 0x4E00 && $0.value <= 0x9FFF }
        let hasSuffix = ["市", "县", "区", "旗", "盟", "州"].contains { q.hasSuffix($0) }
        if looksChinese && !hasSuffix {
            variants.append(contentsOf: ["\(q)市", "\(q)县", "\(q)区"])
        }

        let batches = await withTaskGroup(of: [PlaceHit].self, returning: [[PlaceHit]].self) { group in
            for variant in variants {
                group.addTask { await photonSearch(variant, limit: 8, adminOnly: true) }
            }
            var all: [[PlaceHit]] = []
            for await batch in group { all.append(batch) }
            return all
        }

        var merged: [PlaceHit] = []
        for batch in batches {
            for hit in batch {
                if merged.contains(where: { samePoint($0.lat, $0.lon, hit.lat, hit.lon) }) { continue }
                merged.append(hit)
            }
        }

        let normalizedQuery = normalizePlaceQuery(q)
        func rank(_ hit: PlaceHit) -> Int {
            let name = normalizePlaceQuery(hit.name)
            if name == normalizedQuery { return 0 }
            if name.hasPrefix(normalizedQuery) { return 1 }
            return 2
        }

        var ranked: [PlaceHit] = []
        for (index, hit) in merged.enumerated() {
            ranked.append(PlaceHit(
                id: "photon-\(index)-\(hit.name)",
                name: hit.name,
                context: hit.context,
                lat: hit.lat,
                lon: hit.lon,
                priority: rank(hit) * 100 + hit.priority,
                order: index
            ))
        }
        ranked.sort { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            return lhs.order < rhs.order
        }
        return Array(ranked.prefix(8))
    }

    private static func photonSearch(_ query: String, limit: Int, adminOnly: Bool) async -> [PlaceHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var components = URLComponents(string: "https://photon.komoot.io/api/")
        components?.queryItems = [
            URLQueryItem(name: "q", value: trimmed),
            URLQueryItem(name: "limit", value: "\(limit)")
        ]
        guard let url = components?.url else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue("SongguoCloudGPS-iOS/2.1.0 (local app)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let decoded = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let features = decoded["features"] as? [[String: Any]] else { return [] }

            let adminTypes: Set<String> = [
                "city", "county", "district", "state", "region", "state_district",
                "town", "village", "locality", "administrative", "country"
            ]

            var hits: [PlaceHit] = []
            var seen = Set<String>()
            for (index, raw) in features.enumerated() {
                guard let geometry = raw["geometry"] as? [String: Any],
                      let coords = geometry["coordinates"] as? [Any],
                      coords.count >= 2,
                      let lon = (coords[0] as? NSNumber)?.doubleValue,
                      let lat = (coords[1] as? NSNumber)?.doubleValue,
                      let props = raw["properties"] as? [String: Any] else { continue }

                func text(_ key: String) -> String {
                    if let value = props[key] as? String { return value.trimmingCharacters(in: .whitespacesAndNewlines) }
                    return ""
                }

                var name = text("name")
                if name.isEmpty { name = text("street") }
                if name.isEmpty { name = text("city") }
                if name.isEmpty { name = trimmed }
                if name.count > 28 { name = String(name.prefix(28)) + "…" }

                let type = text("type")
                let isAdmin = adminTypes.contains(type)
                if adminOnly && !isAdmin { continue }

                let state = text("state")
                let county = text("county")
                let city = text("city")
                let countryCode = text("countrycode").uppercased()
                let country = countryCode == "CN" ? "中国" : countryCode
                var parts: [String] = []
                for value in [state, county, city] {
                    if value.isEmpty || value == name || parts.contains(value) { continue }
                    parts.append(value)
                }
                let context = parts.prefix(2).joined(separator: " · ")
                let key = isAdmin ? "A|\(name)|\(context)|\(countryCode)"
                    : "P|\(name)|\(context)|\(String(format: "%.3f", lat))|\(String(format: "%.3f", lon))"
                guard seen.insert(key).inserted else { continue }

                let priority: Int
                switch type {
                case "city", "county", "state", "region", "state_district", "country":
                    priority = 100
                case "town", "village", "locality":
                    priority = 80
                case "district":
                    priority = 60
                case "house", "street":
                    priority = 40
                default:
                    priority = 50
                }
                hits.append(PlaceHit(
                    id: "photon-raw-\(index)-\(name)",
                    name: name,
                    context: context.isEmpty ? country : context,
                    lat: lat,
                    lon: lon,
                    priority: priority,
                    order: index
                ))
            }
            hits.sort { lhs, rhs in
                if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
                return lhs.order < rhs.order
            }
            return Array(hits.prefix(limit))
        } catch {
            return []
        }
    }

    private static func appleSearch(_ query: String) async -> [PlaceHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = trimmed
        request.resultTypes = [.address, .pointOfInterest]
        do {
            let response = try await MKLocalSearch(request: request).start()
            var hits: [PlaceHit] = []
            for (index, item) in response.mapItems.prefix(10).enumerated() {
                let mark = item.placemark
                let rawName = item.name ?? mark.name ?? ""
                let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, mark.coordinate.latitude != 0 || mark.coordinate.longitude != 0 else { continue }
                var parts: [String] = []
                for value in [mark.locality, mark.subAdministrativeArea, mark.administrativeArea, mark.country] {
                    guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !value.isEmpty, value != name, !parts.contains(value) else { continue }
                    parts.append(value)
                }
                hits.append(PlaceHit(
                    id: "apple-\(index)-\(name)",
                    name: String(name.prefix(32)),
                    context: parts.prefix(2).joined(separator: " · "),
                    lat: mark.coordinate.latitude,
                    lon: mark.coordinate.longitude,
                    priority: 110 + index,
                    order: index
                ))
            }
            return hits
        } catch {
            return []
        }
    }
}