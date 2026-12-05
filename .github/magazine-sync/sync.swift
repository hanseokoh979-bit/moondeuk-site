// 문득 매거진 목록 자동 업데이트 — 인스타그램 @moonddekk 에 새 캐러셀을 올리면 magazine/feed.json 에 한 편을 더한다.
//
// GitHub Actions(macOS — 표지 글을 애플 Vision 으로 읽는다)가 30분마다 돌린다: .github/workflows/magazine-sync.yml
//
//   swift .github/magazine-sync/sync.swift sync magazine/feed.json magazine/skip.json .github/magazine-sync/places.json
//       인스타그램 API 로 내 게시물을 다 받고(토큰은 환경 변수 IG_TOKEN — 저장소 비밀값. IG_USER_ID 가 있으면 비즈니스 포트폴리오의
//       시스템 사용자 토큰으로 graph.facebook.com/<IG_USER_ID>, 없으면 인스타 로그인 토큰으로 graph.instagram.com/me),
//       목록에 없는 캐러셀(skip.json 의 번호 · 다른 계정 게시물 빼고)을 더한다. 인스타에서 지운 게시물은 목록에서 뺀다
//   swift .github/magazine-sync/sync.swift cover <표지 그림> .github/magazine-sync/places.json
//       맥에서 표지 하나를 읽어 본다(네트워크 없음)
//
// 앱에 실리는 것은 글(제목 · 작은 줄 · 강조 구절 · 장소 · 장 수 · 올린 날)뿐 — 표지 그림은 글자를 읽으려고 잠깐 받고 버린다(저장 · 게시하지 않는다).
// 손으로 다듬은 편(auto 표시 없음)은 건드리지 않는다. 저절로 더한 편에는 "auto": true.

import CoreGraphics
import Foundation
import ImageIO
import Vision

// MARK: 장소 이름표

struct Place: Decodable {
    var name: String
    var lat: Double
    var lng: Double
    var country: String?
    var zoom: Double
    var kind: String
}

func loadPlaces(_ path: String) -> [Place] {
    struct File: Decodable { var places: [Place] }
    guard let data = FileManager.default.contents(atPath: path),
          let file = try? JSONDecoder().decode(File.self, from: data) else { return [] }
    return file.places
}

/// 글에서 장소 하나 — 도시 · 명소가 나라보다 먼저, 같은 갈래면 먼저 나온 것(같은 자리면 긴 이름).
func findPlace(in texts: [String], places: [Place]) -> Place? {
    func rank(_ kind: String) -> Int { kind == "city" ? 0 : kind == "country" ? 1 : 2 }
    for text in texts where !text.isEmpty {
        var best: (place: Place, rank: Int, at: Int)?
        for place in places {
            guard let range = text.range(of: place.name) else { continue }
            let at = text.distance(from: text.startIndex, to: range.lowerBound)
            let r = rank(place.kind)
            if let b = best {
                if r > b.rank { continue }
                if r == b.rank && (at > b.at || (at == b.at && place.name.count <= b.place.name.count)) { continue }
            }
            best = (place, r, at)
        }
        if let best { return best.place }
    }
    return nil
}

// MARK: 표지 글 읽기

struct Cover {
    var title: String
    var kicker: String
    var highlight: String?
    var accent: String?
}

struct RGBA {
    let width: Int
    let height: Int
    let data: [UInt8]

    init?(_ image: CGImage) {
        let w = image.width, h = image.height
        width = w
        height = h
        var buffer = [UInt8](repeating: 0, count: w * h * 4)
        let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        data = buffer
    }

