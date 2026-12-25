import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import ZIPFoundation

enum DownloadIntegrity {
    static func problem(_ message: String) -> NSError {
        NSError(domain: "DownloadIntegrity", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
    static func isTransient(_ error: NSError) -> Bool {
        if error.domain == NSPOSIXErrorDomain {
            let transient: [POSIXErrorCode] = [.ECONNRESET, .ECONNABORTED, .ETIMEDOUT, .ENETDOWN, .ENETUNREACH, .EHOSTUNREACH, .EPIPE]
            return transient.contains { Int($0.rawValue) == error.code }
        }
        guard error.domain == NSURLErrorDomain else { return false }
        switch error.code {
        case NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet,
             NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed, NSURLErrorCannotFindHost,
             NSURLErrorBackgroundSessionWasDisconnected, NSURLErrorBackgroundSessionInUseByAnotherProcess,
             NSURLErrorCannotLoadFromNetwork, NSURLErrorResourceUnavailable:
            return true
        default: return false
        }
    }

    // Explicit user pause/remove is handled first by the manager. An unexpected
    // system cancellation may carry a valid resume blob; don't require a manual
    // tap in that situation. Avoid retrying malformed URLs, auth/TLS failures,
    // disk errors or a large transfer without a resumable checkpoint.
    static func shouldAutoRetry(_ error: NSError, hasResumeData: Bool,
                                bytesWritten: Int64, attempts: Int, maxAttempts: Int,
                                explicitlyPaused: Bool = false) -> Bool {
        guard !explicitlyPaused, attempts < maxAttempts,
              hasResumeData || bytesWritten == 0 else { return false }
        if isTransient(error) { return true }
        return hasResumeData && error.domain == NSURLErrorDomain &&
               (error.code == NSURLErrorCancelled || error.code == NSURLErrorUnknown)
    }

    static func advancedBeyondRetryWatermark(bytes: Int64, watermark: Int64?) -> Bool {
        guard let watermark, watermark >= 0, bytes > watermark else { return false }
        return bytes - watermark >= 64 * 1024 * 1024
    }

    static func checkLength(_ response: HTTPURLResponse?, actual: Int64) throws {
        guard let http = response else { throw problem("無 HTTP 回應") }
        guard (200..<300).contains(http.statusCode) else { throw problem("HTTP \(http.statusCode)") }
        guard (http.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity" else { return }
        if http.statusCode == 206 {
            // Completed URLSession download task contains the ENTIRE resumed file.
            let raw = http.value(forHTTPHeaderField: "Content-Range") ?? ""
            let parts = raw.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, let total = Int64(parts[1]), total > 0,
                  parts[0].hasPrefix("bytes "),
                  let last = Int64(parts[0].split(separator: "-").last ?? ""),
                  last == total - 1, actual == total else {
                throw problem("續傳檔案大小與伺服器 Content-Range 不符")
            }
        } else {
            let expected = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init) ?? http.expectedContentLength
            if expected >= 0 && actual != expected {
                throw problem("檔案大小不符：收到 \(actual)，應為 \(expected)")
            }
        }
    }

    // ZIPFoundation iteration may stop early on a malformed directory. Check
    // the true ZIP/ZIP64 entry count independently before accepting the archive.
    static func expectedEntries(_ url: URL) throws -> UInt64 {
        let f = try FileHandle(forReadingFrom: url)
        defer { try? f.close() }
        let size = try f.seekToEnd()
        let tailLength = Int(min(size, 65_557))
        try f.seek(toOffset: size - UInt64(tailLength))
        let tail = [UInt8](try f.read(upToCount: tailLength) ?? Data())
        func value(_ bytes: [UInt8], _ at: Int, _ width: Int) -> UInt64 {
            (0..<width).reduce(0) { $0 | (UInt64(bytes[at+$1]) << ($1*8)) }
        }
        guard tail.count >= 22 else { throw problem("ZIP 結尾不完整") }
        for i in stride(from: tail.count - 22, through: 0, by: -1) {
            guard value(tail,i,4) == 0x06054b50, i+22+Int(value(tail,i+20,2)) == tail.count else { continue }
            guard value(tail,i+4,2) == 0, value(tail,i+6,2) == 0 else { throw problem("不支援多卷 ZIP") }
            let entries = value(tail,i+10,2)
            let eocd = size - UInt64(tailLength) + UInt64(i)
            if entries < 65535 && value(tail,i+12,4) != 0xffffffff && value(tail,i+16,4) != 0xffffffff {
                guard value(tail,i+8,2) == entries else { throw problem("ZIP 目錄數量不符") }
                return entries
            }
            guard eocd >= 20 else { throw problem("ZIP64 結尾不完整") }
            try f.seek(toOffset: eocd - 20)
            let locator = [UInt8](try f.read(upToCount: 20) ?? Data())
            guard locator.count == 20, value(locator,0,4) == 0x07064b50,
                  value(locator,4,4) == 0, value(locator,16,4) == 1 else { throw problem("ZIP64 定位資料不完整") }
            let offset = value(locator,8,8)
            guard offset <= eocd-20, eocd-20-offset >= 56 else { throw problem("ZIP64 目錄位置不正確") }
            try f.seek(toOffset: offset)
            let record = [UInt8](try f.read(upToCount: 56) ?? Data())
            guard record.count == 56, value(record,0,4) == 0x06064b50,
                  value(record,16,4) == 0, value(record,20,4) == 0,
                  value(record,24,8) == value(record,32,8) else { throw problem("ZIP64 目錄不完整") }
            return value(record,32,8)
        }
        throw problem("ZIP 結尾或中央目錄損壞")
    }

    static func verifyZIP(url: URL, progress: (Double) -> Void) throws {
        let expected = try expectedEntries(url)
        let archive = try Archive(url: url, accessMode: .read)
        var count: UInt64 = 0
        var total: UInt64 = 0
        for entry in archive {
            let (sum, overflow) = total.addingReportingOverflow(entry.uncompressedSize)
            guard !overflow, count < expected else { throw problem("ZIP 目錄數量或大小不正確") }
            total = sum; count += 1
        }
        guard count == expected else { throw problem("ZIP 中央目錄不完整") }
        var verified: UInt64 = 0
        var lastUpdate = Date.distantPast
        var tested: UInt64 = 0
        for entry in archive {
            var entryBytes: UInt64 = 0
            let checksum = try archive.extract(entry, bufferSize: 1024*1024, skipCRC32: false) { chunk in
                let (next, overflow) = entryBytes.addingReportingOverflow(UInt64(chunk.count))
                guard !overflow, next <= entry.uncompressedSize else { throw problem("ZIP 檔案大小異常：\(entry.path)") }
                entryBytes = next
                if Date().timeIntervalSince(lastUpdate) >= 0.5 {
                    lastUpdate = Date()
                    progress(total > 0 ? Double(verified + entryBytes) / Double(total) : 0)
                }
            }
            guard entryBytes == entry.uncompressedSize, checksum == entry.checksum else {
                throw problem("CRC 或大小不符：\(entry.path)")
            }
            verified += entryBytes; tested += 1
        }
        guard tested == expected, verified == total else { throw problem("ZIP 驗證不完整") }
        progress(1)
    }
}
