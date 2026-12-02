/** The listen probe behind the Router's port checks. A seam so a test can hold
    one probe open while another request moves a server's phase, which is the
    only way to pin the order the pre-check reads its evidence in, and can name
    the unmanaged process a scripted listener belongs to without lsof. */
public struct PortProbe: Sendable {
    public var isListening: @Sendable (Int) async -> Bool
    /** Whether a recorded process identity still names the same live process,
        used to revalidate stopped-run port holders against PID recycling.
        Defaults to `ProcessTree.isRunning`. */
    public var isProcessRunning: @Sendable (ProcessIdentity) -> Bool
    /** The process listening on a port, for a message naming an unmanaged
        holder; nil when none can be read. */
    public var listenerInfo: @Sendable (Int) async -> (pid: Int, command: String)?

    public init(
        isListening: @escaping @Sendable (Int) async -> Bool,
        isProcessRunning: @escaping @Sendable (ProcessIdentity) -> Bool = ProcessTree.isRunning,
        listenerInfo: @escaping @Sendable (Int) async -> (pid: Int, command: String)? = { _ in nil }
    ) {
        self.isListening = isListening
        self.isProcessRunning = isProcessRunning
        self.listenerInfo = listenerInfo
    }

    public static let live = PortProbe(
        isListening: { await PortGuard.isListening(port: $0) },
        isProcessRunning: ProcessTree.isRunning,
        listenerInfo: { await PortGuard.listenerInfo(port: $0) })
}
