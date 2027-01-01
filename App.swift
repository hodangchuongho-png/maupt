import SwiftUI
import ImageIO
import UniformTypeIdentifiers

let API = "https://autumn.pt2000.com.vn/api/v1/public/products"

struct Page: Codable { let items: [Item]; let totalItems: Int }
struct Item: Codable {
    let code: String; let price: Double?; let colorCount: Int?; let sizes: [String]?
    let primaryMedia: Media?
    let canSell: Bool?; let comparePrice: Double?; let discountPercent: Double?; let saleEndsUtc: String?; let colors: [Hex]?
    var stamp: String { "\(price ?? 0)|\(colorCount ?? 0)|\((sizes ?? []).joined())|\(primaryMedia?.url ?? "")" }
}
struct Media: Codable { let url: String; let fileName: String?; let altText: String?; let position: Int? }
struct Variant: Codable { let colorCode: String; let colorName: String; let sizeName: String; let availableQuantity: Int?; let price: Double? }
struct Cat: Codable { let name: String }
struct Chart: Codable { let headers: [String]; let rows: [[String]] }
struct Product: Codable, Identifiable {
    let code: String; let name: String
    let categories: [Cat]?; let variants: [Variant]; let media: [Media]
    let sharedSizeChart: Chart?; let sizeGuideImageUrl: String?
    var price: Double?
    let descriptionHtml: String?
    var updated: Date?
    var manual: Bool?
    var stub: Bool?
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
        if !progress.text.isEmpty {
            Text(progress.text).font(.footnote).task(id: progress.text) {
                if progress.text.hasPrefix("Xong"), (try? await Task.sleep(nanoseconds: 5_000_000_000)) != nil { progress.text = "" }
            }
        }
    }
}

@MainActor final class Store: ObservableObject {
    let progress = SyncProgress()
    @Published var info: [String: Info] = (try? JSONDecoder().decode([String: Info].self, from: Data(contentsOf: docs.appendingPathComponent("info.json")))) ?? [:]
    @Published var notes = UserDefaults.standard.dictionary(forKey: "notes") as? [String: String] ?? [:]
    func setNote(_ code: String, _ text: String) {
        notes[code] = text.isEmpty ? nil : text
        version += 1
        UserDefaults.standard.set(notes, forKey: "notes")
    }
    @Published var shop = UserDefaults.standard.dictionary(forKey: "shop") as? [String: Double] ?? [:]
    @Published var tags = UserDefaults.standard.dictionary(forKey: "tags") as? [String: String] ?? [:]
    @Published var products: [Product] = []
    @Published var busy = false
    var db: [String: Product] = [:]
    var order: [String] = UserDefaults.standard.stringArray(forKey: "order") ?? []
    private let file = docs.appendingPathComponent("db.json")

