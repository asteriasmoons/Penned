import Foundation
nonisolated enum RailwayMigrationCommitPolicy {
    static func retryStage<T:Sendable>(isolation: isolated (any Actor)? = #isolation,
        delay: (Int) async throws -> Void = { attempt in try await Task.sleep(for:.seconds(1 << (attempt-1))) },
        operation: () async throws -> T) async throws -> T {
        for attempt in 1...4 {
            try Task.checkCancellation()
            do { return try await operation() }
            catch {
                try Task.checkCancellation()
                guard attempt<4, isTransientStageFailure(error) else{throw error}
                PennedMigrationDiagnostics.shared.record("request_retry",fields:["attempt":attempt,"errors":PennedMigrationDiagnostics.errorChain(error)])
                print("[Penned Cloud Migration] transient upload failure; retry \(attempt)/3")
                try await delay(attempt)
            }
        }
        throw RailwayError.invalidResponse
    }
    private static func isTransientStageFailure(_ error:Error)->Bool {
        if error is CancellationError{return false}
        if let e=error as? URLError {
            return [.networkConnectionLost,.timedOut,.notConnectedToInternet,.cannotConnectToHost,.cannotFindHost,.dnsLookupFailed,.resourceUnavailable,.secureConnectionFailed,.cancelled].contains(e.code)
        }
        if case RailwayError.http(let status,_,_)=error{return status==408 || status==429 || status==499 || (500...599).contains(status)}
        return false
    }
    static func mustRetainFence(phase:String)->Bool {
        switch phase {
        case "confirmed","captured","staging","cutover":false
        default:true
        }
    }
}
