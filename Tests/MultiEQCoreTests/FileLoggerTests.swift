import Foundation
import Testing
@testable import MultiEQCore

@Suite("FileLogger")
struct FileLoggerTests {
    /// テストごとに独立した一時ディレクトリを使う
    private let dir = FileManager.default.temporaryDirectory.appending(path: "multieq-log-\(UUID().uuidString)")

    private func contents(_ url: URL) -> String {
        (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    @Test("レベルとメッセージを 1 行ずつ追記する")
    func appends() {
        let logger = FileLogger(directory: dir)
        logger.info("起動しました")
        logger.error("出力を開始できませんでした")
        logger.flush()
        let lines = contents(logger.currentFile).split(separator: "\n")
        #expect(lines.count == 2)
        #expect(lines[0].contains("[INFO] 起動しました"))
        #expect(lines[1].contains("[ERROR] 出力を開始できませんでした"))
    }

    @Test("複数行のメッセージは 2 行目以降を字下げする")
    func multiline() {
        let logger = FileLogger(directory: dir)
        logger.warning("設定に誤りがあります:\n- a\n- b")
        logger.flush()
        #expect(contents(logger.currentFile).contains("[WARN] 設定に誤りがあります:\n    - a\n    - b\n"))
    }

    @Test("上限を超えたらローテーションし、指定世代より古いものは消す")
    func rotation() {
        let logger = FileLogger(directory: dir, maxBytes: 200, keepFiles: 2)
        for i in 0..<40 { logger.info("message \(i) " + String(repeating: "x", count: 30)) }
        logger.flush()
        let files = logger.allFiles.map(\.lastPathComponent)
        #expect(files == ["MultiEQ.log", "MultiEQ.1.log", "MultiEQ.2.log"])
        #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "MultiEQ.3.log").path))
        // どのファイルも上限以下
        for url in logger.allFiles {
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            #expect(size <= 200)
        }
        // 最新のメッセージは現在のファイルにある
        #expect(contents(logger.currentFile).contains("message 39"))
    }

    @Test("既存のファイルには追記する（再起動してもログが消えない）")
    func appendsAcrossInstances() {
        let a = FileLogger(directory: dir)
        a.info("1 回目")
        a.flush()
        let b = FileLogger(directory: dir)
        b.info("2 回目")
        b.flush()
        let text = contents(b.currentFile)
        #expect(text.contains("1 回目") && text.contains("2 回目"))
    }

    @Test("レベルの大小関係")
    func levelOrder() {
        #expect(LogLevel.info < .warning && LogLevel.warning < .error)
    }
}