    /// 글자 칸 안의 흰 글자 · 강조색 글자 점의 몫과 강조색 평균
    func inks(in rect: CGRect) -> (white: Double, accent: Double, color: (Double, Double, Double)) {
        let x0 = max(0, Int(rect.minX)), x1 = min(width, Int(rect.maxX))
        let y0 = max(0, Int(rect.minY)), y1 = min(height, Int(rect.maxY))
        guard x1 > x0, y1 > y0 else { return (0, 0, (0, 0, 0)) }
        var white = 0, accent = 0, all = 0
        var sum = (0.0, 0.0, 0.0)
        for y in y0..<y1 {
            for x in x0..<x1 {
                let i = (y * width + x) * 4
                let r = Int(data[i]), g = Int(data[i + 1]), b = Int(data[i + 2])
                all += 1
                let hi = max(r, g, b), lo = min(r, g, b)
                if lo > 200 && hi - lo < 40 { white += 1 }
                else if r > 190 && b < 140 && r - b > 90 && g > 80 {
                    accent += 1
                    sum.0 += Double(r); sum.1 += Double(g); sum.2 += Double(b)
                }
            }
        }
        let n = Double(max(accent, 1))
        return (Double(white) / Double(all), Double(accent) / Double(all), (sum.0 / n, sum.1 / n, sum.2 / n))
    }
}

struct Line {
    var text: String
    var rect: CGRect          // 픽셀 · 위가 0
    var candidate: VNRecognizedText
}

