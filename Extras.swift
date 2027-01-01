import SwiftUI
import UniformTypeIdentifiers

struct Hex: Codable { let name: String; let hexValue: String? }
struct Info: Codable {
    var canSell: Bool?; var comparePrice: Double?; var discount: Double?; var saleEnds: String?
    var hex: [String: String]?
    var onSale: Bool {
        if let s = saleEnds, let d = ISO8601DateFormatter().date(from: s), d < Date() { return false }
        return (discount ?? 0) > 0 || comparePrice != nil
    }
}
var lightCodes: Set<String> {
    get { Set(UserDefaults.standard.stringArray(forKey: "light") ?? []) }
    set { UserDefaults.standard.set(Array(newValue), forKey: "light") }
}
func has(_ url: String) -> Bool { FileManager.default.fileExists(atPath: local(url).path) }

extension Store {
    var saleInfo: [String: Info] {
        var a = info
        for c in shop.keys { a[c, default: Info()].discount = 1; a[c]?.saleEnds = nil }
        return a
    }
    func remember(_ items: [Item]) {
        var all = info
        for i in items {
            all[i.code] = Info(canSell: i.canSell, comparePrice: i.comparePrice, discount: i.discountPercent, saleEnds: i.saleEndsUtc,
                hex: Dictionary((i.colors ?? []).map { ($0.name, $0.hexValue ?? "") }, uniquingKeysWith: { a, _ in a }))
        }
        info = all
        try? JSONEncoder().encode(all).write(to: docs.appendingPathComponent("info.json"))
    }
    // Quét theo đầu mã để lấy cả mẫu hết hàng
    func soldOut(_ known: [Item]) async -> [Item] {
        var seen = Set(known.map(\.code))
        let prefixes = Set((known.map(\.code) + Array(db.keys)).compactMap { $0.split(separator: "-").first.map(String.init) })
        var out: [Item] = []
        quiet = true
        defer { quiet = false }
        for (n, x) in prefixes.sorted().enumerated() {
            progress.text = "Đang quét mẫu hết hàng \(n * 100 / max(1, prefixes.count))%"
            guard let e = x.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
                  let a = try? await list("q=\(e)&") else { continue }
            out += a.filter { $0.canSell == false && seen.insert($0.code).inserted }
        }
        return out
    }
    func webSearch(_ q: String) async {
        busy = true
        defer { busy = false }
        guard let e = q.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
              let r = try? await page("q=\(e)&", 1) else { progress.text = "Không tìm được, kiểm tra mạng"; return }
        remember(r.items)
        var n = 0
        for i in r.items where db[i.code] == nil {
            if let p = await fetch(i.code, nil, 1, i.price).0 { db[p.code] = p; order.append(p.code); n += 1 }
        }
        save()
        progress.text = "Xong: thêm \(n) mẫu từ web"
    }
    func lighten(_ codes: [String]) {
        for c in codes {
            guard let p = db[c], p.manual != true else { continue }
            for color in p.colors { for u in p.pictures(color).dropFirst() { try? FileManager.default.removeItem(at: local(u)) } }
        }
        lightCodes.formUnion(codes)
        thumbs.removeAllObjects()
        objectWillChange.send()
    }
    // Chỉ đề nghị xoá khi trang riêng của mẫu trả về 404
    func removedCodes() async -> [String] {
        busy = true
        defer { busy = false }
        let listed = Set(UserDefaults.standard.stringArray(forKey: "listed") ?? [])
        if listed.isEmpty { progress.text = "Hãy bấm Tải mẫu mới trước"; return [] }
        let check = db.keys.filter { !listed.contains($0) && db[$0]?.manual != true }
        var gone: [String] = []
        for (n, c) in check.enumerated() {
            progress.text = "Đang kiểm tra \(n + 1)/\(check.count)"
            if let u = URL(string: "\(API)/\(c)"), let r = try? await URLSession.shared.data(from: u).1,
               (r as? HTTPURLResponse)?.statusCode == 404 { gone.append(c) }
        }
        progress.text = "Xong: \(gone.count) mẫu web đã gỡ"
        return gone
    }
    func delete(_ codes: [String]) {
        lighten(codes)
        for c in codes {
            if let p = db[c] { for u in p.media.map(\.url) + [p.sizeGuideImageUrl].compactMap({ $0 }) { try? FileManager.default.removeItem(at: local(u)) } }
            db[c] = nil
        }
        save()
    }
}

