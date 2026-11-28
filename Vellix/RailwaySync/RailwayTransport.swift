import Foundation

// Source only. Nothing starts until explicitly instantiated by the future integration.
nonisolated public struct RailwayHTTPResult: Sendable {
    public let data: Data
    public let status: Int
    public let headers: [String:String]
}
// Local diagnostic journal: metadata only, bounded, serialized and durable.
nonisolated final class PennedMigrationDiagnostics:@unchecked Sendable {
    static let shared=PennedMigrationDiagnostics(fileURL:FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("PennedDiagnostics",isDirectory:true).appendingPathComponent("migration.jsonl"))
    private let lock=NSLock()
    private let fileURL:URL
    private let maximumBytes:Int
    init(fileURL:URL,maximumBytes:Int=4*1024*1024){self.fileURL=fileURL;self.maximumBytes=maximumBytes}
    func record(_ event:String,fields:[String:Any]=[:]){
        lock.lock();defer{lock.unlock()}
        do{
            var row=fields
            row["event"]=event;row["timestamp"]=RailwayJSON.timestamp()
            row["osVersion"]=ProcessInfo.processInfo.operatingSystemVersionString
            row["build"]=Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String ?? "unknown"
            var data=try JSONSerialization.data(withJSONObject:row,options:[.sortedKeys])
            data.append(10)
            guard data.count<=maximumBytes else{return}
            let fm=FileManager.default
            try fm.createDirectory(at:fileURL.deletingLastPathComponent(),withIntermediateDirectories:true)
            if !fm.fileExists(atPath:fileURL.path){try Data().write(to:fileURL,options:.atomic)}
            let size=(try fm.attributesOfItem(atPath:fileURL.path)[.size] as? NSNumber)?.intValue ?? 0
            if size+data.count>maximumBytes{
                let previous=fileURL.deletingPathExtension().appendingPathExtension("previous.jsonl")
                if fm.fileExists(atPath:previous.path){try fm.removeItem(at:previous)}
                try fm.moveItem(at:fileURL,to:previous)
                try Data().write(to:fileURL,options:.atomic)
            }
            let handle=try FileHandle(forWritingTo:fileURL)
            defer{try? handle.close()}
            try handle.seekToEnd();try handle.write(contentsOf:data);try handle.synchronize()
        }catch{print("[Penned Cloud Diagnostics] journal write failed: \((error as NSError).domain) \((error as NSError).code)")}
    }
    static func requestFields(_ request:URLRequest)->[String:Any]{
        let parts=request.url?.path.split(separator:"/").map(String.init) ?? []
        var fields:[String:Any]=["method":request.httpMethod ?? "unknown","bodyBytes":request.httpBody?.count ?? 0]
        if request.url?.host=="api.penned.im"{fields["host"]="api.penned.im"}
        if parts.count>=4,parts[0]=="internal",parts[1]=="sync",["migrations","records"].contains(parts[2]),let id=UUID(uuidString:parts[3]){
            fields["operation"]=parts[2];fields["migrationID"]=id.uuidString
            if parts.count==5,["begin","rows","assets","commit"].contains(parts[4]){fields["stage"]=parts[4]}
            else if parts.count==4{fields["stage"]="status"}
        }else if parts.count==3,parts[0]=="internal",parts[1]=="sync",parts[2]=="status"{fields["operation"]="sync_status"}
        else{fields["operation"]="other"}
        return fields
    }
    static func errorChain(_ error:Error)->[[String:Any]]{
        var result:[[String:Any]]=[],current:NSError?=error as NSError
        for _ in 0..<8{
            guard let e=current else{break}
            let known=["NSURLErrorDomain","kCFErrorDomainCFNetwork","NSOSStatusErrorDomain","NSPOSIXErrorDomain","NSCocoaErrorDomain","NSMachErrorDomain","kCFErrorDomainOSStatus","kCFErrorDomainPOSIX"]
            var row:[String:Any]=["domain":known.contains(e.domain) ? e.domain : "other","code":e.code]
            for k in ["_kCFStreamErrorCodeKey","_kCFStreamErrorDomainKey","_kCFNetworkCFStreamSSLErrorOriginalValue","_NSURLErrorNWPathKey"]{
                if let number=e.userInfo[k] as? NSNumber{row[k]=number}
            }
            if case RailwayError.http(let status,let code,let requestID)=error{
                row["httpStatus"]=status
                if let code,code.range(of:"^[a-z0-9_]{1,80}$",options:.regularExpression) != nil{row["serverCode"]=code}
                if let requestID,requestID.range(of:"^req-[A-Za-z0-9_-]{1,80}$",options:.regularExpression) != nil{row["serverRequestID"]=requestID}
            }
            result.append(row);current=e.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return result
    }
    static func isMigration(_ request:URLRequest?)->Bool{
        guard let request else{return false}
        return requestFields(request)["migrationID"] != nil
    }
}
nonisolated private final class RailwayNoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let diagnosticSessionID=UUID().uuidString
    func urlSession(_ session:URLSession,task:URLSessionTask,didFinishCollecting metrics:URLSessionTaskMetrics){
        guard PennedMigrationDiagnostics.isMigration(task.originalRequest) else{return}
        var fields=PennedMigrationDiagnostics.requestFields(task.originalRequest!)
        fields["sessionID"]=diagnosticSessionID;fields["taskID"]=task.taskIdentifier
        fields["durationMs"]=Int(metrics.taskInterval.duration*1000)
        fields["redirectCount"]=metrics.redirectCount
        fields["transactions"]=metrics.transactionMetrics.map{m -> [String:Any] in
            var row:[String:Any]=["reusedConnection":m.isReusedConnection,"proxy":m.isProxyConnection,"cellular":m.isCellular,"expensive":m.isExpensive,"constrained":m.isConstrained,"multipath":m.isMultipath,"requestHeaderBytes":m.countOfRequestHeaderBytesSent,"requestBodyBytes":m.countOfRequestBodyBytesSent,"responseHeaderBytes":m.countOfResponseHeaderBytesReceived,"responseBodyBytes":m.countOfResponseBodyBytesReceived,"fetchType":m.resourceFetchType.rawValue]
            if let value=m.networkProtocolName{row["networkProtocol"]=value}
            if let value=m.negotiatedTLSProtocolVersion{row["tlsVersion"]=value.rawValue}
            if let value=m.negotiatedTLSCipherSuite{row["tlsCipherSuite"]=value.rawValue}
            if let status=(m.response as? HTTPURLResponse)?.statusCode{row["httpStatus"]=status}
            let timings:[(String,Date?,Date?)]=[("dnsMs",m.domainLookupStartDate,m.domainLookupEndDate),("connectMs",m.connectStartDate,m.connectEndDate),("tlsHandshakeMs",m.secureConnectionStartDate,m.secureConnectionEndDate),("requestMs",m.requestStartDate,m.requestEndDate),("responseMs",m.responseStartDate,m.responseEndDate)]
            for (key,start,end) in timings{if let start,let end{row[key]=Int(end.timeIntervalSince(start)*1000)}}
            row["tlsStarted"]=m.secureConnectionStartDate != nil;row["tlsCompleted"]=m.secureConnectionEndDate != nil
            return row
        }
        PennedMigrationDiagnostics.shared.record("task_metrics",fields:fields)
    }
    func urlSession(_ session:URLSession,task:URLSessionTask,didCompleteWithError error:Error?){
        guard PennedMigrationDiagnostics.isMigration(task.originalRequest) else{return}
        var fields=PennedMigrationDiagnostics.requestFields(task.originalRequest!)
        fields["sessionID"]=diagnosticSessionID;fields["taskID"]=task.taskIdentifier
        fields["bytesSent"]=task.countOfBytesSent;fields["bytesExpected"]=task.countOfBytesExpectedToSend
        fields["bytesReceived"]=task.countOfBytesReceived
        if let error{fields["errors"]=PennedMigrationDiagnostics.errorChain(error)}
        if let status=(task.response as? HTTPURLResponse)?.statusCode{fields["httpStatus"]=status}
        PennedMigrationDiagnostics.shared.record("task_completed",fields:fields)
    }
    func urlSession(_ session:URLSession, task:URLSessionTask, willPerformHTTPRedirection response:HTTPURLResponse, newRequest request:URLRequest, completionHandler:@escaping @Sendable (URLRequest?)->Void) { completionHandler(nil) }
}
public actor RailwayTransport {
    private let base: URL
    private var session: URLSession
    private let sessionFactory: @Sendable () -> URLSession
    public init(baseURL:URL, allowsCellular:Bool = true, allowsExpensive:Bool = true, allowsConstrained:Bool = true,requestTimeout:TimeInterval=60) throws {
        guard baseURL.scheme == "https", baseURL.host != nil, baseURL.user == nil, baseURL.password == nil, baseURL.query == nil, baseURL.fragment == nil, ["","/"].contains(baseURL.path) else { throw RailwayError.invalidConfiguration }
        base = baseURL
        let factory: @Sendable () -> URLSession = {
            let config = URLSessionConfiguration.ephemeral
            config.httpCookieStorage = nil; config.urlCache = nil
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.allowsCellularAccess = allowsCellular; config.allowsExpensiveNetworkAccess = allowsExpensive; config.allowsConstrainedNetworkAccess = allowsConstrained
            config.timeoutIntervalForRequest = requestTimeout; config.timeoutIntervalForResource = 600
            return URLSession(configuration:config,delegate:RailwayNoRedirects(),delegateQueue:nil)
        }
        sessionFactory=factory;session=factory()
    }
    // Test-only injection also keeps the production recovery path independently testable.
    init(baseURL:URL,sessionFactory:@escaping @Sendable ()->URLSession)throws {
        guard baseURL.scheme=="https",baseURL.host != nil,baseURL.user==nil,baseURL.password==nil,baseURL.query==nil,baseURL.fragment==nil,["","/"].contains(baseURL.path) else{throw RailwayError.invalidConfiguration}
        self.base=baseURL;self.sessionFactory=sessionFactory;self.session=sessionFactory()
    }
    private func recoverTLS(_ error:Error,from failed:URLSession){
        guard (error as? URLError)?.code == .secureConnectionFailed, session === failed else{return}
        // Discard the failed connection pool, but do not cancel unrelated in-flight work.
        // The next retry still performs a fully validated TLS handshake.
        session=sessionFactory()
        failed.finishTasksAndInvalidate()
        print("[Penned Cloud Transport] TLS record failure; new connection pool created")
        PennedMigrationDiagnostics.shared.record("connection_pool_replaced",fields:["errors":PennedMigrationDiagnostics.errorChain(error)])
    }
    public nonisolated static func validateSegment(_ value:String) throws {
        guard !value.isEmpty, value != ".", value != "..", value.utf8.count <= 1024,
              !value.contains("/"), !value.contains("\\"), !value.contains("%"), !value.unicodeScalars.contains(where:{CharacterSet.controlCharacters.contains($0)}) else { throw RailwayError.invalidParameter }
    }
    private func request(_ method:String,_ path:[String],query:[URLQueryItem],token:String?,contentType:String?,headers:[String:String]) throws -> URLRequest {
        var url = base
        for item in path { try Self.validateSegment(item); url.appendPathComponent(item) }
        guard var components = URLComponents(url:url,resolvingAgainstBaseURL:false) else { throw RailwayError.invalidConfiguration }
        if !query.isEmpty { components.queryItems = query }
        guard let target = components.url else { throw RailwayError.invalidParameter }
        var request = URLRequest(url:target); request.httpMethod = method
        request.setValue("application/json",forHTTPHeaderField:"Accept")
        if let token { request.setValue("Bearer "+token,forHTTPHeaderField:"Authorization") }
        if let contentType { request.setValue(contentType,forHTTPHeaderField:"Content-Type") }
        for (key,value) in headers {
            guard ["idempotency-key","prefer","if-match","accept","apikey"].contains(key.lowercased()), !value.contains("\r"), !value.contains("\n") else { throw RailwayError.invalidParameter }
            request.setValue(value,forHTTPHeaderField:key)
        }
        return request
    }
    private func check(_ response:URLResponse,data:Data) throws -> RailwayHTTPResult {
        guard let h = response as? HTTPURLResponse else { throw RailwayError.invalidResponse }
        if !(200..<300).contains(h.statusCode) {
            let e = try? JSONDecoder().decode(RailwayJSON.self,from:data)
            throw RailwayError.http(h.statusCode,e?["error"]?["code"]?.string,e?["error"]?["requestId"]?.string)
        }
        return .init(data:data,status:h.statusCode,headers:h.allHeaderFields.reduce(into:[String:String]()){$0[String(describing:$1.key).lowercased()]=String(describing:$1.value)})
    }
    public func send(_ method:String,_ path:[String],query:[URLQueryItem]=[],token:String?=nil,body:RailwayJSON?=nil,headers:[String:String]=[:]) async throws -> RailwayHTTPResult {
        var req = try request(method,path,query:query,token:token,contentType:body == nil ? nil : "application/json",headers:headers)
        if let body { req.httpBody = try RailwayJSON.encoder.encode(body) }
        let used=session
        let traceID=UUID().uuidString
        var diagnostic=PennedMigrationDiagnostics.requestFields(req)
        diagnostic["traceID"]=traceID
        let capture=PennedMigrationDiagnostics.isMigration(req)
        if capture{PennedMigrationDiagnostics.shared.record("request_started",fields:diagnostic)}
        do {
            let (data,response)=try await used.data(for:req)
            let result=try check(response,data:data)
            if capture{diagnostic["httpStatus"]=result.status;PennedMigrationDiagnostics.shared.record("request_succeeded",fields:diagnostic)}
            return result
        }catch{
            if capture{diagnostic["errors"]=PennedMigrationDiagnostics.errorChain(error);PennedMigrationDiagnostics.shared.record("request_failed",fields:diagnostic)}
            recoverTLS(error,from:used);throw error
        }
    }
    public func json<T:Decodable & Sendable>(_ type:T.Type, _ method:String,_ path:[String],query:[URLQueryItem]=[],token:String?=nil,body:RailwayJSON?=nil,headers:[String:String]=[:]) async throws -> T {
        let result = try await send(method,path,query:query,token:token,body:body,headers:headers)
        return try JSONDecoder().decode(type,from:result.data)
    }
    public func upload(_ path:[String],query:[URLQueryItem],token:String,bodyFile:URL,contentType:String,method:String="POST",headers:[String:String]=[:]) async throws -> RailwayHTTPResult {
        let req = try request(method,path,query:query,token:token,contentType:contentType,headers:headers)
        let used=session
        let traceID=UUID().uuidString
        var diagnostic=PennedMigrationDiagnostics.requestFields(req)
        diagnostic["traceID"]=traceID
        let capture=PennedMigrationDiagnostics.isMigration(req)
        diagnostic["bodyBytes"]=(try? bodyFile.resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? 0
        if capture{PennedMigrationDiagnostics.shared.record("request_started",fields:diagnostic)}
        do {
            let (data,response)=try await used.upload(for:req,fromFile:bodyFile)
            let result=try check(response,data:data)
            if capture{diagnostic["httpStatus"]=result.status;PennedMigrationDiagnostics.shared.record("request_succeeded",fields:diagnostic)}
            return result
        }catch{
            if capture{diagnostic["errors"]=PennedMigrationDiagnostics.errorChain(error);PennedMigrationDiagnostics.shared.record("request_failed",fields:diagnostic)}
            recoverTLS(error,from:used);throw error
        }
    }
    public func download(_ path:[String],query:[URLQueryItem],token:String,headers:[String:String]=[:],staging:URL) async throws -> RailwayHTTPResult {
        let req = try request("GET",path,query:query,token:token,contentType:nil,headers:headers)
        let used=session
        let temporary:URL,response:URLResponse
        do{(temporary,response)=try await used.download(for:req)}
        catch{recoverTLS(error,from:used);throw error}
        guard let h = response as? HTTPURLResponse else { throw RailwayError.invalidResponse }
        if !(200..<300).contains(h.statusCode) {
            let handle = try FileHandle(forReadingFrom:temporary); defer { try? handle.close() }
            return try check(response,data:handle.read(upToCount:65536) ?? Data())
        }
        try FileManager.default.moveItem(at:temporary,to:staging)
        return try check(response,data:Data())
    }
    public func socket(_ path:[String],token:String) throws -> URLSessionWebSocketTask {
        var req = try request("GET",path,query:[],token:token,contentType:nil,headers:[:])
        guard let url = req.url, var components = URLComponents(url:url,resolvingAgainstBaseURL:false) else { throw RailwayError.invalidConfiguration }
        components.scheme = "wss"; req.url = components.url
        let socket = session.webSocketTask(with:req); socket.resume(); return socket
    }
}
