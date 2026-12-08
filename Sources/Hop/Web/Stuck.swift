// Adapted from Search (https://github.com/driceroland/Search), Stuck.swift and WebProcess.swift.
// Copyright (c) 2026 Office Commun. MIT License; see THIRD_PARTY_NOTICES.md.

import Darwin
import WebKit

/// Inspects a `WKWebView`'s underlying WebContent process PID and resource usage.
enum WebProcess {
    @MainActor
    static func id(of webView: WKWebView) -> pid_t? {
        let key = "_webProcessIdentifier"
        guard webView.responds(to: NSSelectorFromString(key)),
              let value = webView.value(forKey: key) as? Int,
              let pid = pid_t(exactly: value), pid > 0 else { return nil }
        return pid
    }

    static func usage(_ pid: pid_t) -> rusage_info_v2? {
        var usage = rusage_info_v2()
        let read = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
            }
        }
        return read == 0 ? usage : nil
    }
}

/// Reaps orphaned WebKit WebContent processes that get stuck spinning at >= 80%
/// of a CPU core after their tab closes or sleeps (a known macOS WebKit
/// Accessibility-tree loop bug). Never touches idle/reusable processes, shared
/// processes still owned by any live `PageView`, or non-WebContent PIDs.
@MainActor
enum Stuck {
    static let wait: TimeInterval = 10
    static let busyThreshold = 0.8

    static func watch(_ webView: WKWebView) {
        guard !Store.isScratch else { return }
        guard let pid = WebProcess.id(of: webView),
              let born = started(pid),
              let startCPU = cpuNanoseconds(pid) else { return }
        weak let gone = webView
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
            MainActor.assumeIsolated {
                guard let endCPU = cpuNanoseconds(pid), endCPU >= startCPU,
                      Double(endCPU - startCPU) / 1e9 >= wait * busyThreshold,
                      isWebContentProcess(pid) else { return }
                let shared = PageView.all.allObjects.contains {
                    !$0.isClosed && $0 !== gone && WebProcess.id(of: $0) == pid
                }
                guard !shared, started(pid) == born else { return }
                kill(pid, SIGKILL)
            }
        }
    }

    static func cpuNanoseconds(_ pid: pid_t) -> UInt64? {
        guard let usage = WebProcess.usage(pid) else { return nil }
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        guard base.denom > 0 else { return nil }
        let ticks = usage.ri_user_time &+ usage.ri_system_time
        return ticks.multipliedReportingOverflow(by: UInt64(base.numer)).partialValue / UInt64(base.denom)
    }

    static func started(_ pid: pid_t) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.pbi_start_tvsec &* 1_000_000 &+ info.pbi_start_tvusec
    }

    static func isWebContentProcess(_ pid: pid_t) -> Bool {
        var path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &path, UInt32(path.count))
        guard length > 0 else { return false }
        return String(decoding: path.prefix(Int(length)), as: UTF8.self).hasSuffix("/com.apple.WebKit.WebContent")
    }
}
