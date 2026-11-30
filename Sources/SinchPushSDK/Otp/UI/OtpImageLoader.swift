import Foundation
import ImageIO
import UIKit

/// Fetches one appearance asset with no SDK metadata, cookies, credentials, or cache.
final class OtpImageLoader: NSObject, URLSessionTaskDelegate {
    private static let byteLimit = 2 * 1_024 * 1_024
    private static let timeout: TimeInterval = 5
    private static let dimensionLimit = 4_096

    static let load: OtpViewController.ImageLoader = { url, completion in
        Task {
            let image = try? await image(at: url)
            guard !Task.isCancelled else { return }
            completion(image)
        }
    }

    private static func image(at url: URL) async throws -> UIImage? {
        guard let request = request(for: url) else { return nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: configuration, delegate: OtpImageLoader(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              http.expectedContentLength <= byteLimit else { return nil }
        var data = Data()
        for try await byte in bytes {
            guard data.count < byteLimit else { return nil }
            data.append(byte)
        }
        try Task.checkCancellation()
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, sourceOptions) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...dimensionLimit).contains(width), (1...dimensionLimit).contains(height) else { return nil }
        let thumbnailOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 600
        ] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions).map { UIImage(cgImage: $0) }
    }

    static func request(for url: URL) -> URLRequest? {
        guard OtpAppearance.isHTTPSMediaURL(url) else { return nil }
        return URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest: URLRequest) async -> URLRequest? {
        // Rebuild the request for every hop, so no headers or credentials carry over.
        if let location = response.value(forHTTPHeaderField: "Location"),
           location != location.trimmingCharacters(in: .whitespacesAndNewlines) { return nil }
        return newRequest.url.flatMap(Self.request(for:))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
            ? (.performDefaultHandling, nil) : (.cancelAuthenticationChallenge, nil)
    }
}