func readCover(_ image: CGImage) -> Cover? {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.recognitionLanguages = ["ko-KR", "en-US"]
    request.usesLanguageCorrection = true
    try? VNImageRequestHandler(cgImage: image).perform([request])
    let W = Double(image.width), H = Double(image.height)
    var lines: [Line] = []
    for observation in request.results ?? [] {
        guard let candidate = observation.topCandidates(1).first else { continue }
        let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let box = observation.boundingBox
        let rect = CGRect(x: box.minX * W, y: (1 - box.maxY) * H, width: box.width * W, height: box.height * H)
        // 왼쪽 위 MOONDEUK 표시 · 사진 출처(@) · 아주 작은 글은 뺀다
        if text.count < 2 || text.uppercased().contains("MOONDEUK") || text.contains("@") { continue }
        if rect.height < H * 0.012 { continue }
        lines.append(Line(text: text, rect: rect, candidate: candidate))
    }
    guard let biggest = lines.max(by: { $0.rect.height < $1.rect.height }) else { return nil }
    let big = biggest.rect.height
    // 제목 — 가장 큰 글에서 위아래로 붙은 글 무리 가운데, 글자 크기가 가장 크게 꺾이는 곳보다 큰 줄들
    // (같은 크기 글자도 Vision 이 재는 높이가 1.5배까지 달라 고정 문턱으로는 작은 줄이 섞이거나 제목 줄이 빠졌다)
    let sizable = lines.filter { $0.rect.height >= big * 0.3 }
    var cluster = [biggest]
    var grew = true
    while grew {
        grew = false
        for line in sizable where !cluster.contains(where: { $0.rect == line.rect }) {
            let top = cluster.map(\.rect.minY).min()!, bottom = cluster.map(\.rect.maxY).max()!
            if line.rect.maxY >= top - big * 0.9 && line.rect.minY <= bottom + big * 0.9 {
                cluster.append(line)
                grew = true
            }
        }
    }
    let heights = cluster.map(\.rect.height).sorted(by: >)
    var cut = 0.0, drop = 1.0
    for k in 0..<max(heights.count - 1, 0) where heights[k] / heights[k + 1] > drop {
        drop = heights[k] / heights[k + 1]
        cut = (heights[k] + heights[k + 1]) / 2
    }
    if drop < 1.3 { cut = 0 }
    var block = cluster.filter { $0.rect.height >= cut }
    block.sort { abs($0.rect.midY - $1.rect.midY) < big * 0.5 ? $0.rect.minX < $1.rect.minX : $0.rect.minY < $1.rect.minY }
    // 같은 줄로 잘려 읽힌 조각은 한 줄로
    var rows: [[Line]] = []
    for line in block {
        if let last = rows.last?.last, abs(last.rect.midY - line.rect.midY) < big * 0.5 { rows[rows.count - 1].append(line) }
        else { rows.append([line]) }
    }
    let title = rows.map { cleanEdge($0.map(\.text).joined(separator: " ")) }.joined(separator: "\n")
    guard title.replacingOccurrences(of: "\n", with: "").count >= 4 else { return nil }

    // 작은 줄 — 제목 바로 위의 작은 글(한 줄이 조각으로 읽히면 옆 조각을 이어 붙인다)
    let top = block.map(\.rect.minY).min()!
    let small = lines.filter { $0.rect.height < max(cut, big * 0.3) }
    var kicker = ""
    if let nearest = small.filter({ $0.rect.maxY <= top + big * 0.2 && $0.rect.maxY >= top - big * 1.8 }).max(by: { $0.rect.maxY < $1.rect.maxY }) {
        let h = nearest.rect.height
        let row = small.filter { abs($0.rect.midY - nearest.rect.midY) < h * 0.5 && abs($0.rect.height - h) < h * 0.35 }.sorted { $0.rect.minX < $1.rect.minX }
        // 가장 가까운 조각에서 양옆으로, 틈이 글자 두 개 높이 안인 조각만
        guard let at = row.firstIndex(where: { $0.rect == nearest.rect }) else { return nil }
        var lo = at, hi = at
        while lo > 0, row[lo].rect.minX - row[lo - 1].rect.maxX < h * 2 { lo -= 1 }
        while hi < row.count - 1, row[hi + 1].rect.minX - row[hi].rect.maxX < h * 2 { hi += 1 }
        kicker = cleanEdge(row[lo...hi].map(\.text).joined(separator: " "))
            .replacingOccurrences(of: "[•∙⋅‧]", with: "·", options: .regularExpression)   // 가운뎃점을 글머리표로 읽기도 한다
    }

    // 강조 구절 — 흰 글자 대신 노랑 · 주황 글자인 글자들(낱말 가운데서 갈리기도 한다 — 「할인 중|이에요」)
    guard let pixels = RGBA(image) else { return Cover(title: title, kicker: kicker) }
    var best = "", bestColor: (Double, Double, Double) = (0, 0, 0), litCount = 0, charCount = 0
    for row in rows {
        var run = "", pending = "", runColor = (0.0, 0.0, 0.0), runLit = 0
        func close() {
            let phrase = run.trimmingCharacters(in: .whitespaces)
            if phrase.count > best.count {
                best = phrase
                let n = Double(max(runLit, 1))
                bestColor = (runColor.0 / n, runColor.1 / n, runColor.2 / n)
            }
            run = ""; pending = ""; runColor = (0, 0, 0); runLit = 0
        }
        for (k, line) in row.enumerated() {
            if k > 0, !run.isEmpty { pending += " " }   // 한 줄이 조각으로 읽혀도 강조는 이어진다(「꼭 남아 있는 | 사진」)
            let string = line.candidate.string
            var i = string.startIndex
            while i < string.endIndex {
                let next = string.index(after: i)
                let ch = string[i]
                if ch.isWhitespace {
                    if !run.isEmpty { pending += String(ch) }
                } else if let box = try? line.candidate.boundingBox(for: i..<next)?.boundingBox {
                    let rect = CGRect(x: box.minX * W, y: (1 - box.maxY) * H, width: box.width * W, height: box.height * H)
                    let ink = pixels.inks(in: rect)
                    if ch.isLetter || ch.isNumber { charCount += 1 }
                    // 글자 칸이 옆 글자에 걸쳐 재일 때가 있어(「중」 칸에 「이」가 섞임) 몫으로 본다
                    if ink.accent >= 0.06 && ink.accent / max(ink.accent + ink.white, 0.0001) >= 0.35 {
                        if ch.isLetter || ch.isNumber { litCount += 1 }
                        run += pending + String(ch)
                        pending = ""
                        runColor.0 += ink.color.0; runColor.1 += ink.color.1; runColor.2 += ink.color.2
                        runLit += 1
                    } else if ch.isLetter || ch.isNumber {
                        close()
                    } else if !run.isEmpty {
                        pending += String(ch)    // 문장 부호는 강조에 붙을 수 있다
                    }
                }
                i = next
            }
        }
        close()
    }
    // 글자가 거의 다 강조색이면 강조가 아니라 제목 색이다
    guard best.count >= 2, litCount < charCount * 9 / 10, title.contains(best) else { return Cover(title: title, kicker: kicker) }
    let phrase = best
    let color = bestColor
    func distance(_ a: (Double, Double, Double), _ b: (Double, Double, Double)) -> Double {
        ((a.0 - b.0) * (a.0 - b.0) + (a.1 - b.1) * (a.1 - b.1) + (a.2 - b.2) * (a.2 - b.2)).squareRoot()
    }
    let accent: String?
    if distance(color, (255, 216, 74)) < 60 { accent = nil }                       // 기본 노랑 — 앱이 알아서
    else if distance(color, (255, 138, 61)) < 60 { accent = "#ff8a3d" }          // 우리 주황
    else { accent = String(format: "#%02x%02x%02x", Int(color.0), Int(color.1), Int(color.2)) }
    return Cover(title: title, kicker: kicker, highlight: phrase, accent: accent)
}

