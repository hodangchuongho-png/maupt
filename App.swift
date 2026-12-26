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
struct Media: Codable { let url: String; let fileName: String?; let altText: String?; let position: Int? }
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
    // Mọi ảnh của một màu, nhận theo mã màu trong tên file
    func pictures(_ color: String) -> [String] {
        let code = variants.first { $0.colorName == color }?.colorCode ?? "?"
        return media.filter {
            ($0.fileName ?? $0.url).contains("-\(code)-") || ($0.altText ?? "").hasSuffix("– " + color)
        }
        .sorted { ($0.position ?? 0) < ($1.position ?? 0) }
        .map(\.url)
    }
    func wanted(_ limit: Int) -> [String] {
        var a = colors.flatMap { Array(pictures($0).prefix(limit)) }
        if a.isEmpty { a = media.prefix(limit).map(\.url) }
        if sharedSizeChart == nil, let s = sizeGuideImageUrl { a.append(s) }
        return a
    }
    var cover: String? {
        media.map(\.url).first { FileManager.default.fileExists(atPath: local($0).path) }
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

// Tải ảnh và thu nhỏ còn tối đa 1600px
func saveImage(_ url: String) async throws {
    let file = local(url)
    if FileManager.default.fileExists(atPath: file.path) { return }
    let data = try await get(url)
    let opt = [kCGImageSourceCreateThumbnailFromImageAlways: true,
               kCGImageSourceCreateThumbnailWithTransform: true,
               kCGImageSourceThumbnailMaxPixelSize: 1600] as CFDictionary
    guard let src = CGImageSourceCreateWithData(data as CFData, nil),
          let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opt),
          let jpg = UIImage(cgImage: img).jpegData(compressionQuality: 0.8) else { return }
    try jpg.write(to: file, options: .atomic)
}

@MainActor final class SyncProgress: ObservableObject { @Published var text = "" }

struct StatusRow: View {
    @ObservedObject var progress: SyncProgress
    var body: some View {
        if !progress.text.isEmpty { Text(progress.text).font(.footnote) }
    }
}

@MainActor final class Store: ObservableObject {
    let progress = SyncProgress()
    @Published var products: [Product] = []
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
            progress.text = "Đang đọc danh sách: \(all.count)/\(p.totalItems)"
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
            let saved = UserDefaults.standard.integer(forKey: "limit")
            let limit = saved == 0 ? 4 : saved
            let tag = "|v2|\(limit)"
            let todo = items.filter { full || db[$0.code]?.stamp != $0.stamp + tag }
            var done = 0, failed = 0
            for start in stride(from: 0, to: todo.count, by: 3) {
                await withTaskGroup(of: Product?.self) { g in
                    for item in todo[start..<min(start + 3, todo.count)] {
                        g.addTask {
                            do {
                                var p = try JSONDecoder().decode(Product.self, from: await get("\(API)/\(item.code)"))
                                for u in p.wanted(limit) { try await saveImage(u) }
                                p.price = item.price
                                p.stamp = item.stamp + tag
                                return p
                            } catch { return nil }
                        }
                    }
                    for await p in g {
                        done += 1
                        if let p { db[p.code] = p } else { failed += 1 }
                        progress.text = "Đang tải \(done)/\(todo.count) mẫu (lỗi \(failed))"
                    }
                }
                if start % 150 == 0 { save() }
            }
            progress.text = "Xong. Mới/đổi: \(todo.count - failed), lỗi: \(failed)"
                + (failed > 0 ? ". Bấm Cập nhật để tải lại mẫu lỗi." : "")
        } catch { progress.text = "Không tải được. Kiểm tra mạng rồi bấm lại." }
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

// Ảnh phóng to: chụm 2 ngón hoặc chạm 2 lần
struct Zoom: UIViewRepresentable {
    let url: String
    final class Box: UIScrollView, UIScrollViewDelegate {
        let pic = UIImageView()
        override func layoutSubviews() {
            super.layoutSubviews()
            if zoomScale == 1 { pic.frame = bounds; contentSize = bounds.size }
        }
        func viewForZooming(in s: UIScrollView) -> UIView? { pic }
        @objc func double(_ g: UITapGestureRecognizer) {
            if zoomScale > 1 { setZoomScale(1, animated: true); return }
            let p = g.location(in: pic)
            let w = bounds.width / 3, h = bounds.height / 3
            zoom(to: CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h), animated: true)
        }
    }
    func makeUIView(context: Context) -> Box {
        let box = Box()
        box.delegate = box
        box.maximumZoomScale = 6
        box.pic.contentMode = .scaleAspectFit
        box.pic.image = UIImage(contentsOfFile: local(url).path)
        box.addSubview(box.pic)
        let tap = UITapGestureRecognizer(target: box, action: #selector(Box.double(_:)))
        tap.numberOfTapsRequired = 2
        box.addGestureRecognizer(tap)
        return box
    }
    func updateUIView(_ box: Box, context: Context) {}
}

struct Viewer: View {
    let urls: [String]
    @State var current: String
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            TabView(selection: $current) {
                ForEach(urls, id: \.self) { Zoom(url: $0).tag($0) }
            }
            .tabViewStyle(.page)
            Button { dismiss() } label: {
                Image(systemName: "xmark.circle.fill").font(.largeTitle).foregroundStyle(.white, .gray)
            }.padding()
        }
    }
}

struct Shot: Identifiable { let id: String }

