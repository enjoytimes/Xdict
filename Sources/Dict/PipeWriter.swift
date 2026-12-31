import Foundation

/// Writes to a child process's pipe in order, on a queue of its own: a pipe the child isn't reading fills up, and
/// a write to it would otherwise hold the main thread (and with it the Stop button) until the child reads.
final class PipeWriter: @unchecked Sendable {
    private let handle: FileHandle
    private let queue = DispatchQueue(label: "Dict.PipeWriter")
    /// Touched only on `queue`.
    private var closed = false

    init(_ handle: FileHandle) {
        self.handle = handle
        // Writing to a child that has gone must fail, not raise SIGPIPE.
        _ = fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1)
    }

    /// `failed` runs on the main queue if the data can't be written: the child has gone, or the pipe was closed.
    func send(_ data: Data, failed: (@Sendable () -> Void)? = nil) {
        queue.async { [self] in
            do {
                guard !closed else { throw CocoaError(.fileWriteUnknown) }
                try handle.write(contentsOf: data)
            } catch {
                if let failed { DispatchQueue.main.async(execute: failed) }
            }
        }
    }

    /// Closes the pipe once what was sent before has been written; the child then reads its end.
    func close() {
        queue.async { [self] in
            guard !closed else { return }
            closed = true
            try? handle.close()
        }
    }
}