struct Badge: View {
    @EnvironmentObject var store: Store
    let code: String
    var body: some View {
        if let s = store.shop[code] {
            let old = max(store.info[code]?.comparePrice ?? 0, store.db[code]?.price ?? 0)
            Text("Sale tại cửa hàng").font(.caption2).foregroundStyle(.red)
            if old > s {
                HStack(spacing: 4) {
                    Text(money(old)).strikethrough()
                    Text("-\(Int(((old - s) / old * 100).rounded()))%").foregroundStyle(.red)
                }.font(.caption2)
            }
        } else if let i = store.info[code] {
            if i.canSell == false { Text("Hết hàng trên web").font(.caption2).foregroundStyle(.orange) }
            if i.onSale {
                HStack(spacing: 4) {
                    if let c = i.comparePrice { Text(money(c)).strikethrough() }
                    if let d = i.discount { Text("-\(Int(d))%").foregroundStyle(.red) }
                }.font(.caption2)
            }
        }
    }
}

// Ảnh kèm dải trắng: mã, giá, size, màu
func watermark(_ p: Product, _ img: UIImage, _ hex: [String: String], _ current: String) -> UIImage {
    let w = img.size.width, u = w / 24
    var sizes: [String] = []
    for v in p.variants where !sizes.contains(v.sizeName) { sizes.append(v.sizeName) }
    let size = sizes.count > 3 ? "\(sizes.first!) → \(sizes.last!)" : sizes.joined(separator: ", ")
    let text = NSMutableAttributedString()
    func add(_ s: String, _ font: CGFloat, _ color: UIColor = .black, outline: Bool = false, line: Bool = false) {
        var a: [NSAttributedString.Key: Any] = [.font: UIFont.boldSystemFont(ofSize: font), .foregroundColor: color]
        if outline { a[.strokeColor] = UIColor.gray; a[.strokeWidth] = -2.5 }
        if line { a[.underlineStyle] = NSUnderlineStyle.thick.rawValue; a[.underlineColor] = outline ? UIColor.gray : color }
        text.append(NSAttributedString(string: s, attributes: a))
    }
    add("\(p.code)  ·  \(money(p.price))\n", u * 1.2)
    add("Size: \(size)\nMàu: ", u)
    for (n, name) in p.colors.enumerated() {
        let v = UInt32((hex[name] ?? "").dropFirst(), radix: 16)
        let r = CGFloat((v ?? 0) >> 16 & 255) / 255, g = CGFloat((v ?? 0) >> 8 & 255) / 255, b = CGFloat((v ?? 0) & 255) / 255
        add(name, u, UIColor(red: r, green: g, blue: b, alpha: 1), outline: 0.3 * r + 0.6 * g + 0.1 * b > 0.7, line: name == current)
        if n < p.colors.count - 1 { add("  ·  ", u) }
    }
    let box = text.boundingRect(with: CGSize(width: w - 2 * u, height: 4000), options: .usesLineFragmentOrigin, context: nil)
    let f = UIGraphicsImageRendererFormat()
    f.scale = 1
    let full = CGSize(width: w, height: img.size.height + ceil(box.height) + 2 * u)
    return UIGraphicsImageRenderer(size: full, format: f).image { c in
        UIColor.white.setFill()
        c.fill(CGRect(origin: .zero, size: full))
        img.draw(at: .zero)
        text.draw(with: CGRect(x: u, y: img.size.height + u, width: w - 2 * u, height: ceil(box.height)), options: .usesLineFragmentOrigin, context: nil)
    }
}

