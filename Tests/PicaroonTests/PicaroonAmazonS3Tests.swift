import XCTest
import Hitch
import Flynn
import Studding

import Picaroon

#if os(macOS)

final class PicaroonAmazonS3Tests: XCTestCase {
    let goodPath = "/v1/errorlogs/test.txt"
    let badPath = "/test.txt"
    
    let credentials = S3Credentials(url: nil,
                                    accessKey: try! String(contentsOfFile: "/Volumes/GoStorage/data/passwords/s3_key.txt"),
                                    secretKey: try! String(contentsOfFile: "/Volumes/GoStorage/data/passwords/s3_secret.txt"),
                                    baseDomain: "amazonaws.com",
                                    service: "s3",
                                    region: "us-west-2",
                                    bucket: "sp-rover-unittest-west",
                                    cloudfront: "d3dqa4kn9803od.cloudfront.net")
    
    func testListAll() {
        let expectation = XCTestExpectation(description: #function)

        HTTPSession.oneshot.beListAllKeysFromS3(credentials: credentials,
                                                keyPrefix: "many/",
                                                marker: nil,
                                                priority: .low,
                                                Flynn.any) { objects, continuationMarker, error in
            XCTAssertNil(error)
            XCTAssertNotNil(continuationMarker)
            XCTAssertEqual(objects.count, 2345)
            expectation.fulfill()
        }
        
        wait(for: [expectation], timeout: 600)
    }
    
    func testSyncToLocal() {
        let expectation = XCTestExpectation(description: #function)

        HTTPSession.oneshot.beSyncToLocal(credentials: credentials,
                                          keyPrefix: "v1/many/",
                                          localDirectory: "/tmp/many/",
                                          continuous: true,
                                          priority: .low,
                                          progressCallback: { skipped, downloaded, total in print(" skipped: \(skipped), downloaded: \(downloaded), total: \(total)") },
                                          Flynn.any) { allObjects, newObjects, continuationMarker, error in
            XCTAssertNil(error)
            XCTAssertNotNil(continuationMarker)
            //XCTAssertEqual(allObjects.count, 999)
            print("TOTAL OBJECTS QUERIED FROM S3: \(allObjects.count)")
            print("DOWNLOADED: \(newObjects.count)")
            print("CONTINUATION MARKER: \(continuationMarker)")
            expectation.fulfill()
        }
        
        wait(for: [expectation], timeout: 600)
    }
    
    func testSyncToLocalWithKeyFilter() {
        let expectation = XCTestExpectation(description: #function)

        HTTPSession.oneshot.beSyncToLocal(credentials: credentials,
                                          keyPrefix: "v1/many/",
                                          keyFilter: { $0.contains("file") },
                                          localDirectory: "/tmp/many/",
                                          continuous: false,
                                          priority: .low,
                                          progressCallback: { skipped, downloaded, total in print(" skipped: \(skipped), downloaded: \(downloaded), total: \(total)") },
                                          Flynn.any) { allObjects, newObjects, continuationMarker, error in
            XCTAssertNil(error)
            for object in allObjects {
                XCTAssertTrue(object.key.split(separator: "/").last?.hasPrefix("file") == true)
            }
            print("TOTAL MATCHING OBJECTS: \(allObjects.count)")
            print("DOWNLOADED: \(newObjects.count)")
            expectation.fulfill()
        }
        
        wait(for: [expectation], timeout: 600)
    }
    
    func testSyncToLocalAWS() {
        let expectation = XCTestExpectation(description: #function)

        HTTPSession.oneshot.beSyncToLocalAWS(credentials: credentials,
                                             keyPrefix: "v1/many/",
                                             localDirectory: "/tmp/many/",
                                             continuous: true,
                                             priority: .low,
                                             progressCallback: { skipped, downloaded, total in print(" skipped: \(skipped), downloaded: \(downloaded), total: \(total)") },
                                             Flynn.any) { allObjects, newObjects, continuationMarker, error in
            XCTAssertNil(error)
            // XCTAssertNotNil(continuationMarker)
            //XCTAssertEqual(allObjects.count, 999)
            print("TOTAL OBJECTS QUERIED FROM S3: \(allObjects.count)")
            print("DOWNLOADED: \(newObjects.count)")
            print("CONTINUATION MARKER: \(continuationMarker)")
            expectation.fulfill()
        }
        
        wait(for: [expectation], timeout: 600)
    }
    
    func testSyncOneFileToLocal() {
        let expectation = XCTestExpectation(description: #function)
        
        HTTPSession.oneshot.beDownloadFromS3(toFilePath: "/tmp/many/file2091.txt",
                                             credentials: credentials,
                                             key: "v1/many/file2091.txt",
                                             contentType: .any,
                                             cacheTime: 30,
                                             Flynn.any) { data, source, response, error in
            XCTAssertNil(error)
            XCTAssertNotNil(data)
            
            if let source = source {
                switch source {
                case .cache:
                    print ("LOADED FROM CACHE WITHOUT REQUEST")
                case .notModified:
                    print ("LOADED FROM CACHE NOT MODIFIED")
                case .s3:
                    print ("LOADED FROM S3")
                case .cloudfront:
                    print ("LOADED FROM CLOUDFRONT")
                }
            }
            
            expectation.fulfill()
        }
        
        wait(for: [expectation], timeout: 600)
    }
    
    func testUploadAndDownloadS3() {
        let expectation = XCTestExpectation(description: #function)
        
        let data = Date().toISO8601Hitch().dataCopy()
                
        HTTPSession.oneshot.beUploadToS3(credentials: credentials,
                                         acl: nil,
                                         storageType: nil,
                                         key: goodPath,
                                         contentType: .txt,
                                         body: data,
                                         Flynn.any) { data, response, error in
            print("beUploadToS3 \(#file):\(#line)")
            XCTAssertNil(error)
            XCTAssertNotNil(data)
        }.then().doDownloadFromS3(credentials: credentials,
                                  key: goodPath,
                                  contentType: .txt,
                                  Flynn.any) { data, source, response, error in
            print("doDownloadFromS3 \(#file):\(#line)")
            guard let data = data else { XCTFail(); return }
            
            XCTAssertNil(error)
            XCTAssertNotNil(data)
            
            guard let date = Hitch(data: data).description.date() else { XCTFail(); return }
            
            XCTAssertTrue(
                abs(date.timeIntervalSinceNow) < 10.0
            )
        }.then().doListFromS3(credentials: credentials,
                              keyPrefix: "v1/errorlogs/",
                              marker: nil,
                              Flynn.any) { allObjects, continuationMarker, isDone, error in
            print("doListFromS3 \(#file):\(#line)")
            
            XCTAssertNil(error)
            XCTAssertNotNil(data)
            XCTAssertEqual(allObjects.count, 2)
            
            XCTAssertEqual(allObjects[0].key, "v1/errorlogs/test.txt")
            // XCTAssertEqual(allObjects[1].key, "v1/errorlogs/test2.txt")
        }.then().doUploadToS3(credentials: credentials,
                              acl: nil,
                              storageType: nil,
                              key: badPath,
                              contentType: .txt,
                              body: data,
                              Flynn.any) { data, response, error in
            print("doUploadToS3 \(#file):\(#line)")
            
            XCTAssertEqual(error, "http 403")
        }.then().doDownloadFromS3(credentials: credentials,
                                  key: badPath,
                                  contentType: .txt,
                                  Flynn.any) { data, source, response, error in
            print("doDownloadFromS3 \(#file):\(#line)")
            
            XCTAssertEqual(error, "http 403")
        }.then().doListFromS3(credentials: credentials,
                              keyPrefix: "/",
                              marker: nil,
                              Flynn.any) { allObjects, continuationMarker, isDone, error in
            print("doListFromS3 \(#file):\(#line)")
            
            XCTAssertNotNil(error)
            expectation.fulfill()
        }
        
        wait(for: [expectation], timeout: 600)
    }
    
    func testUploadAndDeleteS3() {
        let expectation = XCTestExpectation(description: #function)

        let data = Date().toISO8601Hitch().dataCopy()
        let deletePath = "/v1/errorlogs/test_delete.txt"

        HTTPSession.oneshot.beUploadToS3(credentials: credentials,
                                         acl: nil,
                                         storageType: nil,
                                         key: deletePath,
                                         contentType: .txt,
                                         body: data,
                                         Flynn.any) { data, response, error in
            print("beUploadToS3 \(#file):\(#line)")
            XCTAssertNil(error)
        }.then().doDeleteFromS3(credentials: credentials,
                                key: deletePath,
                                Flynn.any) { data, response, error in
            print("doDeleteFromS3 \(#file):\(#line)")
            XCTAssertNil(error)
            XCTAssertEqual(response?.statusCode, 204)
        }.then().doDownloadFromS3(credentials: credentials.noCloudFront(),
                                  key: deletePath,
                                  contentType: .txt,
                                  Flynn.any) { data, source, response, error in
            print("doDownloadFromS3 \(#file):\(#line)")
            // without s3:ListBucket a missing key is reported as 403, otherwise 404
            XCTAssertTrue(error == "http 404" || error == "http 403")
        }.then().doDeleteFromS3(credentials: credentials,
                                key: badPath,
                                Flynn.any) { data, response, error in
            print("doDeleteFromS3 \(#file):\(#line)")
            XCTAssertEqual(error, "http 403")
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: 600)
    }

    func testUploadFileS3() {
        let expectation = XCTestExpectation(description: #function)
        
        let filePath = "/tmp/test.txt"
        
        let data = Date().toISO8601Hitch().dataCopy()
        try! data.write(to: URL(fileURLWithPath: filePath))
        
        let uploadPath = "/v1/errorlogs/test_upload.txt"
                
        HTTPSession.oneshot.beUploadToS3(credentials: credentials,
                                         key: uploadPath,
                                         filePath: filePath,
                                         Flynn.any) { error in
            print("beUploadToS3 \(#file):\(#line)")
            XCTAssertNil(error)
            XCTAssertNotNil(data)
            expectation.fulfill()
        }
        
        wait(for: [expectation], timeout: 600)
    }
    
    func testDeliverAndDownloadS3() {
        let expectation = XCTestExpectation(description: #function)
        
        let data = Date().toISO8601Hitch().dataCopy()
        
        HTTPDeliveryManager.shared.beConfigure(storagePath: "/tmp",
                                               maxConcurrentRequests: 4,
                                               encrypt: nil,
                                               decrypt: nil)
        
        HTTPSession.oneshot.beDeliverToS3(credentials: credentials,
                                          acl: nil,
                                          storageType: nil,
                                          key: goodPath,
                                          contentType: .txt,
                                          body: data,
                                          Flynn.any) { data, response, error in
            print("beDeliverToS3 \(#file):\(#line)")
            
            XCTAssertNil(error)
            XCTAssertNotNil(data)
        }.then().doDownloadFromS3(credentials: credentials,
                                  key: goodPath,
                                  contentType: .txt,
                                  Flynn.any) { data, source, response, error in
            print("doDownloadFromS3 \(#file):\(#line)")
            
            guard let data = data else { XCTFail(); return }
            
            XCTAssertNil(error)
            XCTAssertNotNil(data)
            
            guard let date = Hitch(data: data).description.date() else { XCTFail(); return }
            
            XCTAssertTrue(
                abs(date.timeIntervalSinceNow) < 10.0
            )
        }.then().doListFromS3(credentials: credentials,
                              keyPrefix: "v1/errorlogs/",
                              marker: nil,
                              Flynn.any) { allObjects, continuationMarker, isDone, error in
            print("doListFromS3 \(#file):\(#line)")
            
            XCTAssertNil(error)
            XCTAssertNotNil(data)
            XCTAssertEqual(allObjects.count, 2)
            
            XCTAssertEqual(allObjects[0].key, "v1/errorlogs/test.txt")
            // XCTAssertEqual(allObjects[1].key, "v1/errorlogs/test2.txt")
        }.then().doDeliverToS3(credentials: credentials,
                               acl: nil,
                               storageType: nil,
                               key: badPath,
                               contentType: .txt,
                               body: data,
                               Flynn.any) { data, response, error in
            print("doDeliverToS3 \(#file):\(#line)")
            
            XCTAssertEqual(error, "http 403")
        }.then().doDownloadFromS3(credentials: credentials,
                                  key: badPath,
                                  contentType: .txt,
                                  Flynn.any) { data, source, response, error in
            print("doDownloadFromS3 \(#file):\(#line)")
            
            XCTAssertEqual(error, "http 403")
        }.then().doListFromS3(credentials: credentials,
                              keyPrefix: "/",
                              marker: nil,
                              Flynn.any) { allObjects, continuationMarker, isDone, error in
            print("doListFromS3 \(#file):\(#line)")
            
            XCTAssertNotNil(error)
            expectation.fulfill()
        }
        
        wait(for: [expectation], timeout: 30000)
    }
    
    func testDeliverManyLargePayloadsS3() {
        //let data = Date().toISO8601Hitch().dataCopy()
        
        HTTPDeliveryManager.shared.beConfigure(storagePath: "/tmp",
                                               maxConcurrentRequests: 4,
                                               encrypt: nil,
                                               decrypt: nil)
        let group = DispatchGroup()
        
        for _ in 0..<10 {
            let data = Data(repeating: 0xff, count: 1024*1024*16)
            group.enter()
            HTTPSession.oneshot.beDeliverToS3(credentials: credentials,
                                              acl: nil,
                                              storageType: nil,
                                              key: goodPath,
                                              contentType: .txt,
                                              body: data,
                                              Flynn.any) { data, response, error in
                print("beDeliverToS3 \(#file):\(#line)")
                
                XCTAssertNil(error)
                XCTAssertNotNil(data)
                
                group.leave()
            }
        }
        
        group.wait()
    }
         
}

#endif
