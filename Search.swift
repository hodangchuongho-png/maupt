import SwiftUI
import PhotosUI
import Vision

let printFile = docs.appendingPathComponent("prints.bin")

func featurePrint(_ img: CGImage) -> VNFeaturePrintObservation? {
    let r = VNGenerateImageFeaturePrintRequest()
    try? VNImageRequestHandler(cgImage: img).perform([r])
    return r.results?.first as? VNFeaturePrintObservation
}

// Cắt theo tỉ lệ 0...1, gốc ở góc trên trái
func part(_ img: CGImage, _ r: CGRect) -> CGImage? {
    let w = CGFloat(img.width), h = CGFloat(img.height)
    let box = CGRect(x: r.minX * w, y: r.minY * h, width: r.width * w, height: r.height * h)
    return img.cropping(to: box.intersection(CGRect(x: 0, y: 0, width: w, height: h)))
}

// Tự tìm vùng thân áo: dưới khuôn mặt, và phần giữa hình
func regions(_ img: CGImage) -> [CGImage] {
    var a = [img]
    if let c = part(img, CGRect(x: 0.15, y: 0.2, width: 0.7, height: 0.6)) { a.append(c) }
    let r = VNDetectFaceRectanglesRequest()
    try? VNImageRequestHandler(cgImage: img).perform([r])
    if let f = r.results?.first?.boundingBox {
        let chin = 1 - f.minY
        // Thân trên (áo) và phần dưới (quần, váy)
        for box in [CGRect(x: f.midX - f.width * 1.8, y: chin + f.height * 0.2, width: f.width * 3.6, height: f.height * 3.5),
                    CGRect(x: f.midX - f.width * 2.5, y: chin + f.height * 3, width: f.width * 5, height: f.height * 7)] {
            if let c = part(img, box) { a.append(c) }
        }
    } else if let c = part(img, CGRect(x: 0.1, y: 0.45, width: 0.8, height: 0.55)) { a.append(c) }
    return a
}

func search(_ input: [CGImage], _ products: [Product], _ report: @escaping (String) -> Void) -> [String] {
    var cache: [String: VNFeaturePrintObservation] = [:]
    if let d = try? Data(contentsOf: printFile),
       let x = try? NSKeyedUnarchiver.unarchivedObject(ofClasses: [NSDictionary.self, NSString.self, VNFeaturePrintObservation.self], from: d) as? [String: VNFeaturePrintObservation] { cache = x }
    func save() {
        try? NSKeyedArchiver.archivedData(withRootObject: cache as NSDictionary, requiringSecureCoding: true).write(to: printFile)
    }
    let queries = input.compactMap { featurePrint($0) }
    var scores = queries.map { _ in [String: Float]() }
    var same: [String: Float] = [:]
    var added = 0
    func stored(_ key: String, _ url: String, _ crop: Bool) -> VNFeaturePrintObservation? {
        if let fp = cache[key] { return fp }
        guard var img = UIImage(contentsOfFile: local(url).path)?.cgImage else { return nil }
        if crop, let mid = part(img, CGRect(x: 0.12, y: 0.15, width: 0.76, height: 0.7)) { img = mid }
        guard let fp = featurePrint(img) else { return nil }
        cache[key] = fp
        added += 1
        if added % 500 == 0 { save() }
        return fp
    }
    for (n, p) in products.enumerated() {
        for color in p.colors {
            // So với MỌI ảnh đã tải, kể cả ảnh người mẫu
            for (k, url) in p.pictures(color).enumerated() {
                autoreleasepool {
                    var prints: [VNFeaturePrintObservation] = []
                    if let full = stored("full|" + url, url, false) {
                        prints.append(full)
                        var d: Float = 0
                        if let q = queries.first, (try? q.computeDistance(&d, to: full)) != nil {
                            same[p.code] = min(d, same[p.code] ?? d)
                        }
                    }
                    if k == 0, let mid = stored(url, url, true) { prints.append(mid) }
                    for fp in prints {
                        for (i, q) in queries.enumerated() {
                            var d: Float = 0
                            if (try? q.computeDistance(&d, to: fp)) != nil { scores[i][p.code] = min(d, scores[i][p.code] ?? d) }
                        }
                    }
                }
            }
        }
        if n % 20 == 0 { report("Đang so hình: \(n)/\(products.count) mẫu (lần đầu lâu hơn)") }
    }
    if added > 0 { save() }
    // Ảnh trùng lên đầu, sau đó lấy luân phiên kết quả từng vùng (áo, quần...)
    var out = same.filter { $0.value < 0.2 }.sorted { $0.value < $1.value }.map(\.key)
    var seen = Set(out)
    let ranked = scores.map { $0.sorted { $0.value < $1.value }.prefix(30).map(\.key) }
    for r in 0..<30 {
        for list in ranked where r < list.count && out.count < 30 {
            if seen.insert(list[r]).inserted { out.append(list[r]) }
        }
    }
    return out
}

