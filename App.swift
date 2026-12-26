import SwiftUI
import ImageIO
import UniformTypeIdentifiers

let API = "https://autumn.pt2000.com.vn/api/v1/public/products"

struct Page: Codable { let items: [Item]; let totalItems: Int }
struct Item: Codable {
    let code: String; let price: Double?; let colorCount: Int?; let sizes: [String]?
    let primaryMedia: Media?
    var stamp: String { "\(price ?? 0)|\(colorCount ?? 0)|\((sizes ?? []).joined())|\(primaryMedia?.url ?? "")" }
}
struct Media: Codable { let url: String; let altText: String?; let position: Int? }
struct Variant: Codable { let colorCode: String; let colorName: String; let sizeName: String; let availableQuantity: Int? }
struct Cat: Codable { let name: String }
struct Chart: Codable { let headers: [String]; let rows: [[String]] }
struct Product: Codable, Identifiable {
    let code: String; let name: String
    let categories: [Cat]?; let variants: [Variant]; let media: [Media]
    let sharedSizeChart: Chart?; let sizeGuideImageUrl: String?
    var price: Double?
    var stamp: String?
    var id: String { code }
    var colors: [String] {
        var seen: [String] = []
        for v in variants where !seen.contains(v.colorName) { seen.append(v.colorName) }
        return seen
    }
    // Ảnh đầu tiên của mỗi màu
    func image(_ color: String) -> String? {
        let m = media.sorted { ($0.position ?? 0) < ($1.position ?? 0) }
        return (m.first { ($0.altText ?? "").hasSuffix("– " + color) } ?? m.first)?.url
    }
    var images: [String] {
        var a = colors.compactMap { image($0) }
        if sharedSizeChart == nil, let s = sizeGuideImageUrl { a.append(s) }
        return a
    }
}

let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
func local(_ url: String) -> URL {
    let name = url.components(separatedBy: "/images/").last!.replacingOccurrences(of: "/", with: "_")
    return docs.appendingPathComponent(name)
}

func get(_ s: String) async throws -> Data {
    guard let u = URL(string: s) ?? URL(string: s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!) else { throw URLError(.badURL) }
    var last: Error = URLError(.unknown)
    for _ in 0..<3 {
        do {
            let (d, r) = try await URLSession.shared.data(from: u)
            guard (r as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            return d
        } catch { last = error; try await Task.sleep(nanoseconds: 1_000_000_000) }
    }
    throw last
}

// Tải ảnh và thu nhỏ còn tối đa 900px
func saveImage(_ url: String) async throws {
    let file = local(url)
    if FileManager.default.fileExists(atPath: file.path) { return }
    let data = try await get(url)
    let opt = [kCGImageSourceCreateThumbnailFromImageAlways: true,
               kCGImageSourceCreateThumbnailWithTransform: true,
               kCGImageSourceThumbnailMaxPixelSize: 900] as CFDictionary
    guard let src = CGImageSourceCreateWithData(data as CFData, nil),
          let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opt),
          let jpg = UIImage(cgImage: img).jpegData(compressionQuality: 0.8) else { return }
    try jpg.write(to: file, options: .atomic)
}

@MainActor final class Store: ObservableObject {
    @Published var products: [Product] = []
    @Published var status = ""
    @Published var busy = false
    private var db: [String: Product] = [:]
    private var order: [String] = UserDefaults.standard.stringArray(forKey: "order") ?? []
    private let file = docs.appendingPathComponent("db.json")

    init() {
        if let d = try? Data(contentsOf: file), let x = try? JSONDecoder().decode([String: Product].self, from: d) { db = x }
        publish()
    }
    func publish() {
        var seen = Set<String>()
        products = (order + db.keys.sorted()).compactMap { seen.insert($0).inserted ? db[$0] : nil }
    }
    func save() {
        try? JSONEncoder().encode(db).write(to: file, options: .atomic)
        UserDefaults.standard.set(order, forKey: "order")
        publish()
    }
    func list(_ query: String) async throws -> [Item] {
        var all: [Item] = []
        var page = 1
        while true {
            let p = try JSONDecoder().decode(Page.self, from: await get("\(API)?\(query)page=\(page)&pageSize=24&sort=newest"))
            all += p.items
            status = "Đang đọc danh sách: \(all.count)/\(p.totalItems)"
            if p.items.isEmpty || all.count >= p.totalItems { return all }
            page += 1
        }
    }
    func update(full: Bool) async {
        busy = true
        UIApplication.shared.isIdleTimerDisabled = true
        defer { busy = false; UIApplication.shared.isIdleTimerDisabled = false; save() }
        do {
            var items: [Item]
            do { items = try await list("") }
            catch {
                items = try await list("category=LEGACY_TAT_CA_SAN_PHAM_NAM&")
                items += try await list("category=LEGACY_TAT_CA_SAN_PHAM_NU&")
            }
            order = items.map(\.code)
            let todo = items.filter { full || db[$0.code]?.stamp != $0.stamp }
            var done = 0, failed = 0
            for start in stride(from: 0, to: todo.count, by: 3) {
                await withTaskGroup(of: Product?.self) { g in
                    for item in todo[start..<min(start + 3, todo.count)] {
                        g.addTask {
                            do {
                                var p = try JSONDecoder().decode(Product.self, from: await get("\(API)/\(item.code)"))
                                for u in p.images { try await saveImage(u) }
                                p.price = item.price
                                p.stamp = item.stamp
                                return p
                            } catch { return nil }
                        }
                    }
                    for await p in g {
                        done += 1
                        if let p { db[p.code] = p } else { failed += 1 }
                        status = "Đang tải \(done)/\(todo.count) mẫu (lỗi \(failed))"
                    }
                }
                if start % 30 == 0 { save() }
            }
            status = "Xong. Mới/đổi: \(todo.count - failed), lỗi: \(failed)"
                + (failed > 0 ? ". Bấm Cập nhật để tải lại mẫu lỗi." : "")
        } catch { status = "Không tải được. Kiểm tra mạng rồi bấm lại." }
    }
}

