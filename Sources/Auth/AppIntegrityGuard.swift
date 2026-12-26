import Foundation
import Darwin
import MachO

/// Lightweight runtime integrity checks that stay compatible with SideStore/AltStore
/// re-signing (deliberately avoids hardcoding a Team ID or provisioning profile hash).
enum AppIntegrityGuard {
    private static let suspiciousTokens: [String] = [
        "fridagadget",
        "frida-agent",
        "mobilesubstrate",
        "substrateinserter",
        "substitute",
        "ellekit",
        "libhooker",
        "sslkillswitch",
        "cycript"
    ]

    static func isDebuggerAttached() -> Bool {
        var info = kinfo_proc()
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        var size = MemoryLayout<kinfo_proc>.stride
        let result = sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0)
        guard result == 0 else { return true }
        return (info.kp_proc.p_flag & P_TRACED) != 0
    }

    static func hasSuspiciousDylib() -> Bool {
        let count = _dyld_image_count()
        for index in 0..<count {
            guard let cName = _dyld_get_image_name(index) else { continue }
            let lower = String(cString: cName).lowercased()
            if suspiciousTokens.contains(where: { lower.contains($0) }) {
                return true
            }
        }
        return false
    }

    static func evaluateEnvironment() -> Bool {
        #if DEBUG || targetEnvironment(simulator)
        return true
        #else
        if isDebuggerAttached() || hasSuspiciousDylib() {
            return false
        }
        return true
        #endif
    }

    static func applyDebuggerProtection() {
        #if !DEBUG && !targetEnvironment(simulator)
        typealias PtraceType = @convention(c) (CInt, pid_t, CAddr?, CInt) -> CInt
        typealias CAddr = UnsafeMutableRawPointer
        guard let handle = dlopen(nil, RTLD_GLOBAL | RTLD_NOW),
              let sym = dlsym(handle, "ptrace") else {
            return
        }
        let fn = unsafeBitCast(sym, to: PtraceType.self)
        let ptDenyAttach: CInt = 31
        _ = fn(ptDenyAttach, 0, nil, 0)
        #endif
    }
}