struct PhotoSearch: View {
    @EnvironmentObject var store: Store
    @State private var item: PhotosPickerItem?
    @State private var photo: UIImage?
    @State private var crop: CGRect?
    @State private var cropping = false
    @State private var found: [String] = []
    @State private var status = ""
    @State private var busy = false

    func run() {
        guard !busy, let img = photo?.cgImage else { return }
        busy = true
        found = []
        let products = store.products
        let box = crop
        Task.detached(priority: .userInitiated) {
            let input = box.flatMap { part(img, $0) }.map { [$0] } ?? regions(img)
            let codes = search(input, products) { t in Task { @MainActor in if busy { status = t } } }
            await MainActor.run {
                found = codes
                busy = false
                status = codes.isEmpty ? "Không tìm được, hãy tải ảnh mẫu trước" : "\(codes.count) mẫu gần giống nhất"
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                PhotosPicker("Chọn hình khách gửi", selection: $item, matching: .images)
                    .buttonStyle(.borderedProminent).disabled(busy)
                if let photo {
                    Image(uiImage: photo).resizable().scaledToFit()
                        .overlay(GeometryReader { g in
                            ZStack(alignment: .topLeading) {
                                if cropping {
                                    Color.black.opacity(0.01).gesture(DragGesture(minimumDistance: 5).onChanged { v in
                                        let a = v.startLocation, b = v.location
                                        crop = CGRect(x: min(a.x, b.x) / g.size.width, y: min(a.y, b.y) / g.size.height,
                                                      width: abs(a.x - b.x) / g.size.width, height: abs(a.y - b.y) / g.size.height)
                                    })
                                }
                                if let c = crop {
                                    Rectangle().stroke(.yellow, lineWidth: 3)
                                        .frame(width: c.width * g.size.width, height: c.height * g.size.height)
                                        .offset(x: c.minX * g.size.width, y: c.minY * g.size.height)
                                        .allowsHitTesting(false)
                                }
                            }
                        })
                        .frame(maxHeight: cropping ? 420 : 200)
                    Button(cropping ? "Tìm theo vùng đã khoanh" : "Cắt ảnh (nếu chưa ra đúng)") {
                        if cropping { cropping = false; run() } else { cropping = true; crop = nil }
                    }.disabled(busy)
                    if cropping { Text("Kéo ngón tay khoanh quanh áo").font(.caption) }
                }
                Text(status).font(.footnote)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 105))], spacing: 14) {
                    ForEach(found.compactMap { c in store.products.first { $0.code == c } }) { p in
                        NavigationLink { Detail(first: p) } label: {
                            VStack {
                                Thumb(url: p.cover).frame(height: 140)
                                Text(p.code).font(.subheadline.bold())
                                Text(money(p.price)).font(.caption)
                            }
                        }.buttonStyle(.plain)
                    }
                }
            }.padding()
        }
        .navigationTitle("Tìm bằng hình")
        .onChange(of: item) { new in
            Task {
                guard let d = try? await new?.loadTransferable(type: Data.self), let img = UIImage(data: d) else { return }
                let k = min(1, 1200 / max(img.size.width, img.size.height))
                let size = CGSize(width: img.size.width * k, height: img.size.height * k)
                let f = UIGraphicsImageRendererFormat()
                f.scale = 1
                photo = UIGraphicsImageRenderer(size: size, format: f).image { _ in img.draw(in: CGRect(origin: .zero, size: size)) }
                crop = nil
                cropping = false
                run()
            }
        }
    }
}