/// 앞뒤의 그림 문자 · 잡티(「" 할인 중이에요」) — 글자 · 숫자로 시작하게
func cleanEdge(_ text: String) -> String {
    var s = text.trimmingCharacters(in: .whitespaces)
    while let first = s.unicodeScalars.first, !(CharacterSet.letters.contains(first) || CharacterSet.decimalDigits.contains(first)) {
        s.removeFirst()
    }
    return s.trimmingCharacters(in: .whitespaces)
}

func image(from data: Data) -> CGImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(source, 0, nil)
}

// MARK: 캡션에서 제목(표지를 못 읽었을 때)

func titleFromCaption(_ caption: String?) -> String? {
    guard let caption else { return nil }
    for raw in caption.split(separator: "\n") {
        var line = String(raw)
        // 앞의 그림 문자 · 「(📌저장)」 같은 머리
        if line.hasPrefix("("), let close = line.firstIndex(of: ")") { line = String(line[line.index(after: close)...]) }
        while let first = line.unicodeScalars.first, !(CharacterSet.letters.contains(first) || CharacterSet.decimalDigits.contains(first)) {
            line.removeFirst()
        }
        line = line.trimmingCharacters(in: .whitespaces)
        if line.count >= 4 { return line.count > 40 ? String(line.prefix(40)) + "…" : line }
    }
    return nil
}

// MARK: 인스타그램 API

struct APIError: Error, CustomStringConvertible {
    var description: String
}

struct Child: Decodable { var id: String; var media_type: String?; var media_url: String?; var thumbnail_url: String? }
struct Children: Decodable { var data: [Child] }
struct Media: Decodable {
    var id: String
    var media_type: String?
    var media_url: String?
    var permalink: String?
    var timestamp: String?
    var caption: String?
    var username: String?
    var children: Children?
}
struct Page: Decodable {
    struct Paging: Decodable { var next: String? }
    var data: [Media]
    var paging: Paging?
}

func get(_ url: URL) async throws -> Data {
    var request = URLRequest(url: url, timeoutInterval: 30)
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    let (data, response) = try await URLSession.shared.data(for: request)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard status == 200 else {
        // 오류 글에 토큰이 섞이지 않게 메시지만
        struct E: Decodable { struct I: Decodable { var message: String?; var code: Int? }; var error: I? }
        let e = try? JSONDecoder().decode(E.self, from: data)
        throw APIError(description: "HTTP \(status) — \(e?.error?.message ?? "알 수 없는 오류") (code \(e?.error?.code.map(String.init) ?? "-"))")
    }
    return data
}

