// SPDX-License-Identifier: MIT

import Foundation

public enum OutputState: Equatable, Sendable {
    case stopped, starting, running, deviceMissing, failed(String)
}

public struct StreamTiming: Equatable, Sendable {
    public let format: PCMFormat
    public let ioBufferSeconds, latencySeconds: Double
    public init(_ format: PCMFormat, buffer: Double, latency: Double) {
        self.format = format
        ioBufferSeconds = buffer
        latencySeconds = latency
    }
}

public enum StreamEvent: Equatable, Sendable {
    case willStop, willStart(StreamTiming, onDevice: Bool)
}

public protocol AudioCaptureStream: AudioCapture {
    var timing: StreamTiming { get }
    var onStreamEvent: (@Sendable (StreamEvent) -> Void)? { get set }
    func replaceSink(_ sink: CaptureSink?)
}

public typealias PlayoutPull = @Sendable (UnsafeMutablePointer<Int16>, Int, PCMFormat) -> Void

public protocol LoopbackOutput: AnyObject {
    var levelDBFS: Float { get }
    var onStreamEvent: (@Sendable (StreamEvent) -> Void)? { get set }
    var onState: (@Sendable (UInt64, OutputState) -> Void)? { get set }
    func replacePull(_ pull: PlayoutPull?)
    func setRunning(_ running: Bool, token: UInt64)
}