// Tìm theo chữ: bỏ dấu, không cần đúng thứ tự từ
func plain(_ t: String) -> [String] {
    t.lowercased().replacingOccurrences(of: "đ", with: "d")
        .folding(options: .diacriticInsensitive, locale: nil)
        .split { !$0.isLetter && !$0.isNumber }.map(String.init)
}
let textCache = NSCache<NSString, NSString>()
func matches(_ p: Product, _ q: String, _ tags: String, _ note: String) -> Bool {
    // Gõ có dấu thì tìm đúng dấu trong tên và chú thích
    let typed = q.lowercased().precomposedStringWithCanonicalMapping
    if typed.folding(options: .diacriticInsensitive, locale: nil) != typed {
        let hay = " " + (p.name + " " + note).lowercased().precomposedStringWithCanonicalMapping
        return typed.split(separator: " ").allSatisfy { hay.contains(" " + $0) }
    }
    let key = p.code as NSString
    let base: String
    if let c = textCache.object(forKey: key) { base = c as String } else {
        let desc = (p.descriptionHtml ?? "").replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        base = plain(p.name + " " + desc).joined(separator: " ")
        textCache.setObject(base as NSString, forKey: key)
    }
    let hay = " " + base + " " + plain(tags).joined(separator: " ")
    let skip: Set<String> = ["ao", "hinh", "in", "co", "chiec", "cai", "con"]
    let all = plain(q)
    let words = all.filter { !skip.contains($0) }
    return (words.isEmpty ? all : words).allSatisfy { hay.contains(" " + $0) }
}

let viWords = ["car": "xe hơi ô tô", "automobile": "xe hơi ô tô", "bicycle": "xe đạp", "motorcycle": "xe máy",
    "airplane": "máy bay", "boat": "thuyền", "ship": "tàu", "bird": "chim", "horse": "ngựa", "dog": "chó",
    "cat": "mèo", "bear": "gấu", "fish": "cá", "butterfly": "bướm", "flower": "hoa bông", "tree": "cây",
    "fruit": "trái cây", "citrus": "cam chanh", "lemon": "chanh", "sun": "mặt trời", "mountain": "núi",
    "people": "người", "ball": "bóng"]

// iPhone tự nhận vật thể và đọc chữ trong ảnh
func recognize(_ urls: [String]) -> String {
    var found = Set<String>()
    for url in urls {
        autoreleasepool {
            guard let img = UIImage(contentsOfFile: local(url).path)?.cgImage else { return }
            let text = VNRecognizeTextRequest()
            text.recognitionLevel = .accurate
            try? VNImageRequestHandler(cgImage: img).perform([text])
            for t in text.results ?? [] { if let s = t.topCandidates(1).first?.string { found.insert(s) } }
            // Xem cả ảnh và riêng vùng ngực, nơi thường có hình in
            let chest = part(img, CGRect(x: 0.3, y: 0.28, width: 0.4, height: 0.35))
            for piece in [img, chest].compactMap({ $0 }) {
                let c = VNClassifyImageRequest()
                try? VNImageRequestHandler(cgImage: piece).perform([c])
                for o in c.results ?? [] where o.confidence > 0.15 {
                    for w in o.identifier.split(separator: "_") { if let v = viWords[String(w)] { found.insert(v) } }
                }
            }
        }
    }
    return found.joined(separator: " ")
}

extension Store {
    func scan() async {
        busy = true
        UIApplication.shared.isIdleTimerDisabled = true
        var all = tags
        let todo = products.filter { all[$0.code] == nil }
        for (n, p) in todo.enumerated() {
            let urls = p.colors.first.map { Array(p.pictures($0).prefix(4)) } ?? []
            // Chưa có ảnh trong máy thì để lần sau
            if urls.contains(where: { FileManager.default.fileExists(atPath: local($0).path) }) {
                all[p.code] = await Task.detached { recognize(urls) }.value
            }
            if n % 10 == 0 { progress.text = "AI đang xem hình: \(n)/\(todo.count)" }
            if n % 100 == 99 { tags = all; UserDefaults.standard.set(all, forKey: "tags") }
        }
        tags = all
        UserDefaults.standard.set(all, forKey: "tags")
        progress.text = ""
        UIApplication.shared.isIdleTimerDisabled = false
        busy = false
    }
}

func readText(_ urls: [String]) -> String {
    var found: [String] = []
    for url in urls.prefix(4) {
        guard let img = UIImage(contentsOfFile: local(url).path)?.cgImage else { continue }
        let r = VNRecognizeTextRequest()
        r.recognitionLevel = .accurate
        try? VNImageRequestHandler(cgImage: img).perform([r])
        for o in r.results ?? [] { if let s = o.topCandidates(1).first?.string, !found.contains(s) { found.append(s) } }
    }
    return found.joined(separator: " ")
}
