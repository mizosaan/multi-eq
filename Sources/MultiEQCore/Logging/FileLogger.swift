import Foundation
import os

/// ログの重要度。
public enum LogLevel: String, Sendable, Comparable, CaseIterable {
    case info = "INFO"
    case warning = "WARN"
    case error = "ERROR"

    private var rank: Int {
        switch self {
        case .info: 0
        case .warning: 1
        case .error: 2
        }
    }

    public static func < (a: LogLevel, b: LogLevel) -> Bool { a.rank < b.rank }
}

/// ログファイルへの書き出し（ローテーション付き）。
///
/// 配布先で起きた問題を後から調べられるよう、エラー・警告・主要な出来事をテキストファイルに残す。
/// 置き場所は既定で `~/Library/Logs/MultiEQ/MultiEQ.log`（macOS の慣習的な場所で、「コンソール」アプリの
/// 「ログレポート」からも見られる）。
///
/// - ファイルが `maxBytes` を超えたら `MultiEQ.1.log` → `MultiEQ.2.log` … と繰り下げ、`keepFiles` 世代まで残す。
///   長期間常駐しても容量を食い続けないため。
/// - 書き込みは内部の直列キューで行うので、どのスレッドから呼んでもよい（オーディオの RT スレッドを除く）。
/// - 同じ内容を OS の統合ログ（os.Logger）にも送る。`log stream --predicate 'subsystem == "ws.kazu.multieq"'`
///   で実時間に追える。
public final class FileLogger: @unchecked Sendable {
    public static let defaultDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library/Logs/MultiEQ")

    /// アプリ全体で共有するロガー
    public static let shared = FileLogger(directory: defaultDirectory)

    public let directory: URL
    public let baseName: String
    private let maxBytes: Int
    private let keepFiles: Int
    private let queue = DispatchQueue(label: "ws.kazu.multieq.filelogger", qos: .utility)
    private let osLog = Logger(subsystem: "ws.kazu.multieq", category: "app")
    private var handle: FileHandle?
    private let dateFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        // ミリ秒まで残す（短時間に連続するエラーの前後関係を追えるように）。タイムゾーンはローカル表記
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = .current
        return f
    }()

    public init(directory: URL, baseName: String = "MultiEQ", maxBytes: Int = 1_000_000, keepFiles: Int = 3) {
        self.directory = directory
        self.baseName = baseName
        self.maxBytes = maxBytes
        self.keepFiles = keepFiles
    }

    deinit {
        try? handle?.close()
    }

    /// 現在書き込み中のファイル
    public var currentFile: URL { directory.appending(path: "\(baseName).log") }

    /// 現在のファイルと、ローテーションで残っている過去のファイル（新しい順）
    public var allFiles: [URL] {
        ([currentFile] + (1...keepFiles).map { directory.appending(path: "\(baseName).\($0).log") })
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    public func info(_ message: String) { log(.info, message) }
    public func warning(_ message: String) { log(.warning, message) }
    public func error(_ message: String) { log(.error, message) }

    public func log(_ level: LogLevel, _ message: String, date: Date = .now) {
        switch level {
        case .info: osLog.info("\(message, privacy: .public)")
        case .warning: osLog.warning("\(message, privacy: .public)")
        case .error: osLog.error("\(message, privacy: .public)")
        }
        // 複数行のメッセージ（設定エラーの一覧など）は、2 行目以降を字下げして 1 件と分かるようにする
        let body = message.replacingOccurrences(of: "\n", with: "\n    ")
        let line = "\(dateFormatter.string(from: date)) [\(level.rawValue)] \(body)\n"
        queue.async { [self] in write(line) }
    }

    /// 書き込み待ちを全て書き終えるまで待つ（レポート作成の直前やテストで使う）
    public func flush() {
        queue.sync { try? handle?.synchronize() }
    }

    // MARK: - 内部（queue 上でのみ呼ぶ）

    private func write(_ line: String) {
        do {
            let data = Data(line.utf8)
            let h = try openHandle()
            if try h.offset() + UInt64(data.count) > UInt64(maxBytes) {
                try rotate()
                try openHandle().write(contentsOf: data)
            } else {
                try h.write(contentsOf: data)
            }
        } catch {
            // ログの書き込み失敗でアプリを止めない。統合ログにだけ残す
            osLog.fault("ログファイルに書き込めません: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func openHandle() throws -> FileHandle {
        if let handle { return handle }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: currentFile.path) {
            FileManager.default.createFile(atPath: currentFile.path, contents: nil)
        }
        let h = try FileHandle(forWritingTo: currentFile)
        try h.seekToEnd()
        handle = h
        return h
    }

    /// MultiEQ.log → MultiEQ.1.log、MultiEQ.1.log → MultiEQ.2.log … と繰り下げ、最も古いものを消す
    private func rotate() throws {
        try handle?.close()
        handle = nil
        let fm = FileManager.default
        let oldest = directory.appending(path: "\(baseName).\(keepFiles).log")
        try? fm.removeItem(at: oldest)
        if keepFiles > 1 {
            for i in stride(from: keepFiles - 1, through: 1, by: -1) {
                let from = directory.appending(path: "\(baseName).\(i).log")
                let to = directory.appending(path: "\(baseName).\(i + 1).log")
                if fm.fileExists(atPath: from.path) { try fm.moveItem(at: from, to: to) }
            }
        }
        if keepFiles >= 1 {
            try fm.moveItem(at: currentFile, to: directory.appending(path: "\(baseName).1.log"))
        } else {
            try fm.removeItem(at: currentFile)
        }
    }
}