struct Actions: ViewModifier {
    @EnvironmentObject var store: Store
    let p: Product
    let color: String
    @Binding var result: String
    let viewing: String
    @State private var editing = false
    @State private var note = ""
    func edit(_ scan: Bool) {
        note = store.notes[p.code] ?? ""
        if scan {
            let urls = p.pictures(color)
            Task {
                let found = await Task.detached { readText(urls) }.value
                note = [note, found].filter { !$0.isEmpty }.joined(separator: " ")
                editing = true
            }
        } else { editing = true }
    }
    func body(content: Content) -> some View {
        content.toolbar {
            Menu {
                Button("Cập nhật mẫu này") { result = "Đang tải…"; Task { result = await store.refresh(p.code) } }
                Button("Sao chép liên kết") { UIPasteboard.general.string = "https://pt2000.com.vn/san-pham/\(p.code).html"; result = "Đã chép liên kết" }
                Button("Tải ảnh có watermark") {
                    let all = p.pictures(color)
                    if let u = (all.contains(viewing) && has(viewing) ? viewing : all.first(where: has)), let img = UIImage(contentsOfFile: local(u).path) {
                        UIImageWriteToSavedPhotosAlbum(watermark(p, img, store.info[p.code]?.hex ?? [:], color), nil, nil, nil)
                        result = "Đã lưu vào Ảnh (nếu bạn cho phép)"
                    } else { result = "Màu này chưa có ảnh" }
                }
                Button("Tải thêm ảnh các góc") {
                    lightCodes.remove(p.code)
                    result = "Đang tải…"
                    Task {
                        var bad = 0
                        for u in p.colors.flatMap({ p.pictures($0) }) { do { try await saveImage(u) } catch { bad += 1 } }
                        result = bad > 0 ? "Lỗi \(bad) ảnh" : "Đã tải đủ ảnh"
                    }
                }
                Button("Chế độ nhẹ mẫu này") { store.lighten([p.code]); result = "Đã xoá ảnh phụ" }
                if p.manual == true { Button("Xoá mẫu tự thêm", role: .destructive) { store.delete([p.code]); result = "Đã xoá, bấm quay lại" } }
                Button("Chú thích: gõ tay") { edit(false) }
                Button("Chú thích: quét chữ trên áo") { edit(true) }
            } label: { Image(systemName: "ellipsis.circle") }
        }
        .alert("Chú thích", isPresented: $editing) {
            TextField("Ví dụ: xe hơi", text: $note)
            Button("Lưu") { store.setNote(p.code, note) }
            Button("Huỷ", role: .cancel) {}
        }
    }
}

struct Manage: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    let list: [Product]
    @State private var picked = Set<String>()
    @State private var gone: [String] = []
    @State private var confirm = false
    @State private var used = "Đang tính…"
    @State private var importing = false
    var backup: URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("chu-thich-pt2000.json")
        try? JSONEncoder().encode(store.notes).write(to: u)
        return u
    }
    var body: some View {
        NavigationStack {
            List(selection: $picked) {
                Section {
                    Text(used)
                    StatusRow(progress: store.progress)
                    Button("Dọn mẫu web đã gỡ") { Task { gone = await store.removedCodes(); confirm = !gone.isEmpty } }.disabled(store.busy)
                    ShareLink("Sao lưu chú thích", item: backup)
                    Button("Khôi phục chú thích") { importing = true }
                }
                Section("Chọn mẫu để làm nhẹ") {
                    Button("Chọn tất cả đang lọc (\(list.count))") { picked = Set(list.map(\.code)) }
                    ForEach(list) { Text("\($0.code) · \($0.name)").lineLimit(1).tag($0.code) }
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Dọn dẹp")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Đóng") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Xoá ảnh phụ (\(picked.count))") { store.lighten(Array(picked)); dismiss() }.disabled(picked.isEmpty || store.busy)
                }
            }
            .alert("Xoá \(gone.count) mẫu web đã gỡ?", isPresented: $confirm) {
                Button("Xoá", role: .destructive) { store.delete(gone) }
                Button("Giữ lại", role: .cancel) {}
            } message: { Text(gone.prefix(30).joined(separator: ", ")) }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { r in
                guard let u = try? r.get() else { return }
                _ = u.startAccessingSecurityScopedResource()
                defer { u.stopAccessingSecurityScopedResource() }
                if let d = try? Data(contentsOf: u), let n = try? JSONDecoder().decode([String: String].self, from: d) {
                    for (c, t) in n { store.setNote(c, t) }
                }
            }
            .task {
                let fm = FileManager.default
                let files = (try? fm.contentsOfDirectory(at: docs, includingPropertiesForKeys: [.fileSizeKey])) ?? []
                let bytes = files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
                let photos = files.filter { $0.pathExtension.lowercased() == "jpg" }.count
                used = "Dữ liệu app: \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)) · \(store.products.count) mẫu · \(photos) ảnh"
            }
        }
    }
}

