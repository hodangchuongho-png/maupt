import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

extension Store {
    func saveShop() {
        UserDefaults.standard.set(shop, forKey: "shop")
        save()
    }
    // Mỗi dòng: mã rồi đến giá. Giá dưới 10.000 được hiểu là tính theo nghìn
    func importSale(_ text: String) -> String {
        let codes = Dictionary(db.keys.map { ($0.uppercased(), $0) }, uniquingKeysWith: { a, _ in a })
        var n = 0
        var missing: [String] = []
        for line in text.split(whereSeparator: \.isNewline).map(String.init) {
            guard let c = line.range(of: "[A-Za-z]+(-[A-Za-z0-9]+)+", options: .regularExpression),
                  let r = line.range(of: "\\d{1,3}([.,]\\d{3})+|\\d+", options: .regularExpression, range: c.upperBound..<line.endIndex),
                  var price = Double(line[r].filter(\.isNumber)), price > 0 else { continue }
            if price < 10000 { price *= 1000 }
            let code = line[c].uppercased()
            if let real = codes[code] { shop[real] = price; n += 1 } else { shop[code] = price; missing.append(code) }
        }
        saveShop()
        return "Đã đổi giá \(n) mã." + (missing.isEmpty ? "" : " Chưa có trong máy \(missing.count) mã: " + missing.joined(separator: ", "))
    }
    func addManual(code: String, name: String, price: Double, color: String, sizes: String, cat: String, photos: [UIImage]) {
        let old = db[code]?.manual == true ? db[code] : nil
        let cc = "C\(old?.colors.count ?? 0)-\(Int(Date().timeIntervalSince1970))"
        var media = (old?.media ?? []).map { ["url": $0.url, "fileName": $0.fileName ?? "", "altText": $0.altText ?? "", "position": $0.position ?? 0] as [String: Any] }
        for (i, img) in photos.enumerated() {
            let file = "MT_\(code)-\(cc)-\(i).jpg"
            let url = "manual/images/" + file
            let k = min(1, 1600 / max(img.size.width, img.size.height))
            let size = CGSize(width: img.size.width * k, height: img.size.height * k)
            let f = UIGraphicsImageRendererFormat()
            f.scale = 1
            let small = UIGraphicsImageRenderer(size: size, format: f).image { _ in img.draw(in: CGRect(origin: .zero, size: size)) }
            try? small.jpegData(compressionQuality: 0.85)?.write(to: local(url))
            media.append(["url": url, "fileName": file, "altText": "\(name) – \(color)", "position": i])
        }
        var variants = (old?.variants ?? []).map { ["colorCode": $0.colorCode, "colorName": $0.colorName, "sizeName": $0.sizeName] }
        for s in sizes.split(separator: ",") {
            variants.append(["colorCode": cc, "colorName": color, "sizeName": s.trimmingCharacters(in: .whitespaces)])
        }
        let dict: [String: Any] = ["code": code, "name": name, "price": price, "manual": true, "variants": variants, "media": media,
                                   "categories": cat.isEmpty ? [] : [["name": cat]]]
        guard let d = try? JSONSerialization.data(withJSONObject: dict), let p = try? JSONDecoder().decode(Product.self, from: d) else { return }
        db[code] = p
        if old == nil { order.insert(code, at: 0) }
        save()
    }
    // Sao lưu giá sale, mẫu tự thêm kèm ảnh
    func shopBackup() -> URL {
        let mine = db.values.filter { $0.manual == true }
        var files: [String: Data] = [:]
        for p in mine { for m in p.media { files[m.url] = try? Data(contentsOf: local(m.url)) } }
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("cua-hang-pt2000.json")
        try? JSONEncoder().encode(ShopBackup(shop: shop, products: mine, files: files)).write(to: u)
        return u
    }
    func restore(_ data: Data) -> String {
        guard let b = try? JSONDecoder().decode(ShopBackup.self, from: data) else { return "File sao lưu không đúng" }
        for (url, d) in b.files { try? d.write(to: local(url)) }
        for p in b.products { if db[p.code] == nil { order.insert(p.code, at: 0) }; db[p.code] = p }
        shop.merge(b.shop) { _, new in new }
        saveShop()
        return "Đã khôi phục \(b.products.count) mẫu tự thêm, \(b.shop.count) giá sale"
    }
}
struct ShopBackup: Codable { let shop: [String: Double]; let products: [Product]; let files: [String: Data] }

struct Camera: UIViewControllerRepresentable {
    let done: (UIImage) -> Void
    final class Box: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        var done: ((UIImage) -> Void)?
        func imagePickerController(_ p: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let i = info[.originalImage] as? UIImage { done?(i) }
            p.dismiss(animated: true)
        }
    }
    func makeCoordinator() -> Box { Box() }
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let p = UIImagePickerController()
        p.sourceType = .camera
        context.coordinator.done = done
        p.delegate = context.coordinator
        return p
    }
    func updateUIViewController(_ p: UIImagePickerController, context: Context) {}
}

