import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import DownloadIntegrity
final class DownloadIntegrityTests: XCTestCase {
    func response(_ code: Int, _ headers: [String:String]) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string:"https://example.com/file")!, statusCode:code, httpVersion:"HTTP/1.1",headerFields:headers)!
    }
    func testLengths() throws {
        try DownloadIntegrity.checkLength(response(200,["Content-Length":"122000000000"]),actual:122000000000)
        XCTAssertThrowsError(try DownloadIntegrity.checkLength(response(200,["Content-Length":"122000000000"]),actual:121999999999))
        try DownloadIntegrity.checkLength(response(206,["Content-Range":"bytes 60000000000-121999999999/122000000000"]),actual:122000000000)
        XCTAssertThrowsError(try DownloadIntegrity.checkLength(response(206,["Content-Range":"bytes 60000000000-121999999999/122000000000"]),actual:62000000000))
        XCTAssertThrowsError(try DownloadIntegrity.checkLength(response(206,["Content-Range":"bytes 0-100/200"]),actual:200))
        XCTAssertThrowsError(try DownloadIntegrity.checkLength(response(404,[:]),actual:123))
        XCTAssertTrue(DownloadIntegrity.isTransient(NSError(domain:NSURLErrorDomain,code:NSURLErrorNetworkConnectionLost)))
        XCTAssertFalse(DownloadIntegrity.isTransient(NSError(domain:NSURLErrorDomain,code:NSURLErrorCancelled)))
    }
    func testRetryPolicy() {
        let canceled = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        let disconnected = NSError(domain: NSURLErrorDomain, code: NSURLErrorBackgroundSessionWasDisconnected)
        let secureError = NSError(domain: NSURLErrorDomain, code: NSURLErrorSecureConnectionFailed)
        let large: Int64 = 90_000_000_000
        XCTAssertTrue(DownloadIntegrity.shouldAutoRetry(canceled, hasResumeData: true, bytesWritten: large, attempts: 0, maxAttempts: 5))
        XCTAssertTrue(DownloadIntegrity.shouldAutoRetry(disconnected, hasResumeData: true, bytesWritten: large, attempts: 4, maxAttempts: 5))
        XCTAssertTrue(DownloadIntegrity.shouldAutoRetry(NSError(domain: NSPOSIXErrorDomain, code: Int(POSIXErrorCode.ECONNRESET.rawValue)), hasResumeData: true, bytesWritten: large, attempts: 0, maxAttempts: 5))
        XCTAssertFalse(DownloadIntegrity.shouldAutoRetry(NSError(domain: NSPOSIXErrorDomain, code: Int(POSIXErrorCode.ENOSPC.rawValue)), hasResumeData: true, bytesWritten: large, attempts: 0, maxAttempts: 5))
        XCTAssertFalse(DownloadIntegrity.shouldAutoRetry(canceled, hasResumeData: false, bytesWritten: large, attempts: 0, maxAttempts: 5))
        XCTAssertFalse(DownloadIntegrity.shouldAutoRetry(disconnected, hasResumeData: false, bytesWritten: large, attempts: 0, maxAttempts: 5))
        XCTAssertFalse(DownloadIntegrity.shouldAutoRetry(disconnected, hasResumeData: true, bytesWritten: large, attempts: 5, maxAttempts: 5))
        XCTAssertFalse(DownloadIntegrity.shouldAutoRetry(canceled, hasResumeData: true, bytesWritten: large, attempts: 0, maxAttempts: 5, explicitlyPaused: true))
        XCTAssertFalse(DownloadIntegrity.shouldAutoRetry(secureError, hasResumeData: true, bytesWritten: large, attempts: 0, maxAttempts: 5))
        XCTAssertTrue(DownloadIntegrity.shouldAutoRetry(disconnected, hasResumeData: false, bytesWritten: 0, attempts: 0, maxAttempts: 5))
        XCTAssertFalse(DownloadIntegrity.advancedBeyondRetryWatermark(bytes: large-1, watermark: large))
        XCTAssertFalse(DownloadIntegrity.advancedBeyondRetryWatermark(bytes: large+1024, watermark: large))
        XCTAssertTrue(DownloadIntegrity.advancedBeyondRetryWatermark(bytes: large+64*1024*1024, watermark: large))
    }
    func testArchiveFixtures() throws {
        let base = URL(fileURLWithPath: ProcessInfo.processInfo.environment["DOWNLOADER_TEST_FIXTURES"]!)
        for name in ["good.zip","zip64.zip"] {
            var last = 0.0
            try DownloadIntegrity.verifyZIP(url:base.appendingPathComponent(name)) { last = $0 }
            XCTAssertEqual(last,1)
        }
        for name in ["corrupt.zip","truncated.zip"] {
            XCTAssertThrowsError(try DownloadIntegrity.verifyZIP(url:base.appendingPathComponent(name)) { _ in })
        }
    }
}
