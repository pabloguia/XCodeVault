import Foundation

/// Filesystem calls that can block forever when an external volume stops answering.
///
/// A wedged USB disk is a disconnect-class failure (NON_GOALS_AND_SAFETY.md rule 6): `open` of a
/// directory or sentinel on it does not return, and a caller that waits on the main thread freezes
/// the app. The wait is bounded; a timeout is unreadable, never a clean bill of health. The worker
/// thread is abandoned until the kernel returns — the alternative is waiting with it.
enum BoundedIO {
    /// Volume-root listings and occupancy checks. Long enough for a slow but answering USB disk;
    /// short enough that `doctor` and Use This Drive do not sit on a wedged `open`.
    static var externalTimeout: TimeInterval { timeoutOverrideForTesting ?? 8 }

    /// Tests shorten the production deadline so a hang-path call site does not wait eight seconds.
    nonisolated(unsafe) static var timeoutOverrideForTesting: TimeInterval?

    enum Outcome<T: Sendable>: Sendable {
        case value(T)
        case timedOut
    }

    /// Tests set this to a path whose probes never return, so call sites can be asserted without a wedged disk.
    /// Production leaves it nil. A child of the path hangs too.
    nonisolated(unsafe) static var hangPathForTesting: String?

    /// Tests set this to a path that must take the bounded I/O branch and still answer, so the `.value` side of
    /// each call site can be asserted without touching `/Volumes`. Production leaves it nil. A child of the path
    /// is bound too. Hang wins when both are set: a hung probe never answers.
    nonisolated(unsafe) static var boundPathForTesting: String?

    static func shouldHang(_ path: String) -> Bool { matches(hangPathForTesting, path) }

    /// True when a test asked for bounded I/O on this path, whether or not the probe hangs.
    static func shouldBound(_ path: String) -> Bool { shouldHang(path) || matches(boundPathForTesting, path) }

    private static func matches(_ root: String?, _ path: String) -> Bool {
        guard let root else { return false }
        if prefixMatch(path, root: root) { return true }
        // `/var`, `/tmp`, and `/etc` are firmlinks to `/private/…`. `realpath` rewrites one form to
        // the other; matching must not call it, because `realpath` can stall on a wedged volume.
        let strippedRoot = withoutPrivatePrefix(root)
        let strippedPath = withoutPrivatePrefix(path)
        guard strippedRoot != root || strippedPath != path else { return false }
        return prefixMatch(strippedPath, root: strippedRoot)
    }

    private static func prefixMatch(_ path: String, root: String) -> Bool {
        path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    private static func withoutPrivatePrefix(_ path: String) -> String {
        if path == "/private" { return "/" }
        if path.hasPrefix("/private/") { return String(path.dropFirst("/private".count)) }
        return path
    }

    static func hangIfNeeded(_ path: String) {
        if shouldHang(path) { Thread.sleep(forTimeInterval: 60) }
    }

    static func run<T: Sendable>(timeout: TimeInterval, _ work: @escaping @Sendable () -> T) -> Outcome<T> {
        let box = Box<T>()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            box.value = work()
            done.signal()
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            return .timedOut
        }
        guard let value = box.value else { return .timedOut }
        return .value(value)
    }

    private final class Box<T>: @unchecked Sendable {
        var value: T?
    }

    /// `.value(nil)` when the directory cannot be listed; `.timedOut` when `open` does not return.
    static func contentsOfDirectory(atPath path: String, timeout: TimeInterval, fileManager: FileManager = .default) -> Outcome<[String]?> {
        // FileManager is documented thread-safe; the timeout worker must not capture a non-Sendable existential.
        nonisolated(unsafe) let fm = fileManager
        return run(
            timeout: timeout,
            {
                hangIfNeeded(path)
                return try? fm.contentsOfDirectory(atPath: path)
            })
    }

    static func fileExists(atPath path: String, timeout: TimeInterval, fileManager: FileManager = .default) -> Outcome<(exists: Bool, isDirectory: Bool)> {
        nonisolated(unsafe) let fm = fileManager
        return run(timeout: timeout) {
            hangIfNeeded(path)
            var isDir: ObjCBool = false
            let exists = fm.fileExists(atPath: path, isDirectory: &isDir)
            return (exists, isDir.boolValue)
        }
    }

    /// `.value(nil)` when `lstat` fails; `.timedOut` when the call does not return.
    static func lstatMode(atPath path: String, timeout: TimeInterval) -> Outcome<mode_t?> {
        run(timeout: timeout) {
            hangIfNeeded(path)
            var st = stat()
            guard lstat(path, &st) == 0 else { return nil }
            return st.st_mode
        }
    }

    static func isWritableFile(atPath path: String, timeout: TimeInterval, fileManager: FileManager = .default) -> Outcome<Bool> {
        nonisolated(unsafe) let fm = fileManager
        return run(timeout: timeout) {
            hangIfNeeded(path)
            return fm.isWritableFile(atPath: path)
        }
    }

    /// A probe of `path` that is not one of the helpers above: mount identity, size walks, `realpath`.
    static func probe<T: Sendable>(path: String, timeout: TimeInterval, _ work: @escaping @Sendable () -> T) -> Outcome<T> {
        run(timeout: timeout) {
            hangIfNeeded(path)
            return work()
        }
    }
}