// Chọn file: iOS chép file vào app trước nên app tự cài cũng đọc được
struct DocPicker: UIViewControllerRepresentable {
    let done: (URL) -> Void
    final class Box: NSObject, UIDocumentPickerDelegate {
        var done: ((URL) -> Void)?
        func documentPicker(_ c: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let u = urls.first { done?(u) }
        }
    }
    func makeCoordinator() -> Box { Box() }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let c = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        context.coordinator.done = done
        c.delegate = context.coordinator
        return c
    }
    func updateUIViewController(_ c: UIDocumentPickerViewController, context: Context) {}
}

struct ShopView: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var result = ""
    @State private var importing = false
    @State private var restoring = false
    @State private var pasted = ""
    @State private var backup: URL?

    func read(_ u: URL) {
        guard let d = try? Data(contentsOf: u) else { result = "Không mở được file"; return }
        if restoring { result = store.restore(d) }
        else if let t = String(data: d, encoding: .utf8) ?? String(data: d, encoding: .utf16) ?? String(data: d, encoding: .isoLatin1) { result = store.importSale(t) }
    }
    var body: some View {
        NavigationStack {
            Form {
                if !result.isEmpty { Text(result).textSelection(.enabled) }
                Section("Giá sale tại cửa hàng (đang có \(store.shop.count) mã)") {
                    Button("Nhập file CSV") { restoring = false; importing = true }
                    TextField("Hoặc dán 2 cột mã, giá vào đây", text: $pasted, axis: .vertical).lineLimit(2...6)
                    Button("Áp dụng phần đã dán") { result = store.importSale(pasted); pasted = "" }.disabled(pasted.isEmpty)
                    Button("Xoá hết giá sale", role: .destructive) { store.shop = [:]; store.saveShop(); result = "Đã xoá giá sale" }
                }
                Section("Mẫu không có trên web") {
                    NavigationLink("Thêm mẫu, thêm màu") { AddProduct() }
                }
                Section("Sao lưu") {
                    Button("Tạo file sao lưu") { backup = store.shopBackup() }
                    if let backup { ShareLink("Lưu hoặc gửi file", item: backup) }
                    Button("Khôi phục từ file") { restoring = true; importing = true }
                }
            }
            .navigationTitle("Cửa hàng")
            .toolbar { Button("Đóng") { dismiss() } }
            .sheet(isPresented: $importing) { DocPicker { read($0) } }
        }
    }
}

struct AddProduct: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @State var code = ""
    @State private var name = ""
    @State var price = ""
    @State private var color = ""
    @State private var sizes = "S, M, L"
    @State private var cat = ""
    @State private var photos: [UIImage] = []
    @State private var items: [PhotosPickerItem] = []
    @State private var camera = false

    var onWeb: Bool {
        guard let p = store.db[code.uppercased()] else { return false }
        return p.manual != true
    }
    var body: some View {
        Form {
            TextField("Mã (bắt buộc)", text: $code).textInputAutocapitalization(.characters).autocorrectionDisabled()
            TextField("Tên", text: $name)
            TextField("Giá, ví dụ 320 hoặc 320000", text: $price).keyboardType(.numberPad)
            TextField("Màu (bắt buộc)", text: $color)
            TextField("Size, cách nhau dấu phẩy", text: $sizes)
            Picker("Loại", selection: $cat) {
                Text("Không chọn").tag("")
                ForEach(Set(store.products.flatMap { ($0.categories ?? []).map(\.name) }).sorted(), id: \.self) { Text($0).tag($0) }
            }
            Button("Chụp ảnh") { camera = true }
            PhotosPicker("Chọn ảnh từ thư viện", selection: $items, matching: .images)
            Text("\(photos.count) ảnh đã chọn")
            Button("Lưu mẫu") {
                let c = code.uppercased().trimmingCharacters(in: .whitespaces)
                var v = Double(price.filter(\.isNumber)) ?? 0
                if v < 10000 { v *= 1000 }
                store.addManual(code: c, name: name.isEmpty ? c : name, price: v, color: color, sizes: sizes, cat: cat, photos: photos)
                dismiss()
            }.disabled(code.isEmpty || color.isEmpty || photos.isEmpty || onWeb)
            if onWeb { Text("Mã này đã có từ web").foregroundStyle(.red) }
        }
        .navigationTitle("Thêm mẫu")
        .fullScreenCover(isPresented: $camera) { Camera { photos.append($0) }.ignoresSafeArea() }
        .onChange(of: items) { new in
            Task {
                for i in new { if let d = try? await i.loadTransferable(type: Data.self), let img = UIImage(data: d) { photos.append(img) } }
            }
        }
    }
}

struct AddPhotoLink: View {
    let p: Product
    var body: some View {
        NavigationLink("Chụp thêm ảnh cho mã này") { AddProduct(code: p.code, price: String(Int(p.price ?? 0))) }
            .buttonStyle(.borderedProminent)
    }
}
