import Foundation
import Flynn
import Hitch
import CryptoSwift

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

internal struct LocalFile: Equatable, Comparable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        return lhs.s3Key == rhs.s3Key
    }
    static func < (lhs: Self, rhs: Self) -> Bool {
        return lhs.s3Key.utf8.lexicographicallyPrecedes(rhs.s3Key.utf8)
    }
    
    let name: String
    let path: String
    let s3Key: String
    var size: Int64? = nil
    var modifiedDate: Date? = nil
}

// Filesystems differ in timestamp precision (some store whole seconds), and S3
// LastModified is whole seconds, so dates within this window are treated as equal.
private let syncDateTolerance: TimeInterval = 1.0

/// Reads the size and modification date of a local file using resource values the
/// directory enumerator was asked to prefetch.
internal func localFileStats(_ fileURL: URL) -> (Int64?, Date?) {
    guard let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else {
        return (nil, nil)
    }
    return (values.fileSize.map { Int64($0) }, values.contentModificationDate)
}

/// For a live listing: the local copy is a mirror of S3, so any difference in size or
/// modification date (in either direction) means the local copy is stale.
/// Syncs stamp downloaded files with the S3 LastModified, so an unchanged object matches.
internal func localFileDiffers(_ localFile: LocalFile, from object: S3Object) -> Bool {
    guard let localSize = localFile.size,
          let localDate = localFile.modifiedDate else {
        // Could not read the local file's stats; download again rather than keep a possibly stale copy
        return true
    }
    if localSize != object.size {
        return true
    }
    return abs(localDate.timeIntervalSince(object.modifiedDate)) >= syncDateTolerance
}

extension HTTPSession {
    