    init() {
        if let d = try? Data(contentsOf: file), let x = try? JSONDecoder().decode([String: Product].self, from: d) { db = x }
        publish()
    }
    @Published var version = 0
    var quiet = false
    func publish() {
        defer { version += 1 }
        var seen = Set<String>()
        products = (order + db.keys.sorted()).compactMap { seen.insert($0).inserted ? db[$0] : nil }
        // Giá sale tại cửa hàng đè lên giá web khi hiển thị
        for i in products.indices { if let s = shop[products[i].code] { products[i].price = s } }
        // Mã có giá sale nhưng chưa có mẫu trong máy
        for (code, price) in shop.sorted(by: { $0.key < $1.key }) where db[code] == nil {
            let dict: [String: Any] = ["code": code, "name": "Chưa có ảnh", "price": price, "stub": true,
                                       "variants": [[String: Any]](), "media": [[String: Any]]()]
            if let d = try? JSONSerialization.data(withJSONObject: dict), let p = try? JSONDecoder().decode(Product.self, from: d) { products.append(p) }
        }
    }
    func save() {
        try? JSONEncoder().encode(db).write(to: file, options: .atomic)
        UserDefaults.standard.set(order, forKey: "order")
        publish()
    }
    func page(_ query: String, _ n: Int) async throws -> Page {
        try JSONDecoder().decode(Page.self, from: await get("\(API)?\(query)page=\(n)&pageSize=24&sort=newest"))
    }
    // Đọc 6 trang cùng lúc cho nhanh
    func list(_ query: String) async throws -> [Item] {
        let first = try await page(query, 1)
        let last = max(1, (first.totalItems + 23) / 24)
        var pages = [1: first.items]
        for start in stride(from: 2, through: last, by: 6) {
            try await withThrowingTaskGroup(of: (Int, [Item]).self) { g in
                for n in start...min(start + 5, last) { g.addTask { (n, try await self.page(query, n).items) } }
                for try await (n, items) in g { pages[n] = items }
            }
            if !quiet { progress.text = "Đang đọc danh sách \(pages.count * 100 / last)%" }
        }
        return (1...last).flatMap { pages[$0] ?? [] }
    }
    var limit: Int {
        let n = UserDefaults.standard.integer(forKey: "limit")
        return n == 0 ? 4 : n
    }
    // Lấy chi tiết một mẫu; ảnh lỗi không làm mất mẫu
    nonisolated func fetch(_ code: String, _ old: Product?, _ limit: Int, _ price: Double?) async -> (Product?, Int) {
        var p: Product
        if let old { p = old } else {
            guard let d = try? await get("\(API)/\(code)"),
                  let n = try? JSONDecoder().decode(Product.self, from: d) else { return (nil, 0) }
            p = n
            p.updated = Date()
        }
        p.price = price ?? p.variants.compactMap(\.price).min() ?? p.price
        var bad = 0
        for u in p.wanted(limit) { do { try await saveImage(u) } catch { bad += 1 } }
        return (p, bad)
    }
    func refresh(_ code: String) async -> String {
        let (p, bad) = await fetch(code, nil, lightCodes.contains(code) ? 1 : limit, nil)
        if let r = try? await page("q=\(code)&", 1) { remember(r.items.filter { $0.code == code }) }
        guard let p else { return "Không cập nhật được, kiểm tra mạng" }
        db[code] = p
        save()
        return bad > 0 ? "Đã cập nhật, còn thiếu \(bad) ảnh" : "Đã cập nhật"
    }
    // 0: mẫu mới, 1: giá và giảm giá, 2: mẫu hết hàng, 3: làm mới tất cả
    func update(_ mode: Int) async {
        busy = true
        UIApplication.shared.isIdleTimerDisabled = true
        defer { busy = false; quiet = false; UIApplication.shared.isIdleTimerDisabled = false; save() }
        do {
            var items: [Item] = []
            if mode == 0 {
                // Chỉ đọc trang mới nhất, gặp trang toàn mẫu đã có thì dừng
                var n = 1
                while true {
                    progress.text = "Đang xem trang mới nhất \(n)"
                    let p = try await page("", n)
                    items += p.items
                    if p.items.allSatisfy({ db[$0.code] != nil }) || n * 24 >= p.totalItems { break }
                    n += 1
                }
            } else if mode != 2 {
                items = try await list("")
                UserDefaults.standard.set(items.map(\.code), forKey: "listed")
            }
            if mode >= 2 {
                let out = await soldOut(items)
                lightCodes.formUnion(out.map(\.code).filter { db[$0] == nil })
                items += out
            }
            remember(items)
            for i in items { db[i.code]?.price = i.price }
            let known = Set(order)
            order = items.map(\.code).filter { !known.contains($0) } + order
            let limit = self.limit
            let light = lightCodes
            let todo = Array(items.filter { i in
                guard mode != 3, let p = db[i.code], p.manual != true else { return true }
                return mode == 1 && p.wanted(light.contains(i.code) ? 1 : limit).contains { !has($0) }
            }.reversed())
            var done = 0, failed = 0
            let began = Date()
            for start in stride(from: 0, to: todo.count, by: 4) {
                await withTaskGroup(of: (Product?, Int).self) { g in
                    for item in todo[start..<min(start + 4, todo.count)] {
                        let old = mode == 3 ? nil : db[item.code]
                        let n = light.contains(item.code) ? 1 : limit
                        g.addTask { await self.fetch(item.code, old, n, item.price) }
                    }
                    for await (p, _) in g {
                        done += 1
                        if let p { db[p.code] = p } else { failed += 1 }
                        let left = Int(Date().timeIntervalSince(began) / Double(done) * Double(todo.count - done))
                        progress.text = "Đang tải \(done * 100 / todo.count)% (\(done)/\(todo.count)), còn khoảng \(left / 60) phút \(left % 60) giây"
                    }
                }
                if start % 100 == 0 { save() }
            }
            progress.text = "Xong: tải \(todo.count - failed) mẫu, lỗi \(failed)"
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
    let first: Product
    var start = ""
    @EnvironmentObject var store: Store
    var p: Product { store.products.first { $0.code == first.code } ?? first }
    @State private var syncing = false
    @State private var result = ""
    @State private var color = ""
    @State private var loading = false
    @State private var viewing = ""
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
                    TabView(selection: $viewing) {
                        ForEach(have, id: \.self) { u in
                            Pic(url: u).onTapGesture { shot = Shot(id: u) }.tag(u)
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
                        lightCodes.remove(p.code)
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
                Badge(code: p.code)
                if p.stub == true { AddPhotoLink(p: p) }
                if let n = store.notes[p.code] { Text("Chú thích: \(n)").font(.subheadline) }
                if !result.isEmpty { Text(result).font(.footnote) }
                if let d = p.updated { Text("Cập nhật lúc \(d.formatted(date: .numeric, time: .shortened))").font(.caption).foregroundStyle(.secondary) }
                Text("Màu (\(p.colors.count))").font(.headline)
                ForEach(p.colors, id: \.self) { name in
                    Button { color = name } label: {
                        Label(name, systemImage: name == c ? "checkmark.circle.fill" : "circle")
                    }
                }
                Text("Size màu \(c) (tồn lúc cập nhật)").font(.headline)
                ForEach(p.variants.filter { $0.colorName == c }, id: \.sizeName) { v in
                    HStack { Text(v.sizeName).bold(); Spacer(); Text(p.manual == true ? "" : "còn \(v.availableQuantity ?? 0)") }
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
        .onAppear { if color.isEmpty { color = start } }
        .modifier(Actions(p: p, color: color.isEmpty ? (p.colors.first ?? "") : color, result: $result, viewing: viewing))
        .fullScreenCover(item: $shot) { s in
            Viewer(urls: p.pictures(color.isEmpty ? (p.colors.first ?? "") : color)
                .filter { FileManager.default.fileExists(atPath: local($0).path) }, current: s.id)
        }
    }
}

struct Home: View {
    @StateObject private var store = Store()
    @State private var index = Index()
    @State private var found = Found()
    @State private var q = ""
    @State private var lastQ = ""
    @State private var cat = "Tất cả"
    @State private var sort = 0
    @State private var managing = false
    @State private var shopping = false
    @State private var picked: Set<String> = []
    @State private var colorTitle = "Màu"
    @AppStorage("limit") private var limit = 4
    @AppStorage("grid") private var grid = false
    @AppStorage("cols") private var cols = 3
    @GestureState private var pinch: CGFloat = 1
    var key: String { "\(q)|\(cat)|\(sort)|\(picked.sorted())|\(store.version)|\(store.tags.count)" }

    var bar: some View {
        VStack(spacing: 4) {
            StatusRow(progress: store.progress)
            HStack {
                Menu {
                    Picker("Loại", selection: $cat) { ForEach(found.cats, id: \.self) { Text($0).tag($0) } }
                } label: { Label(cat, systemImage: "line.3.horizontal.decrease.circle").lineLimit(1) }
                Spacer()
                ColorMenu(found: { found }, picked: $picked, title: $colorTitle)
                Spacer()
                Menu {
                    Picker("Sắp xếp", selection: $sort) {
                        Text("Mới nhất").tag(0)
                        Text("Giá thấp → cao").tag(1)
                        Text("Giá cao → thấp").tag(2)
                        Text("Cũ nhất").tag(3)
                        Text("Đang giảm giá").tag(4)
                        Text("Đã hết hàng").tag(5)
                    }
                } label: { Label(["Mới nhất", "Giá tăng", "Giá giảm", "Cũ nhất", "Giảm giá", "Hết hàng"][sort], systemImage: "arrow.up.arrow.down").lineLimit(1) }
                Button { grid.toggle() } label: { Image(systemName: grid ? "list.bullet" : "square.grid.3x3") }.padding(.leading, 8)
            }
            if !q.isEmpty { Button("Tìm \"\(q)\" trên web") { Task { await store.webSearch(q) } }.disabled(store.busy) }
        }.padding(.horizontal).padding(.vertical, 8).background(.bar)
    }
    var results: some View {
        ScrollView {
            if grid {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: cols), spacing: 16) {
                    ForEach(found.shown) { p in Cell(p: p, picked: picked, cols: cols).buttonStyle(.plain) }
                }.padding(.horizontal)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(found.shown) { p in
                        Cell(p: p, picked: picked, cols: 0).buttonStyle(.plain).padding(.vertical, 8)
                        Divider()
                    }
                }.padding(.horizontal)
            }
        }
        .scrollDismissesKeyboard(.immediately)
        .scaleEffect(grid ? min(1.25, max(0.8, pinch)) : 1)
        .animation(.spring(response: 0.3), value: pinch)
        .simultaneousGesture(MagnificationGesture()
            .updating($pinch) { v, state, _ in state = v }
            .onEnded { v in
                guard grid else { return }
                withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
                    if v > 1.1 { cols = max(1, cols - 1) } else if v < 0.9 { cols = min(3, cols + 1) }
                }
            })
    }
    var body: some View {
        NavigationStack {
            results
            .safeAreaInset(edge: .top) { bar }
            .navigationTitle("\(found.shown.count) mẫu")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $q, placement: .navigationBarDrawer(displayMode: .always), prompt: "Gõ mã, ví dụ 386")
            .onChange(of: cat) { _ in picked = []; colorTitle = "Màu" }
            .task(id: key) {
                // Chờ ngừng gõ rồi mới lọc
                if q != lastQ {
                    if (try? await Task.sleep(nanoseconds: 300_000_000)) == nil { return }
                    lastQ = q
                }
                index.build(store)
                found = index.find(q, cat, picked, sort, store.saleInfo)
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    NavigationLink { PhotoSearch() } label: { Image(systemName: "camera.viewfinder") }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu("Cập nhật") {
                        Button("Tải mẫu mới (nhanh)") { Task { await store.update(0) } }
                        Button("Cập nhật giá, giảm giá") { Task { await store.update(1) } }
                        Button("Quét mẫu hết hàng") { Task { await store.update(2) } }
                        Button("Làm mới tất cả (rất lâu)") { Task { await store.update(3) } }
                        Button("Giá sale, thêm mẫu") { shopping = true }
                        Button("Dọn dẹp, dung lượng") { managing = true }
                        Button("Nhận diện hình in (AI)") { Task { await store.scan() } }
                        Picker("Ảnh tải sẵn", selection: $limit) {
                            Text("4 ảnh mỗi màu").tag(4)
                            Text("Tất cả các góc (rất nặng)").tag(99)
                        }
                    }.disabled(store.busy)
                }
            }
        }
        .sheet(isPresented: $shopping) { ShopView().environmentObject(store) }
        .sheet(isPresented: $managing) { Manage(list: found.shown).environmentObject(store) }
        .environmentObject(store)
    }
}

@main struct PTApp: App {
    var body: some Scene { WindowGroup { Home() } }
}
