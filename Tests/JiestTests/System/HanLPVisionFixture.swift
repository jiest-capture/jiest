import CoreGraphics
import CoreText
import Foundation
import ImageIO
import XCTest
@testable import Jiest

struct HanLPVisionSample: Decodable {
    struct Entity: Decodable {
        let kind: String
        let start: Int
        let end: Int
    }

    let id: String
    let scenario: String
    let text: String
    let entities: [Entity]
    var subtype: String?

    static func stratified(from corpus: URL, addressOnly: Bool = false) throws -> [Self] {
        let decoder = JSONDecoder()
        let records = try Data(contentsOf: corpus).split(separator: 10).map { try decoder.decode(Self.self, from: $0) }
        let scenarios = ["person", "organization", "address", "ecommerce", "courier", "chat",
                         "bank", "form", "terminal", "mixed", "ocr", "negative"]
        var selection: [Self] = []
        for (index, scenario) in scenarios.enumerated() {
            let pool = records.filter { $0.scenario == scenario }.sorted { $0.id < $1.id }
            func sample(_ rows: [Self], count: Int) throws -> [Self] {
                guard rows.count >= count else { throw FixtureError.missingScenario(scenario) }
                if !addressOnly {
                    return (0..<count).map { rows[(2 * $0 + 1) * rows.count / (2 * count)] }
                }
                var buckets = Dictionary(grouping: rows, by: { $0.subtype ?? "" })
                let kinds = buckets.keys.sorted()
                // Rotate subtypes across scenarios, then take further rows without replacement.
                var chosen: [Self] = []
                var cursor = index * count
                while chosen.count < count {
                    let key = kinds[cursor % kinds.count]
                    if let size = buckets[key]?.count, size > 0 {
                        chosen.append(buckets[key, default: []].remove(at: size / 2))
                    }
                    cursor += 1
                }
                return chosen
            }
            if addressOnly && scenario != "negative" {
                selection += try sample(pool.filter { !$0.entities.isEmpty }, count: 8)
                selection += try sample(pool.filter { $0.entities.isEmpty }, count: 2)
            } else {
                selection += try sample(pool.filter { $0.entities.isEmpty == (scenario == "negative") }, count: 10)
            }
        }
        XCTAssertEqual(Set(selection.map(\.id)).count, 120)
        if addressOnly {
            XCTAssertEqual(Set(selection.map(\.text)).count, 120)
            XCTAssertEqual(selection.filter { $0.entities.isEmpty }.count, 32)
            XCTAssertTrue(selection.flatMap(\.entities).allSatisfy { $0.kind == "address" })
        }
        return selection
    }

    enum FixtureError: Error {
        case missingScenario(String)
        case invalidLayout
        case invalidPNG
    }
}

/// The ground truth comes from the typesetter, independently of Vision's boxes and OCR output.
struct HanLPVisionFixture {
    struct Glyph {
        let rect: CGRect
        let entity: Int?
    }

    let image: CGImage
    let glyphs: [Glyph]
    let dark: Bool

