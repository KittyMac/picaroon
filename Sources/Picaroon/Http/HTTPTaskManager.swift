import Foundation
import Flynn
import Hitch

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#elseif canImport(Android)
import Android
#else
#error("Unknown platform")
#endif

fileprivate struct StringError: LocalizedError {
    let errorDescription: String?
    init(_ description: String) { self.errorDescription = description }
}

/// The only two things HTTPTaskManager needs from a task, so a CurlTask and a
/// URLSessionDataTask are interchangeable at the call site.
internal protocol PicaroonTask: AnyObject {
    func resume()
    func cancel()
}

extension URLSessionDataTask: PicaroonTask { }

fileprivate struct DataTask {
    let task: PicaroonTask
    let proxy: String?
}

/// Lets the completion closure identify the task it belongs to, which does not exist
/// yet when the closure is built. PicaroonTask has no `response`, so activeTasks can
/// no longer be matched the way it was.
fileprivate final class DataTaskBox {
    var task: PicaroonTask?
}

internal class HTTPTaskManager: Actor {
    internal static let shared = HTTPTaskManager()
    private override init() {
        super.init()
        
        unsafePriority = 9999
        unsafeMessageBatchSize = 9999
    }
    
    #if os(Windows)
    private let maxConcurrentTasks = 16
    #elseif os(Linux)
    private let maxConcurrentTasks = 512
    #elseif os(Android)
    private let maxConcurrentTasks = 8
    #else
    private let maxConcurrentTasks = min(max(picaroonCoreCount * 4, 4), 64)
    #endif
    
    private var waitingTasks: [DataTask] = []
    private var activeTasks: [DataTask] = []
    
    private var didWarnAbountProxy = false
    
    private func checkForMoreTasks() {
        guard waitingTasks.isEmpty == false else { return }
        guard activeTasks.count < maxConcurrentTasks else { return }
        
        let task = waitingTasks.removeFirst()
        activeTasks.append(task)
        
        task.task.resume()
    }
    
    internal func _beResume(session: HTTPTransportSession,
                            request _request: URLRequest,
                            proxy: String?,
                            timeoutRetry: Int,
                            retryAnyError: Bool,
                            _ returnCallback: @escaping (Data?, URLResponse?, Error?) -> ()) {
        var request = _request

        let taskBox = DataTaskBox()
        let completionHandler: (Data?, URLResponse?, Error?) -> () = { data, response, error in
#if os(Linux) || os(Android)
            _ = signal(SIGPIPE, SIG_IGN)
#endif
            
            self.unsafeSend { _ in
                if let boxedTask = taskBox.task {
                    self.activeTasks.removeAll { $0.task === boxedTask }
                }
                
                var shouldBeRetried: String? = nil
                                   
                // Allow specific error to be retried
                if let nsError = error as? NSError,
                   nsError.domain == NSURLErrorDomain,
                   (nsError.code == NSURLErrorTimedOut ||
                    nsError.code == NSURLErrorNetworkConnectionLost ||
                    nsError.code == NSURLErrorCannotFindHost ||
                    nsError.code == NSURLErrorCannotConnectToHost ||
                    nsError.code == NSURLErrorBadURL ||
                    nsError.code == -1001 || nsError.code == -1003 || nsError.code == -1005) {
                    shouldBeRetried = "timeout detected \(timeoutRetry), retrying \(request.url?.absoluteString ?? "unknown url")..."
                }
                                
                if let nsError = error as? NSError,
                   nsError.domain == NSPOSIXErrorDomain,
                   (nsError.code == Int(ENOSPC) ||
                    nsError.code == Int(ECONNRESET) ||
                    nsError.code == 54 ||
                    nsError.code == 104) {
                    shouldBeRetried = "no space detected \(timeoutRetry), retrying \(request.url?.absoluteString ?? "unknown url")..."
                }
                
                // Host-not-found is almost always transient: a resolver timeout
                // (EAI_AGAIN from glibc/bionic, which curl reports as
                // CURLE_COULDNT_RESOLVE_HOST) rather than a name that does not
                // exist. Retry it, but with a small cap and a longer delay so a
                // genuinely bad hostname still fails in seconds, not minutes.
                var retriesLeft = timeoutRetry
                var retryDelay = 1.0
                if let nsError = error as? NSError,
                   nsError.domain == NSURLErrorDomain,
                   nsError.code == NSURLErrorCannotFindHost {
                    retriesLeft = min(timeoutRetry, 3)
                    retryDelay = 2.0
                }

                // "bad URL" (-1000) is also reported by CFNetwork for perfectly valid urls when the
                // stream fails underneath it (_kCFStreamErrorCodeKey 22, EINVAL), seen on cellular
                // path changes. Retry it, with the same small cap so a truly malformed url still
                // fails quickly.
                if let nsError = error as? NSError,
                   nsError.domain == NSURLErrorDomain,
                   nsError.code == NSURLErrorBadURL {
                    retriesLeft = min(timeoutRetry, 3)
                    retryDelay = 2.0
                }
                
                if retryAnyError {
                    // Any transport error
                    if let error = error {
                        shouldBeRetried = "retry any error: \(error)"
                    }
                    // Any non-success HTTP error
                    if let httpResponse = response as? HTTPURLResponse,
                       httpResponse.statusCode < 200 || httpResponse.statusCode > 299 {
                        shouldBeRetried = "retry any error: http \(httpResponse.statusCode)"
                    }
                }
                
                // Retries on specific error string content
                if let errorString = error?.localizedDescription,
                   timeoutRetry > 0 {
                    let retryErrorStrings = [
                        "Transferred a partial file"
                    ]
                    
                    for retryErrorString in retryErrorStrings where errorString.contains(retryErrorString) {
                        shouldBeRetried = "\(retryErrorString) \(timeoutRetry), retrying \(request.url?.absoluteString ?? "unknown url")..."
                    }
                }
                
                // If we timeout out, go ahead and retry it.
                if let shouldBeRetried = shouldBeRetried,
                   retriesLeft > 0 {
                    // Flynn.syslog("TAG", shouldBeRetried)
                    
                    Flynn.Timer(timeInterval: retryDelay, immediate: false, repeats: false, self) { [weak self] timer in
                        guard let self = self else { return returnCallback(nil, nil, nil) }
                        self.beResume(session: session,
                                      request: request,
                                      proxy: proxy,
                                      timeoutRetry: retriesLeft - 1,
                                      retryAnyError: retryAnyError,
                                      self,
                                      returnCallback)
                    }
                    return
                }
                
                self.checkForMoreTasks()
                returnCallback(data, response, error)
            }
        }
        
        let task: PicaroonTask
        #if os(Linux) || os(Android)
        task = CurlTransport.makeTask(session: session,
                                      request: request,
                                      proxy: proxy,
                                      completionHandler)
        #else
        task = session.urlSession.dataTask(with: request, completionHandler: completionHandler)
        #endif
        taskBox.task = task
        
        waitingTasks.append(DataTask(task: task,
                                     proxy: proxy))
        self.checkForMoreTasks()
    }
}
