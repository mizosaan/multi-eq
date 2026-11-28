import CoreAudio
import Foundation

/// Core Audio の OSStatus をラップしたエラー。
public struct CoreAudioError: Error, CustomStringConvertible {
    public let status: OSStatus
    public let operation: String

    public init(_ status: OSStatus, _ operation: String) {
        self.status = status
        self.operation = operation
    }

    public var description: String {
        // OSStatus は 4 文字コードであることが多いので、読めるなら併記する
        let code = UInt32(bitPattern: status)
        let fourCC = FourCC.string(from: code)
        let printable = fourCC.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value < 0x7F }
        return "\(operation) に失敗しました (OSStatus \(status)\(printable ? " '\(fourCC)'" : ""))"
    }
}

/// OSStatus が noErr でなければ throw する。
@inline(__always)
func check(_ status: OSStatus, _ operation: @autoclosure () -> String) throws {
    guard status == noErr else { throw CoreAudioError(status, operation()) }
}

/// AudioObject のプロパティ読み書きを簡潔にするためのヘルパー群。
enum AudioObject {
    static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    /// 固定長の値（UInt32, Float64, AudioObjectID など）を読む。
    static func get<T: BitwiseCopyable>(_ object: AudioObjectID, _ addr: AudioObjectPropertyAddress, default value: T) throws -> T {
        var addr = addr
        var result = value
        var size = UInt32(MemoryLayout<T>.size)
        try check(AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &result),
                  "プロパティ '\(FourCC.string(from: addr.mSelector))' の取得")
        return result
    }

    /// 修飾子（qualifier）付きで固定長の値を読む（PID → プロセスオブジェクトの変換など）。
    static func get<T: BitwiseCopyable, Q: BitwiseCopyable>(_ object: AudioObjectID, _ addr: AudioObjectPropertyAddress,
                          qualifier: Q, default value: T) throws -> T {
        var addr = addr
        var result = value
        var size = UInt32(MemoryLayout<T>.size)
        var q = qualifier
        try check(AudioObjectGetPropertyData(object, &addr, UInt32(MemoryLayout<Q>.size), &q, &size, &result),
                  "プロパティ '\(FourCC.string(from: addr.mSelector))' の取得")
        return result
    }

    /// 可変長配列（デバイス一覧など）を読む。
    static func getArray<T: BitwiseCopyable>(_ object: AudioObjectID, _ addr: AudioObjectPropertyAddress, of _: T.Type) throws -> [T] {
        var addr = addr
        var size: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size), "プロパティサイズの取得")
        let count = Int(size) / MemoryLayout<T>.stride
        guard count > 0 else { return [] }
        return try [T](unsafeUninitializedCapacity: count) { buffer, initialized in
            try check(AudioObjectGetPropertyData(object, &addr, 0, nil, &size, buffer.baseAddress!), "プロパティの取得")
            initialized = Int(size) / MemoryLayout<T>.stride
        }
    }

    /// CFString のプロパティ（名前・UID など）を読む。
    static func getString(_ object: AudioObjectID, _ addr: AudioObjectPropertyAddress) throws -> String {
        var addr = addr
        var size = UInt32(MemoryLayout<CFString?>.size)
        var value: Unmanaged<CFString>?
        try check(AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value),
                  "文字列プロパティ '\(FourCC.string(from: addr.mSelector))' の取得")
        // Core Audio の CFString 系プロパティは呼び出し側が解放責任を持つ（Copy ルール）
        return value?.takeRetainedValue() as String? ?? ""
    }

    static func set<T: BitwiseCopyable>(_ object: AudioObjectID, _ addr: AudioObjectPropertyAddress, _ value: T) throws {
        var addr = addr
        var v = value
        try check(AudioObjectSetPropertyData(object, &addr, 0, nil, UInt32(MemoryLayout<T>.size), &v),
                  "プロパティ '\(FourCC.string(from: addr.mSelector))' の設定")
    }
}