    init(sample: HanLPVisionSample, index: Int) throws {
        let directory = sample.scenario == "directory"
        let width = directory ? 1840 : 1200, height = 650
        let context = ToolsTestFixtures.makeContext(width: width, height: height)
        let chat = sample.scenario == "chat"
        let terminal = sample.scenario == "terminal"
        let dark = terminal || index % 5 == 3
        let foreground = dark ? 0xf2f4f7 : 0x202632
        let secondary = dark ? 0xb0bbc9 : 0x616d80
        let panel = dark ? 0x232934 : 0xffffff
        let title: String
        let action: String
        let accent: Int
        switch sample.scenario {
        case "person": (title, action, accent) = ("联系人详情", "发送消息", 0x2771db)
        case "organization": (title, action, accent) = ("客户管理", "编辑资料", 0x6656c7)
        case "address": (title, action, accent) = ("地址管理", "编辑地址", 0x137b71)
        case "ecommerce": (title, action, accent) = ("订单详情", "查看物流", 0xd94c13)
        case "courier": (title, action, accent) = ("包裹追踪", "物流详情", 0x1c74c8)
        case "chat": (title, action, accent) = ("项目群聊", "发送", 0x13884c)
        case "bank": (title, action, accent) = ("账户明细", "电子回单", 0xb93248)
        case "form": (title, action, accent) = ("申请表单", "提交", 0x315dd3)
        case "terminal": (title, action, accent) = ("终端    —    worker.log", "zsh", 0x346c5d)
        case "mixed": (title, action, accent) = ("工作台    /    Inbox", "Reply", 0x3657ab)
        case "ocr": (title, action, accent) = ("扫描件预览", "保存", 0x2f7282)
        default: (title, action, accent) = ("通知中心", "全部已读", 0x1c74c8)
        }

        func color(_ rgb: Int) -> CGColor {
            CGColor(red: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                    blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }
        func box(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ radius: CGFloat, _ rgb: Int) {
            let rect = ToolsTestFixtures.cgRect(CGRect(x: x, y: y, width: w, height: h), height: height)
            context.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
            context.setFillColor(color(rgb))
            context.fillPath()
        }
        func attributed(_ text: String, _ size: CGFloat, _ rgb: Int, font: String = "PingFangSC-Regular") -> NSAttributedString {
            NSAttributedString(string: text, attributes: [
                kCTFontAttributeName as NSAttributedString.Key: CTFontCreateWithName(font as CFString, size, nil),
                kCTForegroundColorAttributeName as NSAttributedString.Key: color(rgb),
                kCTLigatureAttributeName as NSAttributedString.Key: 0
            ])
        }
        func label(_ text: String, _ x: Int, _ y: Int, _ size: CGFloat, _ rgb: Int) {
            context.textPosition = CGPoint(x: x, y: height - y)
            CTLineDraw(CTLineCreateWithAttributedString(attributed(text, size, rgb)), context)
        }

        context.textMatrix = .identity
        box(0, 0, width, height, 0, dark ? 0x171b22 : 0xf0f3f7)
        box(0, 0, width, 86, 0, panel)
        for (i, rgb) in [0xff6157, 0xffbc2e, 0x2ac840].enumerated() {
            box(30 + i * 32, 33, 20, 20, 10, rgb)
        }
        label(title, 155, 53, 30, foreground)
        label("10:\(String(format: "%02d", index % 60))", 1080, 51, 23, secondary)
        if chat {
            box(52, 164, 68, 68, 19, 0x578eb9)
            label("群", 70, 209, 31, 0xffffff)
            box(142, 164, 1008, 251, 19, dark ? 0x254339 : 0xb5ed9a)
            box(0, 504, width, 146, 0, panel)
            label("输入消息…", 54, 587, 25, secondary)
        } else if terminal {
            label("$ tail -n 20 worker.log", 68, 157, 27, 0x78d6a8)
            label("›", 68, 530, 34, 0x78d6a8)
            box(94, 504, 16, 32, 1, 0xb9c6d0)
        } else {
            box(48, 125, 1104, 346, 20, panel)
            box(80, 158, 8, 29, 4, accent)
            label("详细信息", 105, 184, 26, secondary)
            box(80, 204, 1040, 2, 0, dark ? 0x3a4352 : 0xe4e8ee)
            label("更新于今天", 74, 582, 22, secondary)
        }
        box(950, 534, 192, 70, 16, accent)
        label(action, 1046 - action.count * 13, 578, 26, 0xffffff)

        let x: CGFloat = directory ? 610 : (chat ? 169 : 85)
        if directory {
            label("企业登记", 154, 52, 27, foreground)
            label("经营状态    正常", 84, 260, 25, secondary)
            label("地址：", 524, 260, 25, secondary)
            label("查看周边", 1640, 260, 23, secondary)
            label("信用档案    已核验", 84, 314, 25, secondary)
        }
        let fontSize = CGFloat([25, 29, 33][index % 3])
        let body = attributed(sample.text, fontSize, foreground, font: terminal ? "Menlo-Regular" : "PingFangSC-Regular")
        let typesetter = CTTypesetterCreateWithAttributedString(body)
        var offset = 0
        var scalarOffset = 0
        var baseline: CGFloat = chat || terminal ? 216 : 260
        var glyphs: [Glyph] = []
        while offset < body.length {
            let length = CTTypesetterSuggestLineBreak(typesetter, offset, Double((directory ? 1610 : 1120) - x))
            let range = NSRange(location: offset, length: length)
            guard length > 0, let indices = Range(range, in: sample.text), baseline + 16 < (chat ? 414 : 470) else {
                throw HanLPVisionSample.FixtureError.invalidLayout
            }
            let line = CTTypesetterCreateLine(typesetter, CFRange(location: offset, length: length))
            context.textPosition = CGPoint(x: x, y: CGFloat(height) - baseline)
            CTLineDraw(line, context)
            for character in sample.text[indices] {
                let start = x + CTLineGetOffsetForStringIndex(line, offset, nil)
                offset += character.utf16.count
                let end = x + CTLineGetOffsetForStringIndex(line, offset, nil)
                if !character.isWhitespace {
                    let entity = sample.entities.firstIndex { $0.start <= scalarOffset && scalarOffset < $0.end }
                    let rect = CGRect(x: start.rounded(), y: baseline - fontSize - 3,
                                      width: end.rounded() - start.rounded(), height: fontSize + 15)
                    guard rect.width > 0, rect.maxX <= CGFloat(width) else { throw HanLPVisionSample.FixtureError.invalidLayout }
                    glyphs.append(Glyph(rect: rect, entity: entity))
                }
                scalarOffset += character.unicodeScalars.count
            }
            baseline += 54
        }
        self.image = try XCTUnwrap(context.makeImage())
        self.glyphs = glyphs
        self.dark = dark
    }

    static func write(_ image: CGImage, to url: URL) throws {
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw HanLPVisionSample.FixtureError.invalidPNG }
    }
}
