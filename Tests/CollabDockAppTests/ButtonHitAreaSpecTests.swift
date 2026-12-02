import Foundation
import SwiftUI
import Testing
@testable import CollabDockApp

/// SPEC（实现前为红）：菜单栏里的按钮整块都能点。
///
/// 真实问题：「收件箱 / 已完成」切换经常点不到。SwiftUI 的 `.buttonStyle(.plain)` 只把实际画出来的像素当作点击区域；
/// 没选中的胶囊背景是 `.clear`，于是只有文字笔画能点，点在留白或字缝里都没反应。确认卡片的「强度」分段、
/// 用量速览的时间范围切换也是同样的写法。
///
/// 统一修法：App 里一律用自带整块点击区域（`contentShape`）的 `CDPlainButtonStyle`，不再直接用 `.plain`。
/// 点击区域本身无法在单元测试里验证，这里守住「只用安全样式」这条约定。
@Suite("SPEC — buttons are clickable across their whole shape")
struct ButtonHitAreaSpecTests {
    static let appSources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/CollabDockApp")

    @Test("No view uses .buttonStyle(.plain) directly (its hit area is only the drawn pixels)")
    func noBarePlainButtonStyle() throws {
        var offenders: [String] = []
        let files = FileManager.default.enumerator(at: Self.appSources, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (index, line) in lines.enumerated() {
                let code = line.components(separatedBy: "//").first ?? line
                if code.contains(".buttonStyle(.plain)") || code.contains(".buttonStyle(PlainButtonStyle())") {
                    offenders.append("\(file.lastPathComponent):\(index + 1)")
                }
            }
        }
        #expect(offenders.isEmpty, "use CDPlainButtonStyle instead: \(offenders.joined(separator: ", "))")
        #expect(files.count > 5, "the scan must actually see the App sources")
    }

    @Test("CDPlainButtonStyle exists and is usable as a ButtonStyle")
    @MainActor
    func styleExists() {
        let style = CDPlainButtonStyle()
        let button = Button("Inbox") {}.buttonStyle(style)
        _ = button
        #expect(String(describing: type(of: style)).contains("CDPlainButtonStyle"))
    }
}
