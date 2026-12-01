import Foundation

/// M75：宿主为每台沙箱保留的、由 **guest 发来的帧**驱动增长的状态，都要有上限。
///
/// 威胁模型里 guest 是不可信的：被攻破的 guest（或一个行为异常的 guest bootstrap）可以不停地发帧。
/// 此前有四处没有上限——
/// - 终端事件：每一帧追加到一个数组里，等客户端来取；没有人取（或者事件的 ptyId 不是当前会话的）就永远留着；
/// - workspace 同步的确认：同上，wsId 对不上的永远留着；
/// - broker 请求：每一帧起一个出站请求，没有并发上限；
/// - 审计记录：每一帧记一条，记在内存里，从不清理（这一条**不需要恶意的 guest**：
///   终端里跑一个输出很多的命令，daemon 的内存就一直涨）。
/// daemon 是所有沙箱共用的进程：它被拖垮，所有沙箱一起没。
public enum GuestFrameLimits {
    /// 还没有被取走的终端事件（每条最多 512 字节的输出）。约 4MiB 的终端输出。
    public static let maxPendingPtyEvents = 8192
    /// 还没有被取走的 workspace 同步确认。
    public static let maxPendingWsAcks = 64
    /// 一台沙箱同时在途的 broker 请求（guest 自己的上限也是 4）。
    public static let maxInFlightBrokerFetches = 4
    /// 内存里保留的审计记录条数（每台沙箱的运行时一个审计汇）。
    public static let maxAuditEvents = 4096
}

/// 有上限的先进先出缓冲：满了就丢最旧的，并记下丢了多少。
public struct BoundedBuffer<Element> {
    public private(set) var elements: [Element] = []
    public let capacity: Int
    /// 因为超出上限被丢掉的元素个数（累计）。
    public private(set) var droppedCount = 0

    public init(capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
    }

    /// - Parameter evictable: 满了的时候哪些旧元素可以被丢（缺省：任何一个）。没有可丢的就丢新来的这个。
    /// - Returns: 这一次有没有丢东西。
    @discardableResult
    public mutating func append(_ element: Element, evictable: (Element) -> Bool = { _ in true }) -> Bool {
        guard elements.count >= capacity else {
            elements.append(element)
            return false
        }
        droppedCount += 1
        if let index = elements.firstIndex(where: evictable) {
            elements.remove(at: index)
            elements.append(element)
        }
        return true
    }

    public mutating func removeAll(where shouldRemove: (Element) -> Bool) { elements.removeAll(where: shouldRemove) }
    public mutating func remove(at index: Int) -> Element { elements.remove(at: index) }
    public var count: Int { elements.count }
}

/// 在途请求的计数闸。
public struct InFlightLimiter: Sendable {
    public let limit: Int
    public private(set) var inFlight = 0
    /// 因为到了上限被拒绝的次数（累计）。
    public private(set) var rejectedCount = 0

    public init(limit: Int) { self.limit = limit }

    /// 能进就占一个名额。
    public mutating func tryAcquire() -> Bool {
        guard inFlight < limit else {
            rejectedCount += 1
            return false
        }
        inFlight += 1
        return true
    }

    public mutating func release() { if inFlight > 0 { inFlight -= 1 } }
}
