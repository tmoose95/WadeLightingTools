import Foundation
import MetricKit

/// iOS can deliver these diagnostics on a later launch. Keep its reporting window and
/// binary stack information alongside the app's own timestamped events.
final class SystemDiagnostics: NSObject, MXMetricManagerSubscriber {
    static let shared = SystemDiagnostics()

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            let period = [
                "periodStart": payload.timeStampBegin.ISO8601Format(),
                "periodEnd": payload.timeStampEnd.ISO8601Format()
            ]
            func record(_ kind: String, _ diagnostic: MXDiagnostic, _ stack: MXCallStackTree,
                        _ measurements: [String: String]) {
                var fields = measurements
                fields["appVersion"] = diagnostic.applicationVersion
                fields["callStackTreeJSON"] = String(data: stack.jsonRepresentation(), encoding: .utf8)
                DebugLog.shared.record("system", kind, details: fields.merging(period) { _, new in new })
            }
            for crash in payload.crashDiagnostics ?? [] {
                var fields: [String: String] = [:]
                fields["signal"] = crash.signal?.stringValue
                fields["exceptionType"] = crash.exceptionType?.stringValue
                fields["exceptionCode"] = crash.exceptionCode?.stringValue
                record("crash", crash, crash.callStackTree, fields)
            }
            for hang in payload.hangDiagnostics ?? [] {
                record("hang", hang, hang.callStackTree, ["seconds": String(hang.hangDuration.converted(to: .seconds).value)])
            }
            for issue in payload.cpuExceptionDiagnostics ?? [] {
                record("cpuException", issue, issue.callStackTree,
                       ["cpuSeconds": String(issue.totalCPUTime.converted(to: .seconds).value)])
            }
            for issue in payload.diskWriteExceptionDiagnostics ?? [] {
                record("excessiveDiskWrites", issue, issue.callStackTree,
                       ["bytesWritten": String(issue.totalWritesCaused.converted(to: .bytes).value)])
            }
            for issue in payload.appLaunchDiagnostics ?? [] {
                record("slowLaunch", issue, issue.callStackTree,
                       ["seconds": String(issue.launchDuration.converted(to: .seconds).value)])
            }
        }
    }

    func start() {
        MXMetricManager.shared.add(self)
    }
}