struct Pic: View {
    let url: String?
    var body: some View {
        if let url, let img = UIImage(contentsOfFile: local(url).path) {
            Image(uiImage: img).resizable().scaledToFit()
        } else {
            Image(systemName: "photo").foregroundStyle(.secondary)
        }
    }
}

func money(_ p: Double?) -> String { p.map { "\(Int($0).formatted()) đ" } ?? "" }

struct Detail: View {
    let p: Product
    @State private var color = ""
    var body: some View {
        let c = color.isEmpty ? (p.colors.first ?? "") : color
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Pic(url: p.image(c)).frame(maxWidth: .infinity, minHeight: 300)
                Text(p.name).font(.headline)
                Text(money(p.price)).font(.title2.bold())
                Text("Màu (\(p.colors.count))").font(.headline)
                ForEach(p.colors, id: \.self) { name in
                    Button { color = name } label: {
                        Label(name, systemImage: name == c ? "checkmark.circle.fill" : "circle")
                    }
                }
                Text("Size màu \(c) (tồn lúc cập nhật)").font(.headline)
                ForEach(p.variants.filter { $0.colorName == c }, id: \.sizeName) { v in
                    HStack { Text(v.sizeName).bold(); Spacer(); Text("còn \(v.availableQuantity ?? 0)") }
                }
                if let t = p.sharedSizeChart {
                    Text("Bảng số đo").font(.headline)
                    ScrollView(.horizontal) {
                        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                            GridRow { ForEach(Array(t.headers.enumerated()), id: \.offset) { Text($0.element).bold() } }
                            ForEach(Array(t.rows.enumerated()), id: \.offset) { row in
                                GridRow { ForEach(Array(row.element.enumerated()), id: \.offset) { Text($0.element) } }
                            }
                        }.font(.caption)
                    }
                } else if let s = p.sizeGuideImageUrl {
                    Pic(url: s)
                }
            }.padding()
        }.navigationTitle(p.code)
    }
}

struct Home: View {
    @StateObject private var store = Store()
    @State private var q = ""
    @State private var cat = "Tất cả"
    var body: some View {
        let cats = ["Tất cả"] + Set(store.products.flatMap { ($0.categories ?? []).map(\.name) }).sorted()
        let shown = store.products.filter { p in
            (cat == "Tất cả" || (p.categories ?? []).contains { $0.name == cat }) &&
            (q.isEmpty || p.code.localizedCaseInsensitiveContains(q) || p.name.localizedCaseInsensitiveContains(q))
        }
        NavigationStack {
            List {
                if !store.status.isEmpty { Text(store.status).font(.footnote) }
                Picker("Loại", selection: $cat) { ForEach(cats, id: \.self) { Text($0) } }
                ForEach(shown) { p in
                    NavigationLink { Detail(p: p) } label: {
                        HStack {
                            Pic(url: p.images.first).frame(width: 64, height: 80)
                            VStack(alignment: .leading) {
                                Text(p.code).font(.headline)
                                Text(p.name).font(.caption).lineLimit(2)
                                Text(money(p.price)).font(.subheadline)
                            }
                        }
                    }
                }
            }
            .navigationTitle("\(shown.count) mẫu")
            .searchable(text: $q, placement: .navigationBarDrawer(displayMode: .always), prompt: "Gõ mã, ví dụ 386")
            .toolbar {
                Menu("Cập nhật") {
                    Button("Tải mẫu mới") { Task { await store.update(full: false) } }
                    Button("Làm mới tồn kho (lâu hơn)") { Task { await store.update(full: true) } }
                }.disabled(store.busy)
            }
        }
    }
}

@main struct PTApp: App {
    var body: some Scene { WindowGroup { Home() } }
}
