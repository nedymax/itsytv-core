import Foundation

/// The queue the Companion link runs on, and the one every callback into
/// `AppleTVManager` and `MRPManager` arrives on.
///
/// The Companion link keeps per-connection state (nonce counter, request IDs,
/// receive buffer) that is only safe to touch from a single thread, and the
/// managers publish `@Observable` state that SwiftUI reads on the main thread.
/// Running on main gives both, so the managers must be used from the main
/// thread. The AirPlay channels do their socket I/O on serial queues of their
/// own; `AirPlayMRPTunnel` moves their callbacks over to this one.
enum CoreQueue {
    static let io = DispatchQueue.main
}
