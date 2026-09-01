import Foundation

/// The inode and modification time of a file at a moment. §9.3 suppresses the
/// app's own writes by recording this and ignoring the next event that matches.
struct FileStamp: Equatable, Sendable {
    var inode: UInt64
    var modified: Date

    init?(_ url: URL) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let inode = attributes[.systemFileNumber] as? UInt64,
              let modified = attributes[.modificationDate] as? Date
        else { return nil }
        self.inode = inode
        self.modified = modified
    }
}

/// §9.3's watch on one open file.
///
/// **A vnode watch does not survive the saves it exists to detect.**
/// `DispatchSourceFileSystemObject` is bound to an inode through an open
/// descriptor, not to a path, and almost every editor — this one included,
/// since §9 mandates atomic writes — saves by write-temp-then-rename, which
/// unlinks the watched inode. So `.delete` and `.rename` are not conclusive:
/// the file is usually still there under the same path with a *new* inode.
/// Treating either as "the file is gone" marks the tab detached on exactly the
/// ordinary external edit the brief cares about, and then goes deaf.
public final class FileWatcher: @unchecked Sendable {
    public enum Event: Sendable {
        /// The file changed on disk. The caller decides between a silent
        /// reload and §9.3's banner, based on whether the buffer is dirty.
        case modified
        /// Nothing is at the path any more. The buffer keeps its content.
        case detached
    }

    /// How long to wait before re-statting after a delete or rename. A
    /// write-temp-then-rename leaves a window in which the path briefly does
    /// not exist; answering immediately reports every external save as a
    /// deletion.
    public static let settle = Duration.milliseconds(120)

    /// Which file this watch is on. `Persistence` compares it against the
    /// document's url on save: only a Save As needs a *different* watcher, and
    /// replacing the watcher on an ordinary save threw away the own-write stamp
    /// that had just been recorded on it.
    public let url: URL
    private let handler: @Sendable (Event) -> Void
    private let queue = DispatchQueue(label: "mdviewer.filewatch")
    private let lock = NSLock()

    private var source: DispatchSourceFileSystemObject?
    private var descriptor: CInt = -1
    /// The stamp of a write this app made, which must not be reported back.
    private var ownWrite: FileStamp?
    private var stopped = false

    public init(url: URL, settle: Duration = FileWatcher.settle,
                handler: @escaping @Sendable (Event) -> Void) {
        self.url = url
        self.handler = handler
        self.settleDelay = settle
        arm()
    }

    private let settleDelay: Duration

    deinit { stop() }

    public func stop() {
        lock.lock(); defer { lock.unlock() }
        stopped = true
        disarmLocked()
    }

    /// §9.3: the app's own writes are suppressed. Called immediately after a
    /// save, before the event arrives.
    public func noteOwnWrite() {
        lock.lock()
        ownWrite = FileStamp(url)
        lock.unlock()
        // Our own save unlinked the inode we were watching, so the watch must
        // move to the new one even though we are ignoring this event.
        rearm()
    }

    // MARK: - Arming

    private func arm() {
        lock.lock(); defer { lock.unlock() }
        armLocked()
    }

    private func armLocked() {
        guard !stopped else { return }
        disarmLocked()
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return }
        descriptor = fd
        // `.revoke` is what an unmount delivers, and without it ejecting the
        // volume an open file lives on produced **no event at all**: no banner,
        // no strike-through, and ⌘S then failed with `The folder "small.md"
        // doesn't exist`. Verified at kernel level — the same mask plus a plain
        // `hdiutil detach` was silent, and adding `.revoke` gave
        // `EVENT raw=64 [revoke]`. External disks, network shares and disk
        // images are exactly where §9.3's safety net is worth most.
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename, .attrib, .revoke],
            queue: queue
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let mask = source.data
            if mask.contains(.delete) || mask.contains(.rename) || mask.contains(.revoke) {
                self.pathVanishedOrMoved()
            } else {
                self.contentChanged()
            }
        }
        source.setCancelHandler { close(fd) }
        self.source = source
        source.resume()
    }

    private func disarmLocked() {
        source?.cancel()          // the cancel handler closes the descriptor
        source = nil
        descriptor = -1
    }

    private func rearm() {
        lock.lock(); defer { lock.unlock() }
        armLocked()
    }

    // MARK: - Events

    private func contentChanged() {
        guard !suppress() else { return }
        handler(.modified)
    }

    /// The rule §9.3 spells out: a delete or a rename is not conclusive.
    private func pathVanishedOrMoved() {
        queue.asyncAfter(deadline: .now() + settleDelay.seconds) { [weak self] in
            guard let self else { return }
            if FileManager.default.fileExists(atPath: self.url.path) {
                // Something is there: an external editor's atomic save, under
                // a fresh inode. Move the watch to it, then report the change.
                self.rearm()
                guard !self.suppress() else { return }
                self.handler(.modified)
            } else {
                self.lock.lock()
                self.disarmLocked()
                self.lock.unlock()
                self.handler(.detached)
            }
        }
    }

    /// True while the file is exactly what this app last wrote.
    ///
    /// Not single-shot: one atomic save produces more than one event — the
    /// descriptor re-armed onto the replacement sees it, and the delete on the
    /// unlinked inode is answered a settle later — and dropping the stamp on
    /// the first of them let the second through as somebody else's edit.
    /// Measured: 1 spurious `.modified` per save. The stamp is dropped the
    /// moment the file stops matching it, which is the first genuine change
    /// from anywhere else.
    private func suppress() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let expected = ownWrite else { return false }
        guard let current = FileStamp(url), current == expected else {
            ownWrite = nil
            return false
        }
        return true
    }
}

extension Duration {
    var seconds: Double {
        let (whole, attoseconds) = components
        return Double(whole) + Double(attoseconds) / 1e18
    }
}
