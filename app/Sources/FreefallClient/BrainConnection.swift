import Foundation
import FreefallCore

/// One WebSocket to the brain (`/v1/session`). Text frames are JSON
/// envelopes, binary frames are media. Callbacks arrive on the main queue.
public final class BrainConnection: NSObject, URLSessionWebSocketDelegate {
    public let url: URL
    public var onEvent: ((Envelope) -> Void)?
    public var onMedia: ((MediaFrame) -> Void)?
    public var onOpen: (() -> Void)?
    public var onClose: ((String) -> Void)?
    private let lock = NSLock()
    var task: URLSessionWebSocketTask?
    lazy var session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
    private var _isOpen = false
    private var _sentFrames = 0
    private var _sentEvents = 0
    public var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return _isOpen }
    public var sentFrames: Int { lock.lock(); defer { lock.unlock() }; return _sentFrames }
    public var sentEvents: Int { lock.lock(); defer { lock.unlock() }; return _sentEvents }

    public init(url: URL) { self.url = url }

    public func connect() {
        let t = session.webSocketTask(with: url)
        t.maximumMessageSize = 16 << 20
        lock.lock()
        task = t
        lock.unlock()
        t.resume()
        receive()
    }

    public func close() {
        lock.lock()
        let t = task
        task = nil
        _isOpen = false
        lock.unlock()
        t?.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }

    /// Tests read outgoing events here (no socket needed).
    var sentTap: ((Envelope) -> Void)?

    public func send(_ env: Envelope) {
        guard let text = try? env.encoded() else { return }
        lock.lock()
        _sentEvents += 1
        let t = task
        lock.unlock()
        sentTap?(env)
        t?.send(.string(text)) { [weak self] err in
            if let err { self?.closed("send failed: \(err.localizedDescription)") }
        }
    }

    public func send(media: MediaFrame) {
        lock.lock()
        _sentFrames += 1
        let t = task
        lock.unlock()
        t?.send(.data(media.encoded())) { [weak self] err in
            if let err { self?.closed("send failed: \(err.localizedDescription)") }
        }
    }

    func receive() {
        lock.lock()
        let t = task
        lock.unlock()
        t?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let e):
                self.closed(e.localizedDescription)
            case .success(let msg):
                if case .string(let s) = msg, let env = try? Envelope.decode(s) {
                    DispatchQueue.main.async { self.onEvent?(env) }
                } else if case .data(let d) = msg, let m = try? MediaFrame.decode(d) {
                    DispatchQueue.main.async { self.onMedia?(m) }
                }
                self.receive()
            }
        }
    }

    func closed(_ why: String) {
        lock.lock()
        guard _isOpen || task != nil else { lock.unlock(); return }
        _isOpen = false
        task = nil
        lock.unlock()
        DispatchQueue.main.async { self.onClose?(why) }
    }

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        lock.lock()
        guard task === webSocketTask else { lock.unlock(); return }
        _isOpen = true
        lock.unlock()
        DispatchQueue.main.async { self.onOpen?() }
    }

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                           didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
    {
        let r = reason.map { String(decoding: $0, as: UTF8.self) } ?? ""
        closed("closed (\(closeCode.rawValue))\(r.isEmpty ? "" : ": " + r)")
    }
}
