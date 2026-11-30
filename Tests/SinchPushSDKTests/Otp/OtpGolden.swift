import Foundation

/// The shared OTP template golden, read from the test bundle (a byte copy of sinch-push-relay `testdata/otp`).
enum OtpGolden {
    static func data(_ name: String) throws -> Data {
        guard let url = Bundle.module.url(forResource: name, withExtension: "json") else {
            throw NSError(domain: "OtpGolden", code: 1, userInfo: [NSLocalizedDescriptionKey: "missing \(name).json"])
        }
        return try Data(contentsOf: url)
    }
}