func api(_ path: String, _ query: [String: String], token: String) -> URL {
    // IG_USER_ID 가 있으면 비즈니스 포트폴리오의 시스템 사용자 토큰(만료 없음) — graph.facebook.com,
    // 없으면 인스타 로그인 토큰 — graph.instagram.com. IG_API 는 맥에서 흉내 서버로 시험할 때만
    let env = ProcessInfo.processInfo.environment
    let host = env["IG_USER_ID"].map { $0.isEmpty ? "https://graph.instagram.com/" : "https://graph.facebook.com/" } ?? "https://graph.instagram.com/"
    let base = env["IG_API"] ?? host
    var c = URLComponents(string: base + path)!
    c.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) } + [URLQueryItem(name: "access_token", value: token)]
    return c.url!
}

/// 게시물을 읽을 계정 — 인스타 로그인 토큰이면 「me」, 시스템 사용자 토큰이면 그 인스타 계정 번호(IG_USER_ID)
let userPath: String = {
    let id = ProcessInfo.processInfo.environment["IG_USER_ID"] ?? ""
    return id.isEmpty ? "me" : id
}()

/// 내 게시물 전부(페이지를 끝까지) — 캡션을 못 받는 토큰이면 캡션 없이 다시
func allMedia(token: String) async throws -> [Media] {
    var fields = "id,media_type,media_url,permalink,timestamp,caption,username,children{media_type,media_url,thumbnail_url}"
    var next: URL? = api(userPath + "/media", ["fields": fields, "limit": "50"], token: token)
    var all: [Media] = []
    var retried = false
    while let url = next {
        do {
            let page = try JSONDecoder().decode(Page.self, from: try await get(url))
            all += page.data
            next = page.paging?.next.flatMap(URL.init(string:))
        } catch let error as APIError where !retried && all.isEmpty {
            print("캡션 없이 다시 받는다: \(error)")
            retried = true
            fields = "id,media_type,media_url,permalink,timestamp,username,children{media_type,media_url,thumbnail_url}"
            next = api(userPath + "/media", ["fields": fields, "limit": "50"], token: token)
        }
    }
    return all
}

func shortcode(_ permalink: String?) -> String? {
    guard let permalink, let url = URL(string: permalink) else { return nil }
    let parts = url.pathComponents.filter { $0 != "/" }
    guard let i = parts.firstIndex(where: { $0 == "p" || $0 == "reel" }), i + 1 < parts.count else { return nil }
    return parts[i + 1]
}

/// 올린 날(한국 시각) — 2026-12-03T09:12:33+0000 → 2026-12-03
func koreanDate(_ timestamp: String?) -> String? {
    guard let timestamp else { return nil }
    let parse = DateFormatter()
    parse.locale = Locale(identifier: "en_US_POSIX")
    parse.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZ"
    guard let date = parse.date(from: timestamp) else { return nil }
    let out = DateFormatter()
    out.locale = Locale(identifier: "en_US_POSIX")
    out.timeZone = TimeZone(identifier: "Asia/Seoul")
    out.dateFormat = "yyyy-MM-dd"
    return out.string(from: date)
}

func language(of text: String) -> String {
    if text.unicodeScalars.contains(where: { (0xAC00...0xD7A3).contains($0.value) }) { return "ko" }
    if text.unicodeScalars.contains(where: { (0x3040...0x30FF).contains($0.value) }) { return "ja" }
    return "en"
}

// MARK: 목록 파일(사람이 읽기 좋게 — 한 편에 두 줄)

let keyOrder = ["id", "title", "highlight", "accent", "kicker", "lat", "lng", "zoom", "country", "slides", "posted", "lang", "auto"]
let firstLineKeys: Set<String> = ["id", "title", "highlight", "accent", "kicker"]