// Lọc màu theo nhóm
let families = ["Đen", "Trắng", "Xanh", "Rêu", "Đỏ", "Nâu", "Xám", "Hồng", "Vàng", "Cam", "Tím", "Be", "Kem", "Caro", "Sọc", "Jean", "Họa tiết", "Phối màu", "Khác"]
func family(_ name: String) -> String {
    let words = name.lowercased().precomposedStringWithCanonicalMapping.split { $0 == " " || $0 == "-" || $0 == "_" }.map(String.init)
    let text = " " + words.joined(separator: " ") + " "
    func hit(_ list: [String]) -> Bool { list.contains { text.contains(" \($0) ") } }
    if hit(["caro", "ca rô", "ca ro"]) { return "Caro" }
    if hit(["sọc", "srd"]) || words.contains(where: { $0.hasPrefix("srd") }) { return "Sọc" }
    if hit(["jean", "jeans"]) { return "Jean" }
    if hit(["họa tiết", "hoạ tiết", "hoa", "chấm bi"]) { return "Họa tiết" }
    if hit(["rêu"]) { return "Rêu" }
    if words.first == "phối" { return "Phối màu" }
    for w in words {
        if w == "biển" { return "Xanh" }
        if let f = families.first(where: { $0.lowercased() == w }) { return f }
    }
    return "Khác"
}
func dot(_ hex: String?) -> UIImage {
    let v = UInt32((hex ?? "").dropFirst(), radix: 16) ?? 0xBBBBBB
    let color = UIColor(red: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
    return UIGraphicsImageRenderer(size: CGSize(width: 18, height: 18)).image { c in
        color.setFill()
        UIColor.gray.setStroke()
        c.cgContext.fillEllipse(in: CGRect(x: 1, y: 1, width: 16, height: 16))
        c.cgContext.strokeEllipse(in: CGRect(x: 1, y: 1, width: 16, height: 16))
    }.withRenderingMode(.alwaysOriginal)
}

struct Found {
    var shown: [Product] = []
    var cats: [String] = ["Tất cả"]
    var count: [String: Int] = [:]
    var group: [String: Int] = [:]
    var hex: [String: String] = [:]
}
// Chuẩn bị sẵn dữ liệu để gõ không bị đơ
final class Index {
    struct Entry { let p: Product; let code: String; let colors: [(String, String)]; let cats: [String]; let hay: String; let accented: String }
    var entries: [Entry] = []
    var cats: [String] = []
    var stamp = ""
    func norm(_ t: String) -> String { t.uppercased().filter { $0.isLetter || $0.isNumber } }
    @MainActor func build(_ store: Store) {
        let now = "\(store.version)|\(store.tags.count)"
        if now == stamp { return }
        stamp = now
        entries = store.products.map { p in
            let note = store.notes[p.code] ?? ""
            let desc = (p.descriptionHtml ?? "").replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
            let hay = " " + plain([p.name, desc, note, store.tags[p.code] ?? ""].joined(separator: " ")).joined(separator: " ")
            return Entry(p: p, code: norm(p.code), colors: p.colors.map { ($0, family($0)) }, cats: (p.categories ?? []).map(\.name),
                         hay: hay, accented: " " + (p.name + " " + note).lowercased().precomposedStringWithCanonicalMapping)
        }
        cats = Set(entries.flatMap(\.cats)).sorted()
    }
    func find(_ q: String, _ cat: String, _ picked: Set<String>, _ sort: Int, _ info: [String: Info]) -> Found {
        var a = cat == "Tất cả" ? entries : entries.filter { $0.cats.contains(cat) }
        let k = norm(q)
        if let first = k.first {
            let byCode = a.filter { first.isNumber ? $0.code.contains(k) : $0.code.hasPrefix(k) }
            let done = Set(byCode.map(\.p.code))
            let typed = q.lowercased().precomposedStringWithCanonicalMapping
            let exact = typed.folding(options: .diacriticInsensitive, locale: nil) != typed
            let all = plain(q)
            let skip: Set<String> = ["ao", "hinh", "in", "co", "chiec", "cai", "con"]
            let important = all.filter { !skip.contains($0) }
            let words = exact ? typed.split(separator: " ").map(String.init) : (important.isEmpty ? all : important)
            let needles = words.map { " " + $0 }
            a = byCode + a.filter { x in !done.contains(x.p.code) && !needles.isEmpty && needles.allSatisfy { (exact ? x.accented : x.hay).contains($0) } }
        }
        if sort == 4 { a = a.filter { info[$0.p.code]?.onSale == true } }
        if sort == 5 { a = a.filter { info[$0.p.code]?.canSell == false } }
        var f = Found()
        f.cats = ["Tất cả"] + cats
        for x in a {
            for (c, _) in x.colors {
                f.count[c, default: 0] += 1
                if f.hex[c] == nil { f.hex[c] = info[x.p.code]?.hex?[c] }
            }
            for g in Set(x.colors.map(\.1)) { f.group[g, default: 0] += 1 }
        }
        if !picked.isEmpty { a = a.filter { x in x.colors.contains { picked.contains($0.0) } } }
        if sort == 1 || sort == 2 { a.sort { sort == 1 ? ($0.p.price ?? 0) < ($1.p.price ?? 0) : ($0.p.price ?? 0) > ($1.p.price ?? 0) } }
        if sort == 3 { a.reverse() }
        f.shown = a.map(\.p)
        return f
    }
}

// Bảng màu trượt từ dưới lên, tích chọn nhiều màu
struct ColorMenu: View {
    let found: () -> Found
    @Binding var picked: Set<String>
    @Binding var title: String
    @State private var open = false
    var body: some View {
        Button { open = true } label: { Label(title, systemImage: "paintpalette").lineLimit(1) }
            .sheet(isPresented: $open) {
                ColorSheet(found: found(), chosen: picked) { colors in
                    picked = colors
                    title = colors.isEmpty ? "Màu" : (colors.count == 1 ? colors.first! : "\(colors.count) màu")
                    open = false
                }
                .presentationDetents([.medium, .large])
            }
    }
}

struct ColorSheet: View {
    let found: Found
    @State var chosen: Set<String>
    let done: (Set<String>) -> Void
    func box(_ on: Bool) -> some View {
        Image(systemName: on ? "checkmark.square.fill" : "square").font(.title3).foregroundStyle(.blue)
    }
    var body: some View {
        let groups = Dictionary(grouping: found.count.keys, by: family)
        List {
            Button("Bỏ chọn tất cả") { chosen = [] }.disabled(chosen.isEmpty)
            ForEach(families.filter { groups[$0] != nil }, id: \.self) { f in
                let names = (groups[f] ?? []).sorted()
                let all = chosen.isSuperset(of: names)
                DisclosureGroup {
                    ForEach(names, id: \.self) { n in
                        Button { if chosen.remove(n) == nil { chosen.insert(n) } } label: {
                            HStack {
                                box(chosen.contains(n))
                                Image(uiImage: dot(found.hex[n]))
                                Text(n).foregroundStyle(.primary)
                                Spacer()
                                Text("\(found.count[n] ?? 0) mã").foregroundStyle(.secondary)
                            }
                        }.buttonStyle(.borderless)
                    }
                } label: {
                    HStack {
                        Button { if all { chosen.subtract(names) } else { chosen.formUnion(names) } } label: { box(all) }
                            .buttonStyle(.borderless)
                        Text(f)
                        Spacer()
                        Text("\(found.group[f] ?? 0) mã").foregroundStyle(.secondary)
                    }
                }
            }
        }
        .listStyle(.plain)
        .safeAreaInset(edge: .bottom) {
            Button { done(chosen) } label: {
                Text(chosen.isEmpty ? "Xem tất cả màu" : "Xem \(chosen.count) màu đã chọn").frame(maxWidth: .infinity)
            }.buttonStyle(.borderedProminent).padding()
        }
    }
}

// Một ô trong danh sách hoặc lưới; nhấn giữ để xem to
struct Cell: View {
    let p: Product
    let picked: Set<String>
    let cols: Int   // 0 = danh sách
    var color: String { p.colors.first { picked.contains($0) } ?? "" }
    var url: String? { color.isEmpty ? p.cover : (p.pictures(color).first(where: has) ?? p.cover) }
    @State var page = ""
    var shownColor: String { cols == 1 && !page.isEmpty ? page : color }
    var shownURL: String? { cols == 1 && !page.isEmpty ? p.pictures(page).first : url }
    // Một ảnh một hàng: vuốt ngang đổi màu, chạm để xem chi tiết
    var pager: some View {
        VStack(spacing: 4) {
            TabView(selection: $page) {
                ForEach(p.colors, id: \.self) { c in
                    NavigationLink { Detail(first: p, start: c) } label: { Pic(url: p.pictures(c).first) }
                        .buttonStyle(.plain).tag(c)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .frame(height: 440)
            Text(p.code).font(.subheadline.bold())
            Text("\(page) · màu \((p.colors.firstIndex(of: page) ?? 0) + 1)/\(p.colors.count)").font(.caption)
            Text(money(p.price)).font(.caption).foregroundStyle(.secondary)
            Badge(code: p.code)
        }
        .onAppear { if page.isEmpty { page = color.isEmpty ? (p.colors.first ?? "") : color } }
        .onChange(of: color) { c in page = c.isEmpty ? (p.colors.first ?? "") : c }
    }
    var link: some View {
        NavigationLink { Detail(first: p, start: color) } label: {
            if cols == 0 {
                HStack {
                    Thumb(url: url).frame(width: 64, height: 80)
                    VStack(alignment: .leading) {
                        Text(p.code).font(.headline)
                        Text(p.name).font(.caption).lineLimit(2)
                        Text(money(p.price)).font(.subheadline)
                        Badge(code: p.code)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }.contentShape(Rectangle())
            } else {
                VStack(spacing: 4) {
                    Thumb(url: url).frame(height: cols == 2 ? 220 : 140)
                    Text(p.code).font(.subheadline.bold()).foregroundStyle(.primary)
                    Text(money(p.price)).font(.caption).foregroundStyle(.secondary)
                    Badge(code: p.code)
                }.frame(maxWidth: .infinity)
            }
        }
    }
    var body: some View {
        Group {
            if cols == 1 { pager } else { link }
        }
        .contextMenu {
            Button("Sao chép liên kết") { UIPasteboard.general.string = "https://pt2000.com.vn/san-pham/\(p.code).html" }
        } preview: {
            VStack(spacing: 8) {
                Pic(url: shownURL).frame(width: 340, height: 480)
                Text("\(p.code) · \(money(p.price))").font(.headline)
                if !shownColor.isEmpty { Text(shownColor).font(.subheadline) }
            }.padding()
        }
    }
}