    public func beSyncToLocal(credentials: S3Credentials,
                              keyPrefix: String,
                              keyFilter: ((String) -> Bool)? = nil,
                              localDirectory: String,
                              continuous: Bool,
                              priority: HTTPSessionPriority,
                              progressCallback: @escaping (Int, Int, Int) -> (),
                              _ sender: Actor,
                              _ returnCallback: @escaping ([S3Object], [S3Object], String?, String?) -> Void) {
        unsafeSend { _ in
            // Given an output directory, make its contents match the S3's content. This includes:
            // 1. removing any files which do not exist on the S3
            // 2. downloading any files which do not exist locally, or whose size or
            //    modification date no longer match the S3 object
            // 3. Assumes that the contents of the S3 are stored lexographically
            
            func makeRelativePath(key: String) -> String {
                var objectKey = key
                if objectKey.hasPrefix(keyPrefix) {
                    objectKey = objectKey.dropFirst(keyPrefix.count).description
                }
                if objectKey.hasPrefix("/") {
                    objectKey = objectKey.dropFirst(1).description
                }
                return objectKey
            }
            
            func includeKey(_ key: String) -> Bool {
                guard let keyFilter = keyFilter else { return true }
                return keyFilter(makeRelativePath(key: key))
            }
            
            let localDirectoryUrl = URL(fileURLWithPath: localDirectory)
            var localFilesByS3Key: [String: LocalFile] = [:]
            var localFilesSorted: [LocalFile] = []
            if let enumerator = FileManager.default.enumerator(at: localDirectoryUrl,
                                                               includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
                                                               options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
                for case let fileURL as URL in enumerator {
                    guard let resourceValues = try? fileURL.resourceValues(forKeys: Set([.isRegularFileKey])) else { continue }
                    guard resourceValues.isRegularFile == true else { continue }
                    
                    // Note: this does not handle paths which repeat like /a/b/and/more/a/b/and/file.txt?
                    guard let relativePath = fileURL.path.components(separatedBy: localDirectoryUrl.path).last else { continue }
                    var s3Key = keyPrefix + relativePath
                    s3Key = s3Key.replacingOccurrences(of: "//", with: "/")
                    
                    // Local files outside the filter are ignored entirely, so they
                    // never skew the marker and are never deleted
                    guard includeKey(s3Key) else { continue }
                    
                    let (size, modifiedDate) = localFileStats(fileURL)
                    let localFile = LocalFile(name: fileURL.lastPathComponent,
                                              path: fileURL.path,
                                              s3Key: s3Key,
                                              size: size,
                                              modifiedDate: modifiedDate)
                    
                    localFilesByS3Key[s3Key] = localFile
                    localFilesSorted.append(localFile)
                }
            }
            
            localFilesSorted.sort()
                    
            var marker: String? = nil
            
            // If our sorting of the local files and s3 bucket were perfect, then we could pick up
            // where the last file left off. However, given time drift of user devices it is entirely
            // possible that the sorting will leave gaps. To combat this, we allow up to one extra list
            // API call for continuous pulls.
            if localFilesSorted.count >= 999 {
                marker = localFilesSorted[localFilesSorted.count - 999].s3Key
            }
            
            if continuous == false {
                marker = nil
            }
            
            var allObjects: [S3Object] = []
            var allObjectsByKey: [String: S3Object] = [:]
            var modifiedObjects: [S3Object] = []
            var lastError: String? = nil
            var continuationMarker: String? = nil
            
            let group = DispatchGroup()
            
            var downloadCount = 0
            var skippedCount = 0
            
            // Downloads are started through a bounded window instead of all at once.
            // Listing runs at a higher priority than downloading, so it races ahead;
            // queueing every object straight into HTTPSessionManager meant millions of
            // HTTPSession actors waiting there, each dequeue an O(n) Array.removeFirst.
            // Objects waiting here are just references in an array read by index.
            let maxDownloadsInFlight = 128
            var pendingDownloads: [S3Object?] = []
            var pendingHead = 0
            var downloadsInFlight = 0
            
            func startMoreDownloads() {
                while downloadsInFlight < maxDownloadsInFlight && pendingHead < pendingDownloads.count {
                    guard let object = pendingDownloads[pendingHead] else { break }
                    pendingDownloads[pendingHead] = nil
                    pendingHead += 1
                    
                    // Compact once the consumed prefix dominates, so the array does not
                    // hold a slot for every object ever listed.
                    if pendingHead >= 4096 && pendingHead * 2 >= pendingDownloads.count {
                        pendingDownloads.removeFirst(pendingHead)
                        pendingHead = 0
                    }
                    
                    downloadsInFlight += 1
                    group.enter()
                    
                    HTTPSessionManager.shared.beNew(priority: priority, self) { session in
                        // The callback runs on the download's own session rather than on this
                        // actor, so writing files and setting dates happens in parallel across
                        // sessions instead of serially on the one actor running the sync.
                        session.beDownloadFromS3(credentials: credentials.noCloudFront(),
                                                 key: object.key,
                                                 contentType: .any,
                                                 session) { data, source, response, error in
                            var wroteFile = false
                            if let data = data,
                               error == nil {
                                let objectKey = makeRelativePath(key: object.key)
                            
                                let fileUrl = localDirectoryUrl.appendingPathComponent(objectKey)
                                if (try? data.write(to: fileUrl)) == nil {
                                    // probably directory does not exist...
                                    try? FileManager.default.createDirectory(at: fileUrl.deletingLastPathComponent(),
                                                                             withIntermediateDirectories: true)
                                    try? data.write(to: fileUrl)
                                }
                            
                                // Update the modification date of the file to match the date of the s3 object
                                try? FileManager.default.setAttributes([
                                    FileAttributeKey.creationDate: object.modifiedDate,
                                ], ofItemAtPath: fileUrl.path)
                            
                                try? FileManager.default.setAttributes([
                                    FileAttributeKey.modificationDate: object.modifiedDate,
                                ], ofItemAtPath: fileUrl.path)
                            
                                wroteFile = true
                            }
                        
                            // Shared state is only touched back on this actor.
                            self.unsafeSend { _ in
                                if let error = error {
                                    lastError = error
                                }
                                if wroteFile {
                                    modifiedObjects.append(object)
                                }
                            
                                downloadCount += 1
                                downloadsInFlight -= 1
                            
                                let skipped = skippedCount, downloaded = downloadCount, total = allObjects.count
                                if sender.unsafeMessagesCount < 100 {
                                    sender.unsafeSend { _ in
                                        progressCallback(skipped, downloaded, total)
                                    }
                                }
                            
                                // Start the next download before leaving, so the group cannot
                                // reach zero while objects are still waiting.
                                startMoreDownloads()
                                group.leave()
                            }
                        }
                    }
                }
            }
            
            let processObjects: ([S3Object]) -> () = { listedObjects in
                let objects = keyFilter == nil ? listedObjects : listedObjects.filter { includeKey($0.key) }
                
                // Record the delta objects into all objects
                allObjects.append(contentsOf: objects)
                
                for object in objects {
                    allObjectsByKey[object.key] = object
                    if let localFile = localFilesByS3Key[object.key],
                       localFileDiffers(localFile, from: object) == false {
                        skippedCount += 1
                    } else {
                        // Missing locally, or the local copy no longer matches S3
                        pendingDownloads.append(object)
                    }
                }

                let skipped = skippedCount, downloaded = downloadCount, total = allObjects.count
                if sender.unsafeMessagesCount < 100 {
                    sender.unsafeSend { _ in
                        progressCallback(skipped, downloaded, total)
                    }
                }
                
                startMoreDownloads()
            }
            
            group.enter()
            self.beListAllKeysFromS3(credentials: credentials,
                                     keyPrefix: keyPrefix,
                                     marker: marker,
                                     priority: priority.increment(),
                                     progressCallback: processObjects,
                                     self) { objects, localContinuationMarker, error in
                if let error = error {
                    let objects = keyFilter == nil ? objects : objects.filter { includeKey($0.key) }
                    sender.unsafeSend { _ in
                        returnCallback(objects, [], localContinuationMarker, error)
                    }
                    return
                }
                continuationMarker = localContinuationMarker
                
                // Delete any local files we have which are not on the S3
                for localFile in localFilesSorted where marker == nil || localFile.s3Key > marker! {
                    if allObjectsByKey[localFile.s3Key] == nil {
                        try? FileManager.default.removeItem(atPath: localFile.path)
                    }
                }
                
                group.leave()
            }
            
            group.notify(actor: sender) {
                returnCallback(allObjects, modifiedObjects, continuationMarker, lastError)
            }
        }
        
        
    }
    
}
