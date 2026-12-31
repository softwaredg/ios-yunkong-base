import Foundation
import CryptoKit

enum UpdatePackageCheck {
    static func detail(_ error: Error) -> String {
        let e = error as NSError
        var message = "\(e.localizedDescription) [\(e.domain) \(e.code)]"
        if let cause = e.userInfo[NSUnderlyingErrorKey] as? NSError {
            message += " [\(cause.domain) \(cause.code)]"
        }
        return message
    }

    static func read(_ file: URL, sha: String) throws -> Data {
        func invalid(_ reason: String) -> NSError {
            NSError(domain: "PhoneBase.Package", code: 1, userInfo: [NSLocalizedDescriptionKey: reason])
        }
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard (64...33554432).contains(size) else { throw invalid("安装包大小异常（\(size) 字节）") }
        let bytes = try Data(contentsOf: file)
        guard bytes.count == size, bytes.starts(with: [80, 75, 3, 4]) else {
            throw invalid("安装包不完整或格式不正确")
        }
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard digest == sha else { throw invalid("安装包 SHA256 不一致") }
        return bytes
    }
}
