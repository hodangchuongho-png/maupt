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
    if let f = r.results?.first?.boundingBox,
       let c = part(img, CGRect(x: f.midX - f.width * 1.8, y: 1 - f.minY + f.height * 0.2,
                                width: f.width * 3.6, height: f.height * 3.5)) { a.append(c) }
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
    var scores: [String: Float] = [:]
    var added = 0
    for (n, p) in products.enumerated() {
        for color in p.colors {
            guard let url = p.pictures(color).first else { continue }
            autoreleasepool {
                if cache[url] == nil,
                   let img = UIImage(contentsOfFile: local(url).path)?.cgImage,
                   let mid = part(img, CGRect(x: 0.12, y: 0.15, width: 0.76, height: 0.7)),
                   let fp = featurePrint(mid) {
                    cache[url] = fp
                    added += 1
                    if added % 500 == 0 { save() }
                }
                guard let fp = cache[url] else { return }
                for q in queries {
                    var d: Float = 0
                    if (try? q.computeDistance(&d, to: fp)) != nil { scores[p.code] = min(d, scores[p.code] ?? .greatestFiniteMagnitude) }
                }
            }
        }
        if n % 20 == 0 { report("Đang so hình: \(n)/\(products.count) mẫu (lần đầu lâu hơn)") }
    }
    if added > 0 { save() }
    return scores.sorted { $0.value < $1.value }.prefix(20).map(\.key)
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