func jsonValue(_ value: Any) -> String {
    if let b = value as? Bool, type(of: value) == Bool.self { return b ? "true" : "false" }
    switch value {
    case let n as NSNumber:
        if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "true" : "false" }
        let d = n.doubleValue
        return d == d.rounded() && abs(d) < 1e9 ? String(Int(d)) : String(d)
    case let s as String:
        let data = try! JSONSerialization.data(withJSONObject: [s], options: [.withoutEscapingSlashes])
        let wrapped = String(data: data, encoding: .utf8)!
        return String(wrapped.dropFirst().dropLast())
    default:
        let data = try! JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes])
        return String(data: data, encoding: .utf8)!
    }
}

func render(_ version: Int, _ issues: [[String: Any]]) -> String {
    var lines = ["{", "  \"version\": \(version),", "  \"issues\": ["]
    for (i, issue) in issues.enumerated() {
        let keys = keyOrder.filter { issue[$0] != nil } + issue.keys.filter { !keyOrder.contains($0) }.sorted()
        let first = keys.filter { firstLineKeys.contains($0) }.map { "\"\($0)\": \(jsonValue(issue[$0]!))" }.joined(separator: ", ")
        let rest = keys.filter { !firstLineKeys.contains($0) }.map { "\"\($0)\": \(jsonValue(issue[$0]!))" }.joined(separator: ", ")
        let comma = i == issues.count - 1 ? "" : ","
        lines.append("    { \(first),")
        lines.append("      \(rest) }\(comma)")
    }
    lines.append("  ]")
    lines.append("}")
    return lines.joined(separator: "\n") + "\n"
}

// MARK: 실행

let args = CommandLine.arguments
guard args.count >= 2 else {
    print("쓰는 법: sync <feed.json> <skip.json> <places.json>  |  cover <그림> <places.json>")
    exit(2)
}

if args[1] == "cover", args.count >= 4 {
    guard let data = FileManager.default.contents(atPath: args[2]), let cg = image(from: data) else { print("그림을 못 읽음"); exit(1) }
    let places = loadPlaces(args[3])
    guard let cover = readCover(cg) else { print("표지 글을 못 읽음"); exit(1) }
    let place = findPlace(in: [cover.title + " " + cover.kicker], places: places)
    print("제목: \(cover.title.replacingOccurrences(of: "\n", with: " / "))")
    print("작은 줄: \(cover.kicker)")
    print("강조: \(cover.highlight ?? "-")  색: \(cover.accent ?? "기본 노랑")")
    print("장소: \(place.map { "\($0.name) \($0.country ?? "-") \($0.lat),\($0.lng) ×\($0.zoom)" } ?? "-")")
    exit(0)
}

// 목록 파일을 같은 꼴로 다시 써 본다(맥에서 확인용)
if args[1] == "format", args.count >= 3 {
    let data = FileManager.default.contents(atPath: args[2])!
    let feed = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
    print(render(feed["version"] as? Int ?? 1, feed["issues"] as? [[String: Any]] ?? []), terminator: "")
    exit(0)
}

guard args[1] == "sync", args.count >= 5 else { print("알 수 없는 명령"); exit(2) }
let feedPath = args[2], skipPath = args[3], placesPath = args[4]

guard let token = ProcessInfo.processInfo.environment["IG_TOKEN"], !token.isEmpty else {
    print("IG_TOKEN 이 없어 건너뜀 — 저장소 비밀값 IG_TOKEN 을 넣으면 돈다")
    exit(0)
}

