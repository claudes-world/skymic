// SPDX-License-Identifier: MIT

import Foundation
import LiveKitWebRTC
import MicLinkCore
import os

/// Builds per-link `LKRTCPeerConnectionFactory`, allocator options, and `LKRTCConfiguration`
/// Configures the WebRTC peer connection factory for Tailscale-only media and fast connect times.
public enum RTCFactoryConfig: Sendable {
    /// Process-wide WebRTC field trials configured once before the first factory is created
    /// Enables DTLS-in-STUN piggybacking and disables DTLS PQC key-share
    /// fragmentation so ClientHello/ServerHello fit inside single Tailscale (1280 B MTU) UDP/STUN
    /// packets. Never enables `WebRTC-Network-UseNWPathMonitor`.
    public static let defaultFieldTrials =
        "WebRTC-IceHandshakeDtls/Enabled/WebRTC-EnableDtlsPqc/Disabled/"

    private static let globalInitLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    private static func ensureGlobalInitialized(fieldTrials: String?) {
        globalInitLock.withLock { initialized in
            guard !initialized else { return }
            initialized = true
            // Prevent native WebRTC logs from printing SDP, candidates, or ICE credentials.
            LKRTCSetMinDebugLogLevel(.none)
            let effective = fieldTrials ?? defaultFieldTrials
            if !effective.isEmpty {
                precondition(!effective.contains("UseNWPathMonitor"), "Never enable WebRTC-Network-UseNWPathMonitor")
                LKRTCPeerConnectionFactory.configureFieldTrials(effective)
            }
        }
    }

    /// WebRTC transport tuning parameters.
    internal struct PeerTuningOptions: Equatable, Sendable {
        var iceCheckMinIntervalMs: Int = 2
        var iceCheckIntervalStrongConnectivityMs: Int? = 250
        var iceCheckIntervalWeakConnectivityMs: Int? = 25
        var enableSctpSnap: Bool = true
        var fieldTrials: String? = nil

        static let production = PeerTuningOptions()
        static let baseline = PeerTuningOptions(
            iceCheckMinIntervalMs: 2,
            iceCheckIntervalStrongConnectivityMs: nil,
            iceCheckIntervalWeakConnectivityMs: nil,
            enableSctpSnap: false,
            fieldTrials: ""
        )
    }

    /// Creates an isolated `LKRTCPeerConnectionFactory` bound to `audioDevice` and configures
    /// the boundary allocator options BEFORE any peer connection is created.
    ///
    /// Never enables `WebRTC-Network-UseNWPathMonitor`.
    public static func makeFactory(audioDevice: any LKRTCAudioDevice) -> LKRTCPeerConnectionFactory {
        makeFactory(audioDevice: audioDevice, fieldTrials: nil)
    }

    internal static func makeFactory(
        audioDevice: any LKRTCAudioDevice,
        fieldTrials: String?
    ) -> LKRTCPeerConnectionFactory {
        ensureGlobalInitialized(fieldTrials: fieldTrials)
        let factory = LKRTCPeerConnectionFactory(
            encoderFactory: nil,
            decoderFactory: nil,
            audioDevice: audioDevice
        )
        factory.setOptions(makeFactoryOptions())
        return factory
    }

    /// Network allocator options (Tailscale VPN only):
    /// ignore Wi-Fi, cellular, Ethernet, and loopback; keep VPN (utun / Tailscale) enabled.
    public static func makeFactoryOptions() -> LKRTCPeerConnectionFactoryOptions {
        let options = LKRTCPeerConnectionFactoryOptions()
        options.disableEncryption = false
        options.disableNetworkMonitor = false
        options.ignoreLoopbackNetworkAdapter = true
        options.ignoreVPNNetworkAdapter = false
        options.ignoreCellularNetworkAdapter = true
        options.ignoreWiFiNetworkAdapter = true
        options.ignoreEthernetNetworkAdapter = true
        return options
    }

    /// Builds a fresh per-link `LKRTCConfiguration` with a newly generated ECDSA certificate,
    /// empty ICE servers, unified plan, maxBundle, require rtcp-mux, no TCP candidates,
    /// no link-local, no any-address gathering, tuned ICE/SCTP intervals,
    /// and configured RTCP audio report interval.
    public static func makePeerConfiguration(
        opus: OpusConfiguration = .production
    ) throws -> LKRTCConfiguration {
        try makePeerConfiguration(opus: opus, tuning: .production)
    }

    internal static func makePeerConfiguration(
        opus: OpusConfiguration,
        tuning: PeerTuningOptions
    ) throws -> LKRTCConfiguration {
        guard let certificate = LKRTCCertificate.generate(withParams: ["name": "ECDSA"]) else {
            throw SignalFailure.internalError
        }
        let config = LKRTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.iceServers = []
        config.iceTransportPolicy = .all
        config.bundlePolicy = .maxBundle
        config.rtcpMuxPolicy = .require
        config.tcpCandidatePolicy = .disabled
        config.continualGatheringPolicy = .gatherOnce
        config.disableLinkLocalNetworks = true
        config.enableIceGatheringOnAnyAddressPorts = false
        config.maxIPv6Networks = 0
        config.iceCheckMinInterval = NSNumber(value: tuning.iceCheckMinIntervalMs)
        if let strongMs = tuning.iceCheckIntervalStrongConnectivityMs {
            config.iceCheckIntervalStrongConnectivity = NSNumber(value: strongMs)
        }
        if let weakMs = tuning.iceCheckIntervalWeakConnectivityMs {
            config.iceCheckIntervalWeakConnectivity = NSNumber(value: weakMs)
        }
        config.enableSctpSnap = tuning.enableSctpSnap
        config.rtcpAudioReportIntervalMs = Int32(opus.rtcpAudioReportIntervalMs)
        config.keyType = .ECDSA
        config.certificate = certificate
        return config
    }

    /// Standard audio source constraints disabling WebRTC's software AEC/AGC/NS/HPF
    /// so iPad audio processing stays solely under app ownership.
    public static func makeRawAudioSourceConstraints() -> LKRTCMediaConstraints {
        LKRTCMediaConstraints(
            mandatoryConstraints: [
                "googEchoCancellation": "false",
                "googAutoGainControl": "false",
                "googNoiseSuppression": "false",
                "googHighpassFilter": "false",
            ],
            optionalConstraints: nil
        )
    }

    public static func makeEmptyConstraints() -> LKRTCMediaConstraints {
        LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
    }

    /// Creates the wire-protocol reliable, ordered, in-band `ctl` data channel configuration with empty protocol.
    public static func makeControlChannelConfiguration() -> LKRTCDataChannelConfiguration {
        let config = LKRTCDataChannelConfiguration()
        config.isOrdered = true
        config.maxRetransmits = -1
        config.maxPacketLifeTime = -1
        config.isNegotiated = false
        config.protocol = ""
        return config
    }
}