// Ảnh nhỏ cho danh sách và lưới, giúp cuộn mượt
let thumbs = NSCache<NSString, UIImage>()
struct Thumb: View {
    let url: String?
    var body: some View {
        if let img = load() {
            Image(uiImage: img).resizable().scaledToFit()
        } else {
            Image(systemName: "photo").foregroundStyle(.secondary)
        }
    }
    func load() -> UIImage? {
        guard let url else { return nil }
        if let c = thumbs.object(forKey: url as NSString) { return c }
        let opt = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                   kCGImageSourceThumbnailMaxPixelSize: 500] as CFDictionary
        guard let src = CGImageSourceCreateWithURL(local(url) as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opt) else { return nil }
        let img = UIImage(cgImage: cg)
        thumbs.setObject(img, forKey: url as NSString)
        return img
    }
}

struct Detail: View {
    let p: Product
    @State private var color = ""
    @State private var loading = false
    @State private var note = ""
    @State private var shot: Shot?
    var body: some View {
        let c = color.isEmpty ? (p.colors.first ?? "") : color
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                let all = p.pictures(c)
                let have = all.filter { FileManager.default.fileExists(atPath: local($0).path) }
                if have.isEmpty {
                    Text("Chưa có ảnh màu này trong máy").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 300)
                } else {
                    TabView {
                        ForEach(have, id: \.self) { u in
                            Pic(url: u).onTapGesture { shot = Shot(id: u) }
                        }
                    }
                    .tabViewStyle(.page)
                    .indexViewStyle(.page(backgroundDisplayMode: .always))
                    .frame(height: 440).id(c)
                    Text("\(have.count)/\(all.count) ảnh. Vuốt ngang để xem, chạm ảnh để zoom").font(.caption)
                }
                if have.count < all.count {
                    Button(loading ? "Đang tải…" : "Tải đủ ảnh màu này") {
                        loading = true
                        Task {
                            var failed = 0
                            for u in all { do { try await saveImage(u) } catch { failed += 1 } }
                            note = failed > 0 ? "Lỗi \(failed) ảnh, kiểm tra mạng rồi bấm lại" : ""
                            loading = false
                        }
                    }.disabled(loading)
                    Text(note).font(.caption)
                }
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
        .fullScreenCover(item: $shot) { s in
            Viewer(urls: p.pictures(color.isEmpty ? (p.colors.first ?? "") : color)
                .filter { FileManager.default.fileExists(atPath: local($0).path) }, current: s.id)
        }
    }
}

struct Home: View {
    @StateObject private var store = Store()
    @State private var q = ""
    @State private var cat = "Tất cả"
    @AppStorage("limit") private var limit = 4
    @AppStorage("grid") private var grid = false
    var body: some View {
        let cats = ["Tất cả"] + Set(store.products.flatMap { ($0.categories ?? []).map(\.name) }).sorted()
        let shown = store.products.filter { p in
            (cat == "Tất cả" || (p.categories ?? []).contains { $0.name == cat }) &&
            (q.isEmpty || p.code.localizedCaseInsensitiveContains(q) || p.name.localizedCaseInsensitiveContains(q))
        }
        NavigationStack {
            Group {
                if grid {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                StatusRow(progress: store.progress)
                Picker("Loại", selection: $cat) { ForEach(cats, id: \.self) { Text($0).tag($0) } }
                    .pickerStyle(.navigationLink)
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), spacing: 10)], spacing: 16) {
                                ForEach(shown) { p in
                                    NavigationLink { Detail(p: p) } label: {
                                        VStack(spacing: 4) {
                                            Thumb(url: p.cover).frame(height: 140)
                                            Text(p.code).font(.subheadline.bold()).foregroundStyle(.primary)
                                            Text(money(p.price)).font(.caption).foregroundStyle(.secondary)
                                        }.frame(maxWidth: .infinity)
                                    }.buttonStyle(.plain)
                                }
                            }
                        }.padding(.horizontal)
                    }
                } else {
                    List {
                StatusRow(progress: store.progress)
                Picker("Loại", selection: $cat) { ForEach(cats, id: \.self) { Text($0).tag($0) } }
                    .pickerStyle(.navigationLink)
                ForEach(shown) { p in
                    NavigationLink { Detail(p: p) } label: {
                        HStack {
                            Thumb(url: p.cover).frame(width: 64, height: 80)
                            VStack(alignment: .leading) {
                                Text(p.code).font(.headline)
                                Text(p.name).font(.caption).lineLimit(2)
                                Text(money(p.price)).font(.subheadline)
                            }
                        }
                    }
                }
                    }
                }
            }
            .navigationTitle("\(shown.count) mẫu")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $q, placement: .navigationBarDrawer(displayMode: .always), prompt: "Gõ mã, ví dụ 386")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button { grid.toggle() } label: {
                        Image(systemName: grid ? "list.bullet" : "square.grid.3x3")
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                Menu("Cập nhật") {
                    Button("Tải mẫu mới") { Task { await store.update(full: false) } }
                    Button("Làm mới tồn kho (lâu hơn)") { Task { await store.update(full: true) } }
                    Picker("Ảnh tải sẵn", selection: $limit) {
                        Text("4 ảnh mỗi màu").tag(4)
                        Text("Tất cả các góc (rất nặng)").tag(99)
                    }
                }.disabled(store.busy)
                }
            }
        }
    }
}

@main struct PTApp: App {
    var body: some Scene { WindowGroup { Home() } }
}