do {
    struct Me: Decodable { var username: String? }
    let me = try JSONDecoder().decode(Me.self, from: try await get(api(userPath, ["fields": "username"], token: token)))
    let media = try await allMedia(token: token)
    print("@\(me.username ?? "?") 게시물 \(media.count)개")

    let feedData = FileManager.default.contents(atPath: feedPath) ?? Data("{\"version\":1,\"issues\":[]}".utf8)
    let feed = (try JSONSerialization.jsonObject(with: feedData)) as? [String: Any] ?? [:]
    let version = feed["version"] as? Int ?? 1
    var issues = feed["issues"] as? [[String: Any]] ?? []
    struct Skip: Decodable { var ids: [String] }
    let skip = Set((FileManager.default.contents(atPath: skipPath).flatMap { try? JSONDecoder().decode(Skip.self, from: $0) })?.ids ?? [])
    let places = loadPlaces(placesPath)

    // 내 게시물의 번호들 — 지운 게시물을 목록에서 빼려고
    var mine: Set<String> = []
    for m in media where me.username == nil || m.username == nil || m.username == me.username {
        if let code = shortcode(m.permalink) { mine.insert(code) }
    }
    var changed = false
    if !mine.isEmpty {
        let before = issues.count
        issues.removeAll { issue in
            guard let id = issue["id"] as? String else { return true }
            if !mine.contains(id) { print("인스타에서 지운 글 — 목록에서 뺌: \(id)"); return true }
            return false
        }
        changed = changed || issues.count != before
    }

    let known = Set(issues.compactMap { $0["id"] as? String })
    var added: Set<String> = []
    for m in media.reversed() {   // 오래된 것부터
        guard let code = shortcode(m.permalink), !known.contains(code), !skip.contains(code) else { continue }
        guard m.media_type == "CAROUSEL_ALBUM" || m.media_type == "IMAGE" else { continue }
        if let mine = me.username, let owner = m.username, owner != mine { continue }
        guard let posted = koreanDate(m.timestamp) else { continue }

        // 표지(첫 장)를 잠깐 받아 글자를 읽는다
        var cover: Cover?
        // 첫 장이 동영상(여행지 소개 꼴의 브이로그)이면 그 표지 그림 — 뒤 장을 읽으면 다른 글이 제목이 된다(2026-12-05 후쿠오카 편)
        let first = m.children?.data.first
        let coverURL = m.media_type == "IMAGE" ? m.media_url
            : first?.media_type == "VIDEO" ? first?.thumbnail_url : first?.media_url
        if let s = coverURL, let url = URL(string: s), let data = try? await get(url), let cg = image(from: data) {
            cover = readCover(cg)
        }
        let title = cover?.title ?? titleFromCaption(m.caption)
        guard let title else { print("제목을 못 얻어 건너뜀: \(code)"); continue }
        let kicker = cover?.kicker ?? ""
        let place = findPlace(in: [title + " " + kicker, m.caption ?? ""], places: places)

        var issue: [String: Any] = ["id": code, "title": title, "kicker": kicker, "posted": posted, "lang": language(of: title), "auto": true]
        if let h = cover?.highlight, title.contains(h) { issue["highlight"] = h }
        if let a = cover?.accent, issue["highlight"] != nil { issue["accent"] = a }
        if let place {
            issue["lat"] = place.lat
            issue["lng"] = place.lng
            issue["zoom"] = place.zoom
            if let c = place.country { issue["country"] = c }
        }
        issue["slides"] = m.media_type == "IMAGE" ? 1 : (m.children?.data.count ?? 1)
        issues.append(issue)
        added.insert(code)
        changed = true
        print("새 글 더함: \(code) — \(title.replacingOccurrences(of: "\n", with: " / "))\(place.map { " · \($0.name)" } ?? "")")
    }

    guard changed else { print("바뀐 것 없음"); exit(0) }
    // 최근에 올린 것이 앞 — 같은 날이면 새로 더한 것이 먼저, 그다음 지금 차례
    let fresh = issues.enumerated().sorted { a, b in
        let pa = a.element["posted"] as? String ?? "", pb = b.element["posted"] as? String ?? ""
        if pa != pb { return pa > pb }
        let na = added.contains(a.element["id"] as? String ?? ""), nb = added.contains(b.element["id"] as? String ?? "")
        if na != nb { return na }
        return na ? a.offset > b.offset : a.offset < b.offset
    }.map(\.element)
    try render(version, fresh).write(toFile: feedPath, atomically: true, encoding: .utf8)
    print("목록을 고쳐 씀 — \(fresh.count)편")
} catch {
    print("::error::매거진 목록을 못 고침 — \(error)")
    exit(1)
}
