// flynn:ignore Weak Timer Violation
// flynn:ignore Flynn.Any Warning: Flynn.any inside of an Actor; did you mean to use self?

import Foundation
import Flynn
import Hitch
import CryptoSwift

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// S3 DeleteObject (requires the s3:DeleteObject permission on the key)
// https://docs.aws.amazon.com/AmazonS3/latest/API/API_DeleteObject.html
//
// On success S3 responds with 204 No Content. Note that for unversioned buckets
// S3 also responds 204 when the key does not exist, so a nil error means
// "the object is not there anymore", not necessarily "an object was removed".

extension HTTPSession {

    private func performDeleteFromS3(credentials: S3Credentials,
                                     key: String,
                                     retry: Int,
                                     _ returnCallback: @escaping (Data?, HTTPURLResponse?, String?) -> Void) {
        let accessKey = credentials.accessKey
        let secretKey = credentials.secretKey
        let baseDomain = credentials.baseDomain
        let service = credentials.service
        let region = credentials.region
        let bucket = credentials.bucket

        // Keep key -> path handling identical to upload/download so that a key
        // uploaded through picaroon is deleted through the same path.
        let path = (key.hasPrefix("/") ? key : "/" + key).replacingOccurrences(of: " ", with: "+")

        let date = NTP.date().toRFC2822()

        var url = "https://{0}.{1}.{2}.{3}{4}" << [bucket, service, region, baseDomain, path]
        if let overrideUrl = credentials.url {
            url = "{0}{1}" << [overrideUrl, path]
        }

        // StringToSign = VERB \n Content-MD5 \n Content-Type \n Date \n CanonicalizedResource
        // No body, so both Content-MD5 and Content-Type are empty.
        let auth: Hitch = Hitch("{0}\n\n\n{1}\n{2}",
                                "DELETE",
                                date,
                                "/{0}{1}" << [bucket, path])

        guard let signature = try? HMAC(key: secretKey, variant: .sha1).authenticate(auth.dataNoCopy().byteArray).toBase64() else {
            return returnCallback(nil, nil, "Failed to generate authorization token")
        }

        self.beRequest(url: url.toString(),
                       httpMethod: "DELETE",
                       params: [:],
                       headers: [
                        "Date": date,
                        "Authorization": "AWS \(accessKey):\(signature)"
                       ],
                       cookies: nil,
                       timeoutRetry: 10,
                       proxy: nil,
                       body: nil,
                       self) { data, response, error in
            if error == "http 403" || error == "http 503" || error == "http 500" {
                NTP.reset()
                if retry > 0 {
                    Flynn.Timer(timeInterval: 3.0, immediate: false, repeats: false, Flynn.any) { timer in
                        HTTPSessionManager.shared.beNew(Flynn.any) { session in
                            session.performDeleteFromS3(credentials: credentials,
                                                        key: key,
                                                        retry: retry - 1,
                                                        returnCallback)
                        }
                    }
                    return
                }
            }

            returnCallback(data, response, error)
        }
    }

    internal func _beDeleteFromS3(credentials: S3Credentials,
                                  key: String,
                                  _ returnCallback: @escaping (Data?, HTTPURLResponse?, String?) -> Void) {
        performDeleteFromS3(credentials: credentials,
                            key: key,
                            retry: 3,
                            returnCallback)
    }

}
