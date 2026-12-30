// SPDX-License-Identifier: MIT

import Foundation
import MicLinkCore
import os
import XCTest
@testable import MicLinkSignaling

/// 20,000-interleaving deterministic concurrency and suspension-point stress suite exercising
/// `SignalingListener`, `CoreServerSignalingCodec`, `CoreCredentialExecutor`, `PairingInitiator`,
/// and `SessionInitiator` across connect, pair steps, offers, answers/rejects, disconnects,
/// evictions, revocations, credential replacement, reconcile, stop, and restart.
final class SignalingStressTests: XCTestCase {
    private static let totalInterleavings = 20_000
    private static let shardCount = 4
    private static let baseSeed: UInt64 = 0x516A_1106_2026_0001

    private static let serverIP = "100.64.0.1"
    private static let peerIPs = ["100.64.0.20", "100.64.0.21", "100.64.0.22"]
    private static let serverIndex: UInt32 = 11
    private static let clientIndex: UInt32 = 12
    private static let basePort: UInt16 = 47_611

    private static let idR = DeviceID(bytes: Array(0x50...0x5F))!
    private static let deviceIDs: [DeviceID] = [
        DeviceID(bytes: Array(0x40...0x4F))!,
        DeviceID(bytes: Array(0x60...0x6F))!,
    ]

    func testTwentyThousandRandomInterleavingsHoldAllSignalingInvariants() async throws {
        let perShard = Self.totalInterleavings / Self.shardCount
        precondition(perShard * Self.shardCount == Self.totalInterleavings)

        let failures = OSAllocatedUnfairLock(initialState: [String]())
        let completedCount = OSAllocatedUnfairLock(initialState: 0)

        await withTaskGroup(of: Void.self) { group in
            for shard in 0..<Self.shardCount {
                let startIdx = shard * perShard
                let endIdx = startIdx + perShard
                group.addTask {
                    for iter in startIdx..<endIdx {
                        if !failures.withLock({ $0.isEmpty }) {
                            return
                        }
                        if let failure = await Self.runSingleInterleaving(index: iter) {
                            failures.withLock { list in
                                if list.count < 5 {
                                    list.append("Interleaving #\(iter) failed: \(failure)")
                                }
                            }
                            return
                        }
                        completedCount.withLock { $0 += 1 }
                    }
                }
            }
        }

        let recordedFailures = failures.withLock { $0 }
        if !recordedFailures.isEmpty {
            XCTFail(recordedFailures.joined(separator: "\n"))
        }
        let totalDone = completedCount.withLock { $0 }
        XCTAssertEqual(totalDone, Self.totalInterleavings, "Expected all \(Self.totalInterleavings) interleavings to complete")
    }

    // MARK: - Single Deterministic Interleaving

    private static func runSingleInterleaving(index: Int) async -> String? {
        var rng = SplitMix64(seed: baseSeed ^ (UInt64(index) &* 0x9E37_79B9_7F4A_7C15))
        let clock = StressSignalingClock(startMs: 1_000)
        let tracker = StressDescriptorTracker()
        let ledger = StressTicketLedger()

        let initialKey = makeDeterministicKey(seed: rng.next())
        let initialRev = makeDeterministicUUID(&rng)
        let initialDevID = deviceIDs[Int(rng.next() % UInt64(deviceIDs.count))]
        let initialRec = PeerRecord(id: initialDevID, revision: initialRev, name: "iPad0", key: initialKey, endpoint: nil)!
        let startPaired = (rng.next() & 1) == 0

        let serverStore = InMemoryPairingStore(active: startPaired ? [initialRec] : [])
        var knownRecords: [UUID: PeerRecord] = startPaired ? [initialRev: initialRec] : [:]
        var seenRevisions: Set<UUID> = startPaired ? [initialRev] : []

        // In ~50% of runs, inject an adversarial `newRevision` generator that tries to reuse
        // previously observed revisions on its first 1..2 calls before yielding a fresh UUID,
        // proving `replaceCredential` / `RevisionAllocator` NEVER reuses a revision.
        let useAdversarialRevisions = (rng.next() & 1) == 0
        let advSeed = rng.next()
        let advState = OSAllocatedUnfairLock(initialState: (rng: SplitMix64(seed: advSeed), reusedCount: 0, lastGiven: initialRev))
        let revisionGenerator: @Sendable () -> UUID = {
            advState.withLock { s in
                if useAdversarialRevisions && s.reusedCount < 2 {
                    s.reusedCount += 1
                    return s.lastGiven
                }
                s.reusedCount = 0
                let fresh = Self.makeDeterministicUUID(&s.rng)
                s.lastGiven = fresh
                return fresh
            }
        }

        let credEventEpoch = OSAllocatedUnfairLock(initialState: 0)
        let executor = CoreCredentialExecutor(
            localID: idR,
            localName: "MacStress",
            store: serverStore,
            clock: clock,
            newRevision: revisionGenerator,
            callbacks: CoreServerCallbacks(
                onStagedPending: { _, _, _ in
                    credEventEpoch.withLock { $0 += 1 }
                },
                onPromoted: { _, _ in
                    credEventEpoch.withLock { $0 += 1 }
                },
                onForgot: { _, _, _ in
                    credEventEpoch.withLock { $0 += 1 }
                },
                onCredentialChanged: { _, _ in
                    credEventEpoch.withLock { $0 += 1 }
                }
            )
        )

        let proxy = StressAuthorityProxy(inner: executor)
        let stressCodec = StressControlledServerCodec(
            inner: CoreServerSignalingCodec(executor: executor),
            proxy: proxy
        )

        let initialPeers = Set(peerIPs)
        let initialIdentity = TailscaleIdentity(selfAddress: serverIP, peerAddresses: initialPeers)!
        let idProvider = StressIdentityProvider(initial: .success(initialIdentity))
        let ifaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: serverIndex, address: serverIP),
        ])
        let listenerFactory = StressTransportListenerFactory(tracker: tracker)

        // Track monotonic onStateChange tokens and published listening tokens: no superseded older reconcile
        // may EVER report after a newer one, and discarded startups must never publish `.listening`.
        let stateTokenTracker = OSAllocatedUnfairLock(initialState: (lastToken: UInt64(0), violation: Optional<String>.none, listeningTokens: Set<UInt64>()))
        let listenerFailedCount = OSAllocatedUnfairLock(initialState: 0)

        let listener = SignalingListener(
            configuration: SignalingListenerConfiguration(
                maxPendingConnections: Timing.maxPendingConnections,
                maxPendingConnectionsPerSource: Timing.maxPendingConnectionsPerSource,
                frameWaitTimeoutMs: 5_000,
                listenerStartupTimeoutMs: 5_000
            ),
            codec: stressCodec,
            identityProvider: idProvider,
            interfaceProvider: ifaceProvider,
            listenerFactory: listenerFactory,
            clock: clock,
            callbacks: SignalingListenerCallbacks(
                onStateChange: { token, state, _ in
                    stateTokenTracker.withLock { s in
                        if token < s.lastToken && s.violation == nil {
                            s.violation = "Superseded reconcile reported stale token \(token) after \(s.lastToken) (state=\(state))"
                        } else if token > s.lastToken {
                            s.lastToken = token
                        }
                        if case .listening = state {
                            s.listeningTokens.insert(token)
                        }
                    }
                },
                onListenerFailed: { _ in
                    listenerFailedCount.withLock { $0 += 1 }
                },
                onOffer: { linkID, ticket, _, revision, session, boundary, _ in
                    ledger.recordOffer(
                        linkID: linkID,
                        ticket: ticket,
                        session: session,
                        revision: revision,
                        remoteIP: boundary.remoteAddress
                    )
                },
                onTicketCancelled: { linkID, ticket in
                    ledger.recordCancelled(linkID: linkID, ticket: ticket)
                },
                onReplied: { linkID, ticket, _ in
                    ledger.recordReplied(linkID: linkID, ticket: ticket)
                }
            )
        )

        var nextToken: UInt64 = 1
        var currentPort: UInt16 = basePort
        var allowedPeers: Set<String> = initialPeers
        var backgroundTasks: [Task<Void, Never>] = []
        var activeConnections: [StressPair] = []
        var activePairingCode: PairingCode?
        var opTrace: [String] = []

        // Start listening initially in ~85% of interleavings (remaining ~15% start from stopped!).
        if rng.next() % 100 < 85 {
            opTrace.append("init-listen(\(currentPort))")
            _ = await listener.reconcile(token: nextToken, port: currentPort)
            nextToken &+= 1
        }

        // Choose a randomized scenario mix (0..<9) covering Offer races, pairing revocations,
        // overlapping reconciles across all await boundaries, pending promotion revocation,
        // credential replacement during a held Offer, server network errors, client staggered-connect errors
        // staggered-connect network errors (including vanished-interface ENXIO), startup interrupted
        // by executor.stop() or runtime failure while transport.start() is suspended, and mixed runs.
        let scenario = Int(rng.next() % 9)
        opTrace.append("scenario(\(scenario))")

        switch scenario {
        case 0:
            // Race: Offer accepted with suspension right BEFORE or AFTER acceptOfferOnAuthority
            // interleaved with disconnect / eviction / revocation / replacement / closeConnection / rebind / stop!
            if await ensureListening(listener, token: &nextToken, port: currentPort, idProvider: idProvider, allowedPeers: &allowedPeers),
               let activeRec = activePeerRecord(from: serverStore, known: knownRecords),
               let peerIP = allowedPeers.first,
               let transport = listenerFactory.latestActiveListener()
            {
                let pauseAfter = (rng.next() & 1) == 0
                let gate = StressGate()
                if pauseAfter {
                    stressCodec.armAfterAcceptOfferGate(gate)
                } else {
                    stressCodec.armBeforeFrameGate(frameType: FrameType.offer.rawValue, gate: gate)
                }

                let pair = makeStressPair(tracker: tracker, peerIP: peerIP, holdServerFinalWrite: (rng.next() & 1) == 0)
                activeConnections.append(pair)
                let offerSeed = rng.next()
                let offerTask = Task {
                    await driveClientSessionToOffer(
                        pair: pair,
                        transport: transport,
                        record: activeRec,
                        clock: clock,
                        seed: offerSeed
                    )
                }
                backgroundTasks.append(offerTask)

                // Wait until the Offer hits our exact controlled suspension gate (or connection ended early).
                let hitGate = await gate.waitUntilEntered(orDone: { pair.server.isClosedSnapshot })
                if hitGate {
                    // Run 1..2 competing disruptive operations DURING the suspension window!
                    let disruptor = Int(rng.next() % 7)
                    switch disruptor {
                    case 0:
                        // Client disconnect during offer window
                        pair.client.close()
                    case 1:
                        // Peer eviction during offer window
                        await executor.evictPeer(peerIP)
                        allowedPeers.remove(peerIP)
                        await idProvider.setDefault(.success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: allowedPeers)!))
                    case 2:
                        // Revoke active credential during offer window
                        _ = try? await executor.revokeDevice(revision: activeRec.revision)
                    case 3:
                        // Replace active credential during offer window
                        let fresh = makeFreshRecord(&rng)
                        if let freshRev = try? await executor.replaceCredential(id: fresh.id, name: fresh.name, key: fresh.key) {
                            if !seenRevisions.insert(freshRev).inserted {
                                await cleanupAfterInterleaving(
                                    listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                                    idProvider: idProvider, listenerFactory: listenerFactory,
                                    backgroundTasks: backgroundTasks, activeConnections: activeConnections
                                )
                                return "Revision reuse violated in scenario 0: \(freshRev)"
                            }
                            knownRecords[freshRev] = PeerRecord(id: fresh.id, revision: freshRev, name: fresh.name, key: fresh.key, endpoint: nil)!
                        }
                    case 4:
                        // Scoped closeConnection during offer window
                        await listener.closeConnection(pair.server.connectionID)
                    case 5:
                        // Listener rebind during offer window
                        currentPort = (currentPort == basePort) ? (basePort + 1) : basePort
                        _ = await listener.reconcile(token: nextToken, port: currentPort)
                        nextToken &+= 1
                    default:
                        // Listener stop during offer window
                        await listener.stop(token: nextToken)
                        nextToken &+= 1
                    }
                    gate.release()
                } else {
                    gate.release()
                }
                await offerTask.value
            }

        case 1:
            // Race: Pairing exchange paused BEFORE PairConfirmI OR BEFORE PairDone, then revoked by
            // closeConnection / evictPeer / revokeDevice / replaceCredential / cancelPairingCode / stop / rebind!
            // Asserts Invariant 2: NO credential change by the revoked exchange!
            if await ensureListening(listener, token: &nextToken, port: currentPort, idProvider: idProvider, allowedPeers: &allowedPeers),
               let peerIP = allowedPeers.first,
               let transport = listenerFactory.latestActiveListener()
            {
                let code = makeDeterministicPairingCode(&rng)
                activePairingCode = code
                _ = try? await executor.issuePairingCode(explicitCode: code)

                let pauseAtDone = (rng.next() & 1) == 0
                let gate = StressGate()
                let completedSignal = StressSignal()
                stressCodec.armBeforeFrameGate(
                    frameType: pauseAtDone ? FrameType.pairDone.rawValue : FrameType.pairConfirmI.rawValue,
                    gate: gate,
                    onCompleted: completedSignal
                )

                let pair = makeStressPair(tracker: tracker, peerIP: peerIP)
                activeConnections.append(pair)
                let pairPort = currentPort
                let pairTask = Task {
                    await driveClientPairing(
                        pair: pair,
                        transport: transport,
                        deviceID: deviceIDs[0],
                        code: code,
                        port: pairPort,
                        clock: clock
                    )
                }
                backgroundTasks.append(pairTask)

                let hitGate = await gate.waitUntilEntered(orDone: { pair.server.isClosedSnapshot })
                if hitGate {
                    // Revoke the pairing exchange using one of 6 revocation paths!
                    let revoker = Int(rng.next() % 6)
                    switch revoker {
                    case 0:
                        await listener.closeConnection(pair.server.connectionID)
                    case 1:
                        await executor.evictPeer(peerIP)
                        allowedPeers.remove(peerIP)
                        await idProvider.setDefault(.success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: allowedPeers)!))
                    case 2:
                        if let cur = try? await executor.credentialSummary().activeRevision {
                            _ = try? await executor.revokeDevice(revision: cur)
                        } else {
                            await executor.closeConnection(pair.server.connectionID)
                        }
                    case 3:
                        let fresh = makeFreshRecord(&rng)
                        if let freshRev = try? await executor.replaceCredential(id: fresh.id, name: fresh.name, key: fresh.key) {
                            if !seenRevisions.insert(freshRev).inserted {
                                await cleanupAfterInterleaving(
                                    listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                                    idProvider: idProvider, listenerFactory: listenerFactory,
                                    backgroundTasks: backgroundTasks, activeConnections: activeConnections
                                )
                                return "Revision reuse violated in scenario 1: \(freshRev)"
                            }
                            knownRecords[freshRev] = PeerRecord(id: fresh.id, revision: freshRev, name: fresh.name, key: fresh.key, endpoint: nil)!
                        }
                    case 4:
                        await listener.stop(token: nextToken)
                        nextToken &+= 1
                    default:
                        currentPort = (currentPort == basePort) ? (basePort + 1) : basePort
                        _ = await listener.reconcile(token: nextToken, port: currentPort)
                        nextToken &+= 1
                    }

                    // Snapshot credential store & callback counter IMMEDIATELY after revocation!
                    let snapBeforeRelease = try? serverStore.load()
                    let epochBeforeRelease = credEventEpoch.withLock { $0 }

                    // Release the revoked PairConfirmI or PairDone frame and wait until it
                    // ACTUALLY finishes running on the credential executor before checking Invariant 2!
                    gate.release()
                    await completedSignal.wait()
                    await pairTask.value

                    let snapAfterRelease = try? serverStore.load()
                    let epochAfterRelease = credEventEpoch.withLock { $0 }

                    if snapBeforeRelease?.active.map(\.revision) != snapAfterRelease?.active.map(\.revision)
                        || snapBeforeRelease?.pending?.revision != snapAfterRelease?.pending?.revision
                        || epochBeforeRelease != epochAfterRelease
                    {
                        await cleanupAfterInterleaving(
                            listener: listener,
                            executor: executor,
                            stressCodec: stressCodec,
                            proxy: proxy,
                            idProvider: idProvider,
                            listenerFactory: listenerFactory,
                            backgroundTasks: backgroundTasks,
                            activeConnections: activeConnections
                        )
                        return "Invariant 2 violated: revoked pairing exchange (pauseAtDone=\(pauseAtDone), revoker=\(revoker)) mutated credentials!"
                    }
                } else {
                    gate.release()
                    await pairTask.value
                }
            }

        case 2:
            // Race: Overlapping reconciles across ALL 7 await suspension boundaries
            // (`markListenerStopped`, `activateListener`, `currentIdentity`, `transportListener.start`,
            // `installIdentityFailure`, `isListenerActive`, `installReconcileIdentity`), verifying that
            // superseded older reconciles can NEITHER tear down NOR report over a newer reconcile!
            _ = await ensureListening(listener, token: &nextToken, port: currentPort, idProvider: idProvider, allowedPeers: &allowedPeers)
            let gate = StressGate()
            let pausePoint = Int(rng.next() % 7)
            let oldPort: UInt16?
            switch pausePoint {
            case 0:
                await proxy.armMarkListenerStoppedGate(gate)
                oldPort = (rng.next() & 1) == 0 ? nil : ((currentPort == basePort) ? (basePort + 1) : basePort)
            case 1:
                await proxy.armActivateListenerGate(gate)
                oldPort = (currentPort == basePort) ? (basePort + 1) : basePort
            case 2:
                await idProvider.armNextCallGate(gate)
                oldPort = (currentPort == basePort) ? (basePort + 1) : basePort
            case 3:
                listenerFactory.armNextStartGate(gate, succeedEvenIfStopped: (rng.next() & 1) == 0)
                oldPort = (currentPort == basePort) ? (basePort + 1) : basePort
            case 4:
                await idProvider.setDefault(.failure(TailscaleIdentityError.notRunning("overlap-fail")))
                await proxy.armInstallFailureGate(gate)
                oldPort = currentPort
            case 5:
                await proxy.armIsListenerActiveGate(gate)
                oldPort = currentPort
            default:
                await proxy.armInstallIdentityGate(gate)
                oldPort = (currentPort == basePort) ? (basePort + 1) : basePort
            }

            let tok1 = nextToken
            nextToken &+= 1
            let olderTask = Task {
                _ = await listener.reconcile(token: tok1, port: oldPort)
                gate.cancelWaitIfNeverEntered()
            }
            backgroundTasks.append(olderTask)

            // Wait until older reconcile hits our controlled suspension gate!
            _ = await gate.waitUntilEntered()

            // Restore healthy identity if pausePoint 4 failed it, then run 1..2 overlapping newer reconciles!
            allowedPeers = Set(peerIPs)
            await idProvider.setDefault(.success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: allowedPeers)!))

            let newerPort = basePort + 2
            let newerStopFirst = (rng.next() & 1) == 0
            if newerStopFirst {
                await listener.stop(token: nextToken)
                nextToken &+= 1
            }
            let expectNewerListening = (rng.next() % 4) != 0
            if expectNewerListening {
                currentPort = newerPort
                _ = await listener.reconcile(token: nextToken, port: currentPort)
                nextToken &+= 1
            }

            // Now release the older suspended reconcile/teardown/startup!
            gate.release()
            await olderTask.value

            if expectNewerListening {
                let afterOverlap = await listener.currentState
                if afterOverlap != .listening(address: serverIP, index: serverIndex, port: newerPort) {
                    await cleanupAfterInterleaving(
                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                        idProvider: idProvider, listenerFactory: listenerFactory,
                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                    )
                    return "Overlapping reconcile violation (pausePoint=\(pausePoint)): expected .listening(\(newerPort)), got \(afterOverlap)"
                }
            }

        case 3:
            // Race: Pending credential promotion via Offer revoked before Offer executes (Invariant 2)
            // OR racing Answer commit / reject / cancel / replaceCredential / revokeDevice!
            if await ensureListening(listener, token: &nextToken, port: currentPort, idProvider: idProvider, allowedPeers: &allowedPeers),
               let peerIP = allowedPeers.first,
               let transport = listenerFactory.latestActiveListener()
            {
                let code = makeDeterministicPairingCode(&rng)
                _ = try? await executor.issuePairingCode(explicitCode: code)
                let pairLoop = makeStressPair(tracker: tracker, peerIP: peerIP, dropClientFinalWrite: true)
                activeConnections.append(pairLoop)
                let pendingClientRec = await driveClientPairingReturningRecord(
                    pair: pairLoop,
                    transport: transport,
                    deviceID: deviceIDs[1],
                    code: code,
                    port: currentPort,
                    clock: clock
                )
                if let pendingClientRec {
                    // Pending is now staged on server! Start a session Offer under pending, paused right before Offer!
                    let gate = StressGate()
                    let completedSignal = StressSignal()
                    stressCodec.armBeforeFrameGate(
                        frameType: FrameType.offer.rawValue,
                        gate: gate,
                        onCompleted: completedSignal
                    )
                    let sessPair = makeStressPair(tracker: tracker, peerIP: peerIP)
                    activeConnections.append(sessPair)
                    let sessSeed = rng.next()
                    let sessTask = Task {
                        await driveClientSessionToOffer(
                            pair: sessPair,
                            transport: transport,
                            record: pendingClientRec,
                            clock: clock,
                            seed: sessSeed
                        )
                    }
                    backgroundTasks.append(sessTask)

                    let hit = await gate.waitUntilEntered(orDone: { sessPair.server.isClosedSnapshot })
                    if hit {
                        // Revoke this session exchange BEFORE Offer runs!
                        let revoker = Int(rng.next() % 3)
                        switch revoker {
                        case 0:
                            await listener.closeConnection(sessPair.server.connectionID)
                        case 1:
                            await executor.evictPeer(peerIP)
                            allowedPeers.remove(peerIP)
                            await idProvider.setDefault(.success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: allowedPeers)!))
                        default:
                            await listener.stop(token: nextToken)
                            nextToken &+= 1
                        }
                        let snapBefore = try? serverStore.load()
                        let epochBefore = credEventEpoch.withLock { $0 }
                        gate.release()
                        await completedSignal.wait()
                        await sessTask.value
                        let snapAfter = try? serverStore.load()
                        let epochAfter = credEventEpoch.withLock { $0 }

                        if snapBefore?.active.map(\.revision) != snapAfter?.active.map(\.revision)
                            || snapBefore?.pending?.revision != snapAfter?.pending?.revision
                            || epochBefore != epochAfter
                        {
                            await cleanupAfterInterleaving(
                                listener: listener,
                                executor: executor,
                                stressCodec: stressCodec,
                                proxy: proxy,
                                idProvider: idProvider,
                                listenerFactory: listenerFactory,
                                backgroundTasks: backgroundTasks,
                                activeConnections: activeConnections
                            )
                            return "Invariant 2 violated: revoked pending-promoting Offer exchange mutated credentials!"
                        }
                    } else {
                        gate.release()
                        await sessTask.value
                    }
                }
            }

        case 4:
            // Race: Credential replacement DURING a held Offer (both same DeviceID and different DeviceID),
            // verifying fresh never-reused revision, immediate held-ticket cancellation, and that
            // `commitAnswer` cannot commit or invoke its closure after replacement!
            if await ensureListening(listener, token: &nextToken, port: currentPort, idProvider: idProvider, allowedPeers: &allowedPeers),
               let peerIP = allowedPeers.first,
               let transport = listenerFactory.latestActiveListener()
            {
                // Ensure we have an active peer record to send a valid authenticated Offer.
                var activeRec = activePeerRecord(from: serverStore, known: knownRecords)
                if activeRec == nil {
                    let seedRec = makeFreshRecord(&rng)
                    if let seededRev = try? await executor.replaceCredential(id: seedRec.id, name: seedRec.name, key: seedRec.key) {
                        if !seenRevisions.insert(seededRev).inserted {
                            await cleanupAfterInterleaving(
                                listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                                idProvider: idProvider, listenerFactory: listenerFactory,
                                backgroundTasks: backgroundTasks, activeConnections: activeConnections
                            )
                            return "Revision reuse violated when seeding scenario 4: \(seededRev)"
                        }
                        let rec = PeerRecord(id: seedRec.id, revision: seededRev, name: seedRec.name, key: seedRec.key, endpoint: nil)!
                        knownRecords[seededRev] = rec
                        activeRec = rec
                    }
                }
                if let activeRec {
                    let pair = makeStressPair(tracker: tracker, peerIP: peerIP)
                    activeConnections.append(pair)
                    let offerSeed = rng.next()
                    await driveClientSessionToOffer(
                        pair: pair,
                        transport: transport,
                        record: activeRec,
                        clock: clock,
                        seed: offerSeed
                    )
                    let held = await waitUntil(maxYields: 300) {
                        await listener.pendingTicketCount >= 1
                    }
                    if held, let heldMeta = ledger.latestLiveTicket() {
                        let sameDeviceID = (rng.next() & 1) == 0
                        let nextDev = sameDeviceID ? activeRec.id : deviceIDs.first(where: { $0 != activeRec.id }) ?? activeRec.id
                        let nextKey = makeDeterministicKey(seed: rng.next())
                        let raceConcurrently = (rng.next() % 3) == 0

                        if raceConcurrently {
                            // Race replaceCredential against commitAnswer concurrently: Invariant 1
                            // guarantees at most one terminal event and commit closure never runs on dead ticket.
                            let replaceTask = Task { () -> Result<UUID, Error> in
                                do {
                                    return .success(try await executor.replaceCredential(id: nextDev, name: "iPadRace", key: nextKey))
                                } catch {
                                    return .failure(error)
                                }
                            }
                            let commitTask = Task {
                                _ = await listener.commitAnswer(
                                    linkID: heldMeta.linkID,
                                    ticket: heldMeta.ticket,
                                    session: heldMeta.session,
                                    sdp: Data("v=0\r\ns=race-ans\r\n".utf8)
                                ) { ctx in
                                    ledger.recordCommitClosure(ticket: ctx.ticket)
                                    return .commit
                                }
                            }
                            backgroundTasks.append(commitTask)
                            if case .success(let newRev) = await replaceTask.value {
                                if !seenRevisions.insert(newRev).inserted {
                                    await cleanupAfterInterleaving(
                                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                                        idProvider: idProvider, listenerFactory: listenerFactory,
                                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                                    )
                                    return "Revision reuse violated during concurrent held-Offer replacement: \(newRev)"
                                }
                                knownRecords[newRev] = PeerRecord(id: nextDev, revision: newRev, name: "iPadRace", key: nextKey, endpoint: nil)!
                            }
                            await commitTask.value
                        } else {
                            // Deterministic sequential check: replaceCredential MUST cancel the held Offer
                            // and return a brand-new revision; subsequent commitAnswer MUST fail without invoking commit!
                            if let newRev = try? await executor.replaceCredential(id: nextDev, name: "iPadRep", key: nextKey) {
                                if !seenRevisions.insert(newRev).inserted {
                                    await cleanupAfterInterleaving(
                                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                                        idProvider: idProvider, listenerFactory: listenerFactory,
                                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                                    )
                                    return "Revision reuse violated during held-Offer replacement: \(newRev)"
                                }
                                knownRecords[newRev] = PeerRecord(id: nextDev, revision: newRev, name: "iPadRep", key: nextKey, endpoint: nil)!

                                let remainingTickets = await listener.pendingTicketCount
                                let commitRan = OSAllocatedUnfairLock(initialState: false)
                                let commitRes = await listener.commitAnswer(
                                    linkID: heldMeta.linkID,
                                    ticket: heldMeta.ticket,
                                    session: heldMeta.session,
                                    sdp: Data("v=0\r\ns=stale-ans\r\n".utf8)
                                ) { _ in
                                    commitRan.withLock { $0 = true }
                                    return .commit
                                }
                                let didCommitRun = commitRan.withLock { $0 }
                                if remainingTickets != 0 || didCommitRun || (try? commitRes.get()) != nil {
                                    await cleanupAfterInterleaving(
                                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                                        idProvider: idProvider, listenerFactory: listenerFactory,
                                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                                    )
                                    return "Held Offer survived replaceCredential: remainingTickets=\(remainingTickets) commitRan=\(didCommitRun) commitRes=\(commitRes)"
                                }
                            }
                        }
                    }
                }
            }

        case 5:
            // Race: Server-side network errors — bind failure (EADDRINUSE / EADDRNOTAVAIL) + recovery,
            // live transport runtime failure during held Offer or idle, unsolicited trailing frame after Offer,
            // or final Answer write drop!
            let netSubcase = Int(rng.next() % 4)
            switch netSubcase {
            case 0:
                // Bind error followed by recovery reconcile on a clean port.
                let errPort = basePort + 3
                let err: SignalingBindError = (rng.next() & 1) == 0 ? .portInUse(errPort) : .failed("EADDRNOTAVAIL")
                listenerFactory.armNextBindError(err)
                let (st, _) = await listener.reconcile(token: nextToken, port: errPort)
                nextToken &+= 1
                let expectedFailure = (err == .portInUse(errPort)) ? (st == .portInUse(errPort)) : {
                    if case .unavailable = st { return true }
                    return false
                }()
                if !expectedFailure {
                    await cleanupAfterInterleaving(
                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                        idProvider: idProvider, listenerFactory: listenerFactory,
                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                    )
                    return "Bind error state mismatch: injected \(err), got \(st)"
                }
                // Recover on clean port
                currentPort = basePort
                _ = await listener.reconcile(token: nextToken, port: currentPort)
                nextToken &+= 1

            case 1:
                // Live runtime transport failure (optionally while an Offer ticket is held).
                if await ensureListening(listener, token: &nextToken, port: currentPort, idProvider: idProvider, allowedPeers: &allowedPeers),
                   let transport = listenerFactory.latestActiveListener()
                {
                    if let activeRec = activePeerRecord(from: serverStore, known: knownRecords),
                       let peerIP = allowedPeers.first
                    {
                        let pair = makeStressPair(tracker: tracker, peerIP: peerIP)
                        activeConnections.append(pair)
                        await driveClientSessionToOffer(pair: pair, transport: transport, record: activeRec, clock: clock, seed: rng.next())
                        _ = await waitUntil(maxYields: 200) { await listener.pendingTicketCount >= 1 }
                    }
                    let failedBefore = listenerFailedCount.withLock { $0 }
                    transport.injectRuntimeFailure("ENETDOWN")
                    let failedObserved = await waitUntil(maxYields: 300) {
                        guard listenerFailedCount.withLock({ $0 }) > failedBefore else { return false }
                        return await listener.pendingTicketCount == 0
                    }
                    if !failedObserved {
                        await cleanupAfterInterleaving(
                            listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                            idProvider: idProvider, listenerFactory: listenerFactory,
                            backgroundTasks: backgroundTasks, activeConnections: activeConnections
                        )
                        return "Live runtime failure did not notify onListenerFailed or clear held tickets"
                    }
                    if (rng.next() & 1) == 0 {
                        _ = await listener.reconcile(token: nextToken, port: currentPort)
                        nextToken &+= 1
                    }
                }

            case 2:
                // Unsolicited trailing frame sent while Offer ticket is held -> disconnect watch cancels ticket.
                if await ensureListening(listener, token: &nextToken, port: currentPort, idProvider: idProvider, allowedPeers: &allowedPeers),
                   let activeRec = activePeerRecord(from: serverStore, known: knownRecords),
                   let peerIP = allowedPeers.first,
                   let transport = listenerFactory.latestActiveListener()
                {
                    let pair = makeStressPair(tracker: tracker, peerIP: peerIP)
                    activeConnections.append(pair)
                    await driveClientSessionToOffer(pair: pair, transport: transport, record: activeRec, clock: clock, seed: rng.next())
                    if await waitUntil(maxYields: 250, { await listener.pendingTicketCount >= 1 }) {
                        pair.client.injectUnsolicitedFrameToPeer(WireFrame(type: .rejectPlain, body: Data([9])))
                        let cleared = await waitUntil(maxYields: 250) { await listener.pendingTicketCount == 0 }
                        if !cleared {
                            await cleanupAfterInterleaving(
                                listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                                idProvider: idProvider, listenerFactory: listenerFactory,
                                backgroundTasks: backgroundTasks, activeConnections: activeConnections
                            )
                            return "Unsolicited trailing frame did not cancel held Offer ticket"
                        }
                    }
                }

            default:
                // Server final Answer write drops with network error -> ticket settles cleanly without leak.
                if await ensureListening(listener, token: &nextToken, port: currentPort, idProvider: idProvider, allowedPeers: &allowedPeers),
                   let activeRec = activePeerRecord(from: serverStore, known: knownRecords),
                   let peerIP = allowedPeers.first,
                   let transport = listenerFactory.latestActiveListener()
                {
                    let pair = makeStressPair(tracker: tracker, peerIP: peerIP, dropServerFinalWrite: true)
                    activeConnections.append(pair)
                    await driveClientSessionToOffer(pair: pair, transport: transport, record: activeRec, clock: clock, seed: rng.next())
                    if await waitUntil(maxYields: 250, { await listener.pendingTicketCount >= 1 }),
                       let held = ledger.latestLiveTicket()
                    {
                        let res = await listener.commitAnswer(
                            linkID: held.linkID,
                            ticket: held.ticket,
                            session: held.session,
                            sdp: Data("v=0\r\ns=drop-ans\r\n".utf8)
                        ) { ctx in
                            ledger.recordCommitClosure(ticket: ctx.ticket)
                            return .commit
                        }
                        if case .success = res {
                            await cleanupAfterInterleaving(
                                listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                                idProvider: idProvider, listenerFactory: listenerFactory,
                                backgroundTasks: backgroundTasks, activeConnections: activeConnections
                            )
                            return "Expected final Answer write drop to return failure, got .success"
                        }
                    }
                }
            }

        case 6:
            // Client staggered-connect network errors on VirtualSignalingClock:
            // ECONNREFUSED vs transient EHOSTUNREACH/ENETUNREACH/ENETDOWN/EADDRNOTAVAIL/ETIMEDOUT,
            // vanished-interface ENXIO, socket creation throws, missing Tailscale address recovery
            // at 1.0/1.9/2.3s, async descriptor close confirmation, and <=3 really-open sockets invariant.
            if let clientFailure = await runClientNetworkErrorInterleaving(&rng) {
                await cleanupAfterInterleaving(
                    listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                    idProvider: idProvider, listenerFactory: listenerFactory,
                    backgroundTasks: backgroundTasks, activeConnections: activeConnections
                )
                return "Client network error invariant violated: \(clientFailure)"
            }

        case 7:
            // Race: `executor.stop()` OR runtime failure while `transport.start()` is suspended,
            // followed by `transport.start()` completing with `.success(())` (opening its socket).
            // Startup completion MUST discard silently (never publish `.listening`) and close its socket.
            allowedPeers = Set(peerIPs)
            await idProvider.setDefault(.success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: allowedPeers)!))
            let startPort: UInt16 = (currentPort == basePort) ? (basePort + 1) : basePort
            currentPort = startPort
            let gate = StressGate()
            listenerFactory.armNextStartGate(gate, succeedEvenIfStopped: true)
            let startToken = nextToken
            nextToken &+= 1
            let startTask = Task {
                let res = await listener.reconcile(token: startToken, port: startPort)
                gate.cancelWaitIfNeverEntered()
                return res
            }

            if await gate.waitUntilEntered(), let startingTransport = listenerFactory.latestCreatedListener() {
                let useRuntimeFailure = (rng.next() & 1) == 0
                if useRuntimeFailure {
                    let failedBefore = listenerFailedCount.withLock { $0 }
                    startingTransport.injectRuntimeFailure("ENETDOWN-during-start")
                    _ = await waitUntil(maxYields: 300) {
                        listenerFailedCount.withLock { $0 } > failedBefore
                    }
                } else {
                    await executor.stop(
                        invalidateIdentity: (rng.next() & 1) == 0,
                        notifyTicketCancellation: (rng.next() & 1) == 0
                    )
                    if (rng.next() & 1) == 0 {
                        await settleListenerTasks()
                    }
                }

                gate.release()
                let (returnedState, _) = await startTask.value
                await settleListenerTasks()

                let publishedListening = stateTokenTracker.withLock { $0.listeningTokens.contains(startToken) }
                let afterState = await listener.currentState
                let stillOpen = startingTransport.isDescriptorOpen
                let isReturnedListening: Bool = {
                    if case .listening = returnedState { return true }
                    return false
                }()
                let isAfterListening: Bool = {
                    if case .listening = afterState { return true }
                    return false
                }()
                if publishedListening || isReturnedListening || isAfterListening || stillOpen {
                    await cleanupAfterInterleaving(
                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                        idProvider: idProvider, listenerFactory: listenerFactory,
                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                    )
                    return "Startup interruption invariant violated (runtimeFailure=\(useRuntimeFailure)): publishedListening=\(publishedListening) returned=\(returnedState) after=\(afterState) descriptorOpen=\(stillOpen)"
                }
            } else {
                gate.release()
                _ = await startTask.value
            }

        default:
            // Mixed random multi-step interleaving of connect, pair, offer, answer, reject,
            // disconnect, eviction, revocation, replacement, reconcile, stop, restart!
            break
        }

        // Run 2..5 randomized follow-up operations covering all 11 operation types!
        let opCount = 2 + Int(rng.next() % 4)
        for opIdx in 0..<opCount {
            let op = Int(rng.next() % 11)
            opTrace.append("op\(opIdx)=\(op)")
            switch op {
            case 0: // connect (unframed or abrupt EOF / quota pressure)
                if let transport = listenerFactory.latestActiveListener() {
                    let ip = peerIPs[Int(rng.next() % UInt64(peerIPs.count))]
                    let pair = makeStressPair(tracker: tracker, peerIP: ip)
                    activeConnections.append(pair)
                    transport.accept(pair.server)
                    if (rng.next() & 1) == 0 {
                        pair.client.close()
                    }
                }

            case 1: // pair step (full pairing or issue/cancel code)
                if (rng.next() % 3) == 0 {
                    await executor.cancelPairingCode()
                    activePairingCode = nil
                } else if let transport = listenerFactory.latestActiveListener(),
                          let peerIP = allowedPeers.first
                {
                    let code = makeDeterministicPairingCode(&rng)
                    activePairingCode = code
                    _ = try? await executor.issuePairingCode(explicitCode: code)
                    let pair = makeStressPair(tracker: tracker, peerIP: peerIP)
                    activeConnections.append(pair)
                    if let paired = await driveClientPairingReturningRecord(
                        pair: pair,
                        transport: transport,
                        deviceID: deviceIDs[Int(rng.next() % UInt64(deviceIDs.count))],
                        code: code,
                        port: currentPort,
                        clock: clock
                    ) {
                        if let serverActive = try? serverStore.load().active.first {
                            knownRecords[serverActive.revision] = serverActive
                        } else {
                            knownRecords[paired.revision] = paired
                        }
                    }
                }

            case 2: // offer
                if let transport = listenerFactory.latestActiveListener(),
                   let activeRec = activePeerRecord(from: serverStore, known: knownRecords),
                   let peerIP = allowedPeers.first
                {
                    let pair = makeStressPair(tracker: tracker, peerIP: peerIP, holdServerFinalWrite: (rng.next() % 4 == 0))
                    activeConnections.append(pair)
                    let offerSeed = rng.next()
                    let t = Task {
                        await driveClientSessionToOffer(
                            pair: pair,
                            transport: transport,
                            record: activeRec,
                            clock: clock,
                            seed: offerSeed
                        )
                    }
                    backgroundTasks.append(t)
                    await t.value
                }

            case 3: // answer / reject / cancelTicket on any live ticket (or stale ticket!)
                if let target = ledger.pickAnyTicket(&rng) {
                    let choice = Int(rng.next() % 4)
                    switch choice {
                    case 0:
                        // Spawn commitAnswer asynchronously so held final writes can race with
                        // subsequent revoke/replace/evict/stop operations without self-deadlocking!
                        let commitTask = Task {
                            _ = await listener.commitAnswer(
                                linkID: target.linkID,
                                ticket: target.ticket,
                                session: target.session,
                                sdp: Data("v=0\r\ns=stress-ans\r\n".utf8)
                            ) { ctx in
                                ledger.recordCommitClosure(ticket: ctx.ticket)
                                return .commit
                            }
                        }
                        backgroundTasks.append(commitTask)
                        await Task.yield()
                    case 1:
                        let refuseTask = Task {
                            _ = await listener.commitAnswer(
                                linkID: target.linkID,
                                ticket: target.ticket,
                                session: target.session,
                                sdp: Data("v=0\r\ns=stress-ref\r\n".utf8)
                            ) { ctx in
                                ledger.recordCommitClosure(ticket: ctx.ticket)
                                return .refuse(reply: .busy, failure: .busy)
                            }
                        }
                        backgroundTasks.append(refuseTask)
                        await Task.yield()
                    case 2:
                        let replies: [NonAnswerReply] = [.busy, .noCandidate, .internalError, .notRecognised, .close]
                        let chosen = replies[Int(rng.next() % UInt64(replies.count))]
                        let rejectTask = Task {
                            _ = await listener.reject(
                                linkID: target.linkID,
                                ticket: target.ticket,
                                session: target.session,
                                reply: chosen
                            )
                        }
                        backgroundTasks.append(rejectTask)
                        await Task.yield()
                    default:
                        if await listener.cancelTicket(target.ticket) {
                            ledger.recordReceiverCancelled(ticket: target.ticket)
                        }
                    }
                }

            case 4: // disconnect
                if !activeConnections.isEmpty {
                    let pair = activeConnections[Int(rng.next() % UInt64(activeConnections.count))]
                    pair.client.close()
                }

            case 5: // eviction
                let ip = peerIPs[Int(rng.next() % UInt64(peerIPs.count))]
                if (rng.next() & 1) == 0 {
                    await executor.evictPeer(ip)
                    allowedPeers.remove(ip)
                    await idProvider.setDefault(.success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: allowedPeers)!))
                } else {
                    allowedPeers.remove(ip)
                    await idProvider.setDefault(.success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: allowedPeers)!))
                    _ = await listener.reconcile(token: nextToken, port: currentPort)
                    nextToken &+= 1
                }

            case 6: // revocation
                if let rev = (try? await executor.credentialSummary().activeRevision) ?? knownRecords.keys.first {
                    _ = try? await executor.revokeDevice(revision: rev)
                }

            case 7: // replacement
                let fresh = makeFreshRecord(&rng)
                if let freshRev = try? await executor.replaceCredential(id: fresh.id, name: fresh.name, key: fresh.key) {
                    if !seenRevisions.insert(freshRev).inserted {
                        await cleanupAfterInterleaving(
                            listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                            idProvider: idProvider, listenerFactory: listenerFactory,
                            backgroundTasks: backgroundTasks, activeConnections: activeConnections
                        )
                        return "Revision reuse violated in follow-up op 7: \(freshRev)"
                    }
                    knownRecords[freshRev] = PeerRecord(id: fresh.id, revision: freshRev, name: fresh.name, key: fresh.key, endpoint: nil)!
                }

            case 8: // reconcile (same port, new port, or identity failure)
                let mode = Int(rng.next() % 3)
                switch mode {
                case 0:
                    allowedPeers = Set(peerIPs)
                    await idProvider.setDefault(.success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: allowedPeers)!))
                    _ = await listener.reconcile(token: nextToken, port: currentPort)
                case 1:
                    currentPort = basePort + UInt16(rng.next() % 4)
                    allowedPeers = Set(peerIPs)
                    await idProvider.setDefault(.success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: allowedPeers)!))
                    _ = await listener.reconcile(token: nextToken, port: currentPort)
                default:
                    await idProvider.setDefault(.failure(TailscaleIdentityError.notRunning("stress-offline")))
                    _ = await listener.reconcile(token: nextToken, port: currentPort)
                }
                nextToken &+= 1

            case 9: // stop
                if (rng.next() & 1) == 0 {
                    await listener.stop(token: nextToken)
                    nextToken &+= 1
                } else {
                    await executor.stop(invalidateIdentity: true, notifyTicketCancellation: true)
                }

            default: // restart
                allowedPeers = Set(peerIPs)
                await idProvider.setDefault(.success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: allowedPeers)!))
                currentPort = basePort + UInt16(rng.next() % 3)
                _ = await listener.reconcile(token: nextToken, port: currentPort)
                nextToken &+= 1
            }
        }

        // Wait for any background tasks spawned during the scenario before checking end-of-interleaving invariants.
        // Release held final writes FIRST so any in-flight commitAnswer/reject write waiter completes cleanly!
        stressCodec.releaseAllGates()
        await proxy.releaseAllGates()
        await idProvider.releaseAllGates()
        listenerFactory.releaseAllGates()
        for p in activeConnections {
            p.server.releaseHeldFinalWriteIfAny()
        }
        for t in backgroundTasks {
            await t.value
        }

        // Let any asynchronous authority-stopped handler settle before inspecting final listener state.
        await settleListenerTasks()

        // INVARIANT 3: A listener that says `.listening` MUST accept a connection!
        let currentState = await listener.currentState
        if case .listening(let listenAddr, let listenIdx, let listenPort) = currentState {
            guard listenAddr == serverIP, listenIdx == serverIndex else {
                await cleanupAfterInterleaving(
                    listener: listener,
                    executor: executor,
                    stressCodec: stressCodec,
                    proxy: proxy,
                    idProvider: idProvider,
                    listenerFactory: listenerFactory,
                    backgroundTasks: [],
                    activeConnections: activeConnections
                )
                return "Invariant 3 violated: listening state target mismatch \(currentState)"
            }
            guard let liveTransport = listenerFactory.latestActiveListener(forPort: listenPort),
                  !liveTransport.isStopped
            else {
                await cleanupAfterInterleaving(
                    listener: listener,
                    executor: executor,
                    stressCodec: stressCodec,
                    proxy: proxy,
                    idProvider: idProvider,
                    listenerFactory: listenerFactory,
                    backgroundTasks: [],
                    activeConnections: activeConnections
                )
                return "Invariant 3 violated: listener reports .listening(\(listenPort)) with no active unstopped transport"
            }

            // Ensure at least one allowed peer exists to probe acceptance (if all peers were evicted,
            // refresh allowed peers via a non-rebind reconcile or probe with an allowed peer).
            if let probeIP = allowedPeers.first {
                // Close prior test connections and wait for their per-source quota slots to drain
                // before probing whether the `.listening` listener accepts a fresh connection.
                for p in activeConnections {
                    p.client.close()
                }
                _ = await waitUntil(maxYields: 500) {
                    await listener.pendingConnectionCount == 0
                }

                let probePair = makeStressPair(tracker: tracker, peerIP: probeIP)
                activeConnections.append(probePair)
                liveTransport.accept(probePair.server)

                // Send a valid Hello frame and verify the listener accepted and responded (Challenge or RejectPlain)!
                let helloBody = makeHelloFrame(deviceID: deviceIDs[0], seed: rng.next())
                _ = await probePair.client.writeFrame(helloBody, isFinal: false, timeoutMs: 2_000)
                let reply = await probePair.client.readFrame(timeoutMs: 2_000)
                probePair.client.close()

                switch reply {
                case .success(let frame)
                    where frame.rawType == FrameType.challenge.rawValue
                        || frame.rawType == FrameType.rejectPlain.rawValue:
                    break
                default:
                    let pc = await listener.pendingConnectionCount
                    let pt = await listener.pendingTicketCount
                    let bValid = await listener.isBoundaryValid(LinkBoundary(local: serverIP, remote: probeIP, index: serverIndex))
                    let authID = await proxy.currentInstalledIdentity()
                    let transportWasStopped = liveTransport.isStopped
                    let transportsSnapshot = listenerFactory.debugSummary()
                    let probeWasClosed = probePair.server.isClosedSnapshot
                    await cleanupAfterInterleaving(
                        listener: listener,
                        executor: executor,
                        stressCodec: stressCodec,
                        proxy: proxy,
                        idProvider: idProvider,
                        listenerFactory: listenerFactory,
                        backgroundTasks: [],
                        activeConnections: activeConnections
                    )
                    return "Invariant 3 violated: listener reporting \(currentState) failed to accept probe connection (got \(reply); trace=\(opTrace.joined(separator: ",")) probeIP=\(probeIP) allowedPeers=\(allowedPeers) pendingConns=\(pc) pendingTickets=\(pt) boundaryValid=\(bValid) authPeers=\(String(describing: authID?.peerAddresses)) transportStopped=\(transportWasStopped) allTransports=\(transportsSnapshot) probeServerClosed=\(probeWasClosed))"
                }
            }
        }

        // INVARIANT 4: Stop everything and verify ALL descriptors, slots, tickets, and exchanges are returned!
        await cleanupAfterInterleaving(
            listener: listener,
            executor: executor,
            stressCodec: stressCodec,
            proxy: proxy,
            idProvider: idProvider,
            listenerFactory: listenerFactory,
            backgroundTasks: [],
            activeConnections: activeConnections
        )

        let settled = await waitUntil(maxYields: 500) {
            let pendingConns = await listener.pendingConnectionCount
            let pendingTix = await listener.pendingTicketCount
            let openEx = await executor.registeredOpenExchangeCount
            let pairEx = await executor.registeredPairingExchangeCount
            let activePair = await executor.activePairingExchangeID
            return pendingConns == 0
                && pendingTix == 0
                && openEx == 0
                && pairEx == 0
                && activePair == nil
                && tracker.openConnectionCount == 0
                && tracker.openListenerCount == 0
        }

        // INVARIANT 1: No event for a dead ticket!
        if let ledgerViolation = ledger.firstViolation {
            return "Invariant 1 violated: \(ledgerViolation)"
        }

        // INVARIANT 5: Monotonic reconcile state reporting (no superseded reconcile reported late)!
        if let tokenViolation = stateTokenTracker.withLock({ $0.violation }) {
            return "Reconcile token monotonicity violated: \(tokenViolation)"
        }

        if !settled {
            let st = await listener.currentState
            let pc = await listener.pendingConnectionCount
            let pt = await listener.pendingTicketCount
            let oe = await executor.registeredOpenExchangeCount
            let pe = await executor.registeredPairingExchangeCount
            let ap = await executor.activePairingExchangeID
            return "Invariant 4 violated after stop: state=\(st) pendingConns=\(pc) pendingTickets=\(pt) openEx=\(oe) pairEx=\(pe) activePair=\(String(describing: ap)) openDesc=\(tracker.openConnectionCount) openListeners=\(tracker.openListenerCount)"
        }

        let stoppedState = await listener.currentState
        if stoppedState != .stopped {
            return "Invariant 4 violated: expected .stopped after stop, got \(stoppedState)"
        }

        _ = activePairingCode
        return nil
    }

    // MARK: - Helpers

    private static func ensureListening(
        _ listener: SignalingListener,
        token: inout UInt64,
        port: UInt16,
        idProvider: StressIdentityProvider,
        allowedPeers: inout Set<String>
    ) async -> Bool {
        if allowedPeers.isEmpty {
            allowedPeers = Set(peerIPs)
            await idProvider.setDefault(.success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: allowedPeers)!))
        }
        if case .listening(_, _, let p) = await listener.currentState, p == port {
            return true
        }
        let (st, _) = await listener.reconcile(token: token, port: port)
        token &+= 1
        if case .listening = st { return true }
        return false
    }

    private static func cleanupAfterInterleaving(
        listener: SignalingListener,
        executor: CoreCredentialExecutor,
        stressCodec: StressControlledServerCodec,
        proxy: StressAuthorityProxy,
        idProvider: StressIdentityProvider,
        listenerFactory: StressTransportListenerFactory,
        backgroundTasks: [Task<Void, Never>],
        activeConnections: [StressPair]
    ) async {
        stressCodec.releaseAllGates()
        await proxy.releaseAllGates()
        await idProvider.releaseAllGates()
        listenerFactory.releaseAllGates()
        for pair in activeConnections {
            pair.client.close()
            pair.server.close()
        }
        await listener.stop()
        await executor.stop(invalidateIdentity: true, notifyTicketCancellation: false)
        for t in backgroundTasks {
            await t.value
        }
    }

    private static func settleListenerTasks() async {
        for _ in 0..<8 {
            await Task.yield()
        }
    }

    private static func waitUntil(maxYields: Int, _ predicate: () async -> Bool) async -> Bool {
        for _ in 0..<maxYields {
            if await predicate() {
                return true
            }
            await Task.yield()
        }
        return await predicate()
    }

    private static func activePeerRecord(
        from store: InMemoryPairingStore,
        known: [UUID: PeerRecord]
    ) -> PeerRecord? {
        guard let active = try? store.load().active.first else { return nil }
        return known[active.revision] ?? active
    }

    private static func makeFreshRecord(_ rng: inout SplitMix64) -> PeerRecord {
        let rev = makeDeterministicUUID(&rng)
        let dev = deviceIDs[Int(rng.next() % UInt64(deviceIDs.count))]
        let key = makeDeterministicKey(seed: rng.next())
        return PeerRecord(id: dev, revision: rev, name: "iPadR", key: key, endpoint: nil)!
    }

    private static func makeDeterministicKey(seed: UInt64) -> Data {
        var r = SplitMix64(seed: seed)
        var bytes = [UInt8]()
        bytes.reserveCapacity(32)
        for _ in 0..<4 {
            var v = r.next()
            for _ in 0..<8 {
                bytes.append(UInt8(truncatingIfNeeded: v))
                v >>= 8
            }
        }
        return Data(bytes)
    }

    private static func makeDeterministicUUID(_ rng: inout SplitMix64) -> UUID {
        let a = rng.next()
        let b = rng.next()
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 {
            bytes[i] = UInt8(truncatingIfNeeded: a >> (i * 8))
            bytes[8 + i] = UInt8(truncatingIfNeeded: b >> (i * 8))
        }
        // RFC 9562 UUIDv4 bits so SessionInitiator accepts it as a valid session ID.
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    private static func makeDeterministicPairingCode(_ rng: inout SplitMix64) -> PairingCode {
        let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
        var chars: [Character] = []
        chars.reserveCapacity(12)
        for _ in 0..<12 {
            chars.append(alphabet[Int(rng.next() % UInt64(alphabet.count))])
        }
        return try! PairingCode.parse(String(chars))
    }

    private static func makeHelloFrame(deviceID: DeviceID, seed: UInt64) -> WireFrame {
        var r = SplitMix64(seed: seed)
        var nonce = [UInt8](repeating: 0, count: 16)
        let a = r.next()
        let b = r.next()
        for i in 0..<8 {
            nonce[i] = UInt8(truncatingIfNeeded: a >> (i * 8))
            nonce[8 + i] = UInt8(truncatingIfNeeded: b >> (i * 8))
        }
        var body = Data()
        body.append(0x01)
        body.append(contentsOf: deviceID.bytes)
        body.append(contentsOf: nonce)
        return WireFrame(type: .hello, body: body)
    }

    private static func makeStressPair(
        tracker: StressDescriptorTracker,
        peerIP: String,
        dropClientFinalWrite: Bool = false,
        dropServerFinalWrite: Bool = false,
        holdServerFinalWrite: Bool = false
    ) -> StressPair {
        let clientBoundary = LinkBoundary(local: peerIP, remote: serverIP, index: clientIndex)
        let serverBoundary = LinkBoundary(local: serverIP, remote: peerIP, index: serverIndex)
        return StressPair(
            tracker: tracker,
            clientBoundary: clientBoundary,
            serverBoundary: serverBoundary,
            dropClientFinalWrite: dropClientFinalWrite,
            dropServerFinalWrite: dropServerFinalWrite,
            holdServerFinalWrite: holdServerFinalWrite
        )
    }

    private struct StressSocketCreateError: Error {}

    private static func runClientNetworkErrorInterleaving(_ rng: inout SplitMix64) async -> String? {
        let clientAddr = LocalInterfaceAddress(name: "utun4", index: clientIndex, address: peerIPs[0])
        let boundary = LinkBoundary(local: peerIPs[0], remote: serverIP, index: clientIndex)
        let challenge = WireFrame(type: .challenge, body: Data(repeating: 0x55, count: 32))
        let clock = VirtualSignalingClock()

        let classifyVanishedInterfaceOutcome: @Sendable () -> SignalingConnectResult = {
            #if os(macOS)
            if let err = BSDSocketHelpers.bindSocketToInterface(
                -1,
                interfaceIndex: 999_999,
                expectedInterfaceName: "utun4"
            ) {
                return BSDSocketHelpers.isTransientInterfaceBindError(err)
                    ? .transient(connectStarted: false, failure: .unavailable)
                    : .boundaryViolation
            }
            return .boundaryViolation
            #else
            return .transient(connectStarted: false, failure: .unavailable)
            #endif
        }

        let mode = Int(rng.next() % 5)
        let asyncCloseDelayMs = UInt64(rng.next() % 9) // 0..8 virtual ms async descriptor close
        let recoverThresholds: [UInt64] = [1_000, 1_900, 2_300]
        let recoverAtMs = recoverThresholds[Int(rng.next() % UInt64(recoverThresholds.count))]
        let startMissingIface = (mode == 2 || mode == 4) && ((rng.next() % 3) == 0)
        let interfaces = StubInterfaceProvider(startMissingIface ? [] : [clientAddr])
        if startMissingIface && mode == 2 {
            clock.schedule(at: recoverAtMs) {
                interfaces.setInterfaces([clientAddr])
            }
        } else if startMissingIface && mode == 4 && (rng.next() & 1) == 0 {
            clock.schedule(at: recoverAtMs) {
                interfaces.setInterfaces([clientAddr])
            }
        }

        let seed = rng.next()
        let planBox = OSAllocatedUnfairLock(initialState: SplitMix64(seed: seed))
        let startedCounts = OSAllocatedUnfairLock(initialState: (started: 0, refused: 0))
        let expectedSuccess = (mode == 2)

        let transport = VirtualNetworkTransport(clock: clock) { index, launchMs, onStart, onClose in
            let (roll, delayRoll, answerDelay) = planBox.withLock { r -> (UInt64, UInt64, UInt64) in
                (r.next(), r.next() % 120, 15 + (r.next() % 60))
            }

            switch mode {
            case 0:
                // All connects return explicit ECONNREFUSED (.refused).
                startedCounts.withLock { $0.started += 1; $0.refused += 1 }
                return VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: serverIP,
                    plan: .afterDelayConnect(delayRoll, .refused),
                    clock: clock,
                    asyncCloseDelayMs: asyncCloseDelayMs,
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )

            case 1:
                // Mixed network errors with no recovery: transient route/timeout errors, vanished
                // interface ENXIO, socket throws, and occasional ECONNREFUSED -> must NEVER report
                // `.boundaryViolation`, and must report `.unavailable` ONLY if >=3 started connects
                // were ALL refused; must keep <= 3 open.
                let kind = Int(roll % 6)
                if kind == 0 {
                    throw StressSocketCreateError()
                }
                let plan: VirtualConnectConnection.ConnectPlan
                switch kind {
                case 1:
                    startedCounts.withLock { $0.started += 1 }
                    plan = .afterDelayConnect(delayRoll, .transient(connectStarted: true, failure: .unavailable))
                case 2:
                    startedCounts.withLock { $0.started += 1 }
                    plan = .afterDelayConnect(delayRoll, .transient(connectStarted: true, failure: .timeout))
                case 3:
                    startedCounts.withLock { $0.started += 1 }
                    plan = .hangUntilClosed
                case 4:
                    plan = .immediateConnect(classifyVanishedInterfaceOutcome())
                default:
                    if index == 0 {
                        startedCounts.withLock { $0.started += 1 }
                        plan = .afterDelayConnect(delayRoll, .transient(connectStarted: true, failure: .unavailable))
                    } else {
                        startedCounts.withLock { $0.started += 1; $0.refused += 1 }
                        plan = .afterDelayConnect(delayRoll, .refused)
                    }
                }
                return VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: serverIP,
                    plan: plan,
                    clock: clock,
                    asyncCloseDelayMs: asyncCloseDelayMs,
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )

            case 2:
                // No route / transient error / vanished interface ENXIO / socket creation failure /
                // missing Tailscale address before `recoverAtMs` (1.0, 1.9, or 2.3 s), then server answers -> MUST SUCCEED.
                if launchMs < recoverAtMs {
                    let errKind = Int(roll % 4)
                    if errKind == 0 {
                        throw StressSocketCreateError()
                    } else if errKind == 1 {
                        startedCounts.withLock { $0.started += 1 }
                        return VirtualConnectConnection(
                            index: index,
                            remoteIPv4Hint: serverIP,
                            plan: .afterDelayConnect(min(delayRoll, 80), .transient(connectStarted: true, failure: .unavailable)),
                            clock: clock,
                            asyncCloseDelayMs: asyncCloseDelayMs,
                            onStartEntered: onStart,
                            onFirstClose: onClose
                        )
                    } else if errKind == 2 {
                        return VirtualConnectConnection(
                            index: index,
                            remoteIPv4Hint: serverIP,
                            plan: .immediateConnect(classifyVanishedInterfaceOutcome()),
                            clock: clock,
                            asyncCloseDelayMs: asyncCloseDelayMs,
                            onStartEntered: onStart,
                            onFirstClose: onClose
                        )
                    } else {
                        startedCounts.withLock { $0.started += 1 }
                        return VirtualConnectConnection(
                            index: index,
                            remoteIPv4Hint: serverIP,
                            plan: .hangUntilClosed,
                            clock: clock,
                            asyncCloseDelayMs: asyncCloseDelayMs,
                            onStartEntered: onStart,
                            onFirstClose: onClose
                        )
                    }
                }
                return VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: serverIP,
                    plan: .afterDelayMs(answerDelay, .success(boundary)),
                    clock: clock,
                    incomingFrames: [(delayMs: 15, result: .success(challenge))],
                    asyncCloseDelayMs: asyncCloseDelayMs,
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )

            case 3:
                // All hanging SYNs with async close delay (tests <=3 concurrent socket eviction invariant).
                startedCounts.withLock { $0.started += 1 }
                return VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: serverIP,
                    plan: .hangUntilClosed,
                    clock: clock,
                    asyncCloseDelayMs: max(1, asyncCloseDelayMs),
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )

            default:
                // 2 explicit ECONNREFUSED + vanished-interface ENXIO / transient error / socket throw on #2+ -> NEVER `.refused`!
                if index < 2 {
                    startedCounts.withLock { $0.started += 1; $0.refused += 1 }
                    return VirtualConnectConnection(
                        index: index,
                        remoteIPv4Hint: serverIP,
                        plan: .afterDelayConnect(min(delayRoll, 50), .refused),
                        clock: clock,
                        asyncCloseDelayMs: asyncCloseDelayMs,
                        onStartEntered: onStart,
                        onFirstClose: onClose
                    )
                }
                let errChoice = Int(roll % 3)
                if errChoice == 0 {
                    throw StressSocketCreateError()
                }
                if errChoice == 1 {
                    return VirtualConnectConnection(
                        index: index,
                        remoteIPv4Hint: serverIP,
                        plan: .immediateConnect(classifyVanishedInterfaceOutcome()),
                        clock: clock,
                        asyncCloseDelayMs: asyncCloseDelayMs,
                        onStartEntered: onStart,
                        onFirstClose: onClose
                    )
                }
                startedCounts.withLock { $0.started += 1 }
                return VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: serverIP,
                    plan: .afterDelayConnect(min(delayRoll, 50), .transient(connectStarted: true, failure: .unavailable)),
                    clock: clock,
                    asyncCloseDelayMs: asyncCloseDelayMs,
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )
            }
        }

        let client = SignalingClient(
            configuration: SignalingClientConfiguration(),
            interfaceProvider: interfaces,
            connectionFactory: transport,
            clock: clock
        )
        let done = LockedBox(false)
        let openTask = Task {
            let res = await client.openSession(
                host: serverIP,
                port: basePort,
                codec: FakeClientSessionCodec(clock: clock)
            )
            done.withLock { $0 = true }
            return res
        }

        await clock.run(until: 3_600, pendingCount: { transport.pendingStarts }, stopWhen: { done.value })
        let res = await openTask.value

        if case .success(let channel) = res {
            await channel.close()
        }
        // Drain any remaining virtual async descriptor-close timers.
        if transport.openCount > 0 {
            await clock.run(until: clock.nowMs() &+ 100, pendingCount: { 0 }, stopWhen: { transport.openCount == 0 })
        }

        if transport.maxConcurrentOpen > 3 {
            return "mode=\(mode) exceeded 3 open sockets: max=\(transport.maxConcurrentOpen) asyncCloseDelayMs=\(asyncCloseDelayMs)"
        }
        if transport.openCount != 0 {
            return "mode=\(mode) leaked sockets after close: openCount=\(transport.openCount)"
        }
        if mode == 0 {
            if case .failure(.unavailable) = res, clock.nowMs() < Timing.senderOpenTimeoutMs {
                // expected early refusal on 3/3 ECONNREFUSED
            } else {
                return "mode=0 (all ECONNREFUSED) expected early .failure(.unavailable) before deadline, got \(res) at \(clock.nowMs())ms"
            }
        } else if expectedSuccess {
            if case .success = res {
                // expected
            } else {
                return "mode=2 (recoverAtMs=\(recoverAtMs), missingIface=\(startMissingIface)) expected .success, got \(res)"
            }
        } else {
            let counts = startedCounts.withLock { $0 }
            let allStartedRefused = counts.started >= 3 && counts.refused == counts.started
            if allStartedRefused {
                if case .failure(.unavailable) = res, clock.nowMs() < Timing.senderOpenTimeoutMs {
                    // expected: >=3 really-started connects were ALL refused (pre-connect ENXIO/socket errors did not start connects)
                } else {
                    return "mode=\(mode) expected early .failure(.unavailable) when all \(counts.started) started connects were refused, got \(res) at \(clock.nowMs())ms"
                }
            } else {
                if case .failure(.timeout) = res, clock.nowMs() >= Timing.senderOpenTimeoutMs {
                    // expected: transient errors / <3 started connects kept trying until open deadline
                } else {
                    return "mode=\(mode) expected .failure(.timeout) at open deadline (started=\(counts.started), refused=\(counts.refused)), got \(res) at \(clock.nowMs())ms"
                }
            }
        }
        return nil
    }

    private static func driveClientSessionToOffer(
        pair: StressPair,
        transport: StressTransportListener,
        record: PeerRecord,
        clock: StressSignalingClock,
        seed: UInt64
    ) async {
        var rng = SplitMix64(seed: seed)
        let pinned = PeerRecord(
            id: idR,
            revision: record.revision,
            name: "MacStress",
            key: record.key,
            endpoint: "\(serverIP):\(basePort)"
        )!
        var initiator = SessionInitiator(localID: record.id, pinnedPeer: pinned)
        transport.accept(pair.server)

        guard case .sendHello(let helloBytes, _) = try? initiator.start(nowMs: clock.nowMs()),
              let helloFrame = try? FrameCodec.decodeSingle(helloBytes, requireKnownType: true)
        else {
            pair.client.close()
            return
        }
        guard case .success = await pair.client.writeFrame(helloFrame, isFinal: false, timeoutMs: 2_000) else {
            pair.client.close()
            return
        }
        guard case .success(let chalFrame) = await pair.client.readFrame(timeoutMs: 2_000),
              case .readyForOffer = initiator.receiveChallenge(chalFrame, nowMs: clock.nowMs())
        else {
            pair.client.close()
            return
        }
        let sessionID = makeDeterministicUUID(&rng)
        guard case .sendOffer(let offerBytes, _) = initiator.buildOffer(
            session: sessionID,
            sdp: Data("v=0\r\ns=stress\r\n".utf8),
            nowMs: clock.nowMs()
        ),
              let offerFrame = try? FrameCodec.decodeSingle(offerBytes, requireKnownType: true)
        else {
            pair.client.close()
            return
        }
        _ = await pair.client.writeFrame(offerFrame, isFinal: false, timeoutMs: 2_000)
        // Leave connection open so Offer ticket stays held or completes with server reply/close.
    }

    private static func driveClientPairing(
        pair: StressPair,
        transport: StressTransportListener,
        deviceID: DeviceID,
        code: PairingCode,
        port: UInt16,
        clock: StressSignalingClock
    ) async {
        _ = await driveClientPairingReturningRecord(
            pair: pair,
            transport: transport,
            deviceID: deviceID,
            code: code,
            port: port,
            clock: clock
        )
    }

    private static func driveClientPairingReturningRecord(
        pair: StressPair,
        transport: StressTransportListener,
        deviceID: DeviceID,
        code: PairingCode,
        port: UInt16,
        clock: StressSignalingClock
    ) async -> PeerRecord? {
        let clientStore = InMemoryPairingStore()
        let endpoint = try! PairingEndpoint(host: serverIP, port: port)
        var initiator = PairingInitiator(
            localID: deviceID,
            localName: "iPadP",
            endpoint: endpoint,
            code: code,
            store: clientStore
        )
        transport.accept(pair.server)

        guard case .sendFrame(let initBytes, _) = initiator.start(nowMs: clock.nowMs()),
              let initFrame = try? FrameCodec.decodeSingle(initBytes, requireKnownType: true),
              case .success = await pair.client.writeFrame(initFrame, isFinal: false, timeoutMs: 2_000),
              case .success(let respFrame) = await pair.client.readFrame(timeoutMs: 2_000),
              case .sendFrame(let confirmIBytes, _) = initiator.receive(respFrame, nowMs: clock.nowMs()),
              let confirmIFrame = try? FrameCodec.decodeSingle(confirmIBytes, requireKnownType: true),
              case .success = await pair.client.writeFrame(confirmIFrame, isFinal: false, timeoutMs: 2_000),
              case .success(let confirmRFrame) = await pair.client.readFrame(timeoutMs: 2_000),
              case .completed(_, let doneBytes) = initiator.receive(confirmRFrame, nowMs: clock.nowMs()),
              let doneFrame = try? FrameCodec.decodeSingle(doneBytes, requireKnownType: true)
        else {
            pair.client.close()
            return nil
        }
        _ = await pair.client.writeFrame(doneFrame, isFinal: true, timeoutMs: 2_000)
        // Wait for server EOF after PairDone processing (unless client dropped final write).
        if !pair.dropClientFinalWrite {
            _ = await pair.client.readFrame(timeoutMs: 2_000)
        }
        pair.client.close()
        guard let saved = try? clientStore.load().active.first else { return nil }
        return PeerRecord(id: deviceID, revision: saved.revision, name: "iPadP", key: saved.key, endpoint: nil)
    }
}

// MARK: - Deterministic PRNG & Zero-Sleep Stress Primitives

private struct SplitMix64: Sendable {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private final class StressSignalingClock: SignalingClock, Sendable {
    private let ms: OSAllocatedUnfairLock<UInt64>

    init(startMs: UInt64) {
        self.ms = OSAllocatedUnfairLock(initialState: startMs)
    }

    func nowMs() -> UInt64 {
        ms.withLock { $0 }
    }

    func sleep(untilMs deadlineMs: UInt64) async throws {
        try Task.checkCancellation()
        ms.withLock { if $0 < deadlineMs { $0 = deadlineMs } }
    }
}

private final class StressGate: Sendable {
    private struct State {
        var entered = false
        var released = false
        var abandoned = false
        var enterWaiter: CheckedContinuation<Bool, Never>?
        var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func enterAndPause() async {
        let enterW: CheckedContinuation<Bool, Never>? = state.withLock { s in
            s.entered = true
            let w = s.enterWaiter
            s.enterWaiter = nil
            return w
        }
        enterW?.resume(returning: true)

        await withCheckedContinuation { cont in
            let alreadyReleased = state.withLock { s -> Bool in
                if s.released { return true }
                s.releaseWaiters.append(cont)
                return false
            }
            if alreadyReleased {
                cont.resume()
            }
        }
    }

    func waitUntilEntered() async -> Bool {
        await withCheckedContinuation { cont in
            let immediate: Bool? = state.withLock { s in
                if s.entered { return true }
                if s.abandoned || s.released { return false }
                s.enterWaiter = cont
                return nil
            }
            if let immediate {
                cont.resume(returning: immediate)
            }
        }
    }

    func waitUntilEntered(orDone: @Sendable () -> Bool) async -> Bool {
        for _ in 0..<250 {
            if state.withLock({ $0.entered }) {
                return true
            }
            if orDone() {
                return state.withLock { $0.entered }
            }
            await Task.yield()
        }
        return state.withLock { $0.entered }
    }

    func cancelWaitIfNeverEntered() {
        let enterW: CheckedContinuation<Bool, Never>? = state.withLock { s in
            guard !s.entered else { return nil }
            s.abandoned = true
            let w = s.enterWaiter
            s.enterWaiter = nil
            return w
        }
        enterW?.resume(returning: false)
    }

    func release() {
        let (enterW, releaseWs, didEnter): (CheckedContinuation<Bool, Never>?, [CheckedContinuation<Void, Never>], Bool) = state.withLock { s in
            s.released = true
            let ew = s.enterWaiter
            s.enterWaiter = nil
            let rws = s.releaseWaiters
            s.releaseWaiters.removeAll()
            return (ew, rws, s.entered)
        }
        enterW?.resume(returning: didEnter)
        for w in releaseWs {
            w.resume()
        }
    }
}

private final class StressSignal: Sendable {
    private struct State {
        var signaled = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func signal() {
        let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            s.signaled = true
            let list = s.waiters
            s.waiters.removeAll()
            return list
        }
        for w in waiters { w.resume() }
    }

    func wait() async {
        await withCheckedContinuation { cont in
            let done = state.withLock { s -> Bool in
                if s.signaled { return true }
                s.waiters.append(cont)
                return false
            }
            if done { cont.resume() }
        }
    }
}

private final class StressDescriptorTracker: Sendable {
    private struct Counts {
        var openConnections: Int = 0
        var openListeners: Int = 0
    }

    private let counts = OSAllocatedUnfairLock(initialState: Counts())

    var openConnectionCount: Int { counts.withLock { $0.openConnections } }
    var openListenerCount: Int { counts.withLock { $0.openListeners } }

    func connectionOpened() { counts.withLock { $0.openConnections += 1 } }
    func connectionClosed() { counts.withLock { $0.openConnections -= 1 } }
    func listenerOpened() { counts.withLock { $0.openListeners += 1 } }
    func listenerClosed() { counts.withLock { $0.openListeners -= 1 } }
}

/// Strictly validates Invariant 1 across every Offer, Cancellation, Reply, and Commit closure:
/// - `onOffer` must be the FIRST event for any ticket (never preceded by cancel/reply, never duplicated).
/// - At most ONE terminal event (`onTicketCancelled` OR `onReplied`) may ever fire for a ticket, and ONLY while `.live`.
/// - No event or commit closure may EVER fire for a dead ticket.
private final class StressTicketLedger: Sendable {
    struct TicketMeta {
        let linkID: UUID
        let ticket: UUID
        let session: UUID
        let revision: UUID
        let remoteIP: String
    }

    private enum TicketStatus: String {
        case live
        case cancelled
        case replied
        case receiverCancelled
    }

    private struct State {
        var statuses: [UUID: TicketStatus] = [:]
        var metas: [TicketMeta] = []
        var firstViolation: String?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var firstViolation: String? {
        state.withLock { $0.firstViolation }
    }

    func recordOffer(linkID: UUID, ticket: UUID, session: UUID, revision: UUID, remoteIP: String) {
        state.withLock { s in
            if let existing = s.statuses[ticket] {
                if s.firstViolation == nil {
                    s.firstViolation = "onOffer fired for ticket \(ticket) already in state \(existing.rawValue)"
                }
                return
            }
            s.statuses[ticket] = .live
            s.metas.append(TicketMeta(linkID: linkID, ticket: ticket, session: session, revision: revision, remoteIP: remoteIP))
        }
    }

    func recordCancelled(linkID: UUID, ticket: UUID) {
        state.withLock { s in
            guard let status = s.statuses[ticket] else {
                if s.firstViolation == nil {
                    s.firstViolation = "onTicketCancelled fired for unknown/unoffered ticket \(ticket) (link \(linkID))"
                }
                return
            }
            guard status == .live else {
                if s.firstViolation == nil {
                    s.firstViolation = "onTicketCancelled fired for dead ticket \(ticket) in state \(status.rawValue)"
                }
                return
            }
            s.statuses[ticket] = .cancelled
        }
    }

    func recordReplied(linkID: UUID, ticket: UUID) {
        state.withLock { s in
            guard let status = s.statuses[ticket] else {
                if s.firstViolation == nil {
                    s.firstViolation = "onReplied fired for unknown/unoffered ticket \(ticket) (link \(linkID))"
                }
                return
            }
            guard status == .live else {
                if s.firstViolation == nil {
                    s.firstViolation = "onReplied fired for dead ticket \(ticket) in state \(status.rawValue)"
                }
                return
            }
            s.statuses[ticket] = .replied
        }
    }

    func recordCommitClosure(ticket: UUID) {
        state.withLock { s in
            guard let status = s.statuses[ticket] else {
                if s.firstViolation == nil {
                    s.firstViolation = "commitAnswer closure ran for unknown ticket \(ticket)"
                }
                return
            }
            guard status == .live else {
                if s.firstViolation == nil {
                    s.firstViolation = "commitAnswer closure ran for dead ticket \(ticket) in state \(status.rawValue)"
                }
                return
            }
        }
    }

    func recordReceiverCancelled(ticket: UUID) {
        state.withLock { s in
            if s.statuses[ticket] == .live {
                s.statuses[ticket] = .receiverCancelled
            }
        }
    }

    func pickAnyTicket(_ rng: inout SplitMix64) -> TicketMeta? {
        let roll = rng.next()
        return state.withLock { s in
            guard !s.metas.isEmpty else { return nil }
            let idx = Int(roll % UInt64(s.metas.count))
            return s.metas[idx]
        }
    }

    func latestLiveTicket() -> TicketMeta? {
        state.withLock { s in
            s.metas.last { s.statuses[$0.ticket] == .live }
        }
    }
}

private final class StressPair: Sendable {
    let client: StressEndpointConnection
    let server: StressEndpointConnection
    let dropClientFinalWrite: Bool

    init(
        tracker: StressDescriptorTracker,
        clientBoundary: LinkBoundary,
        serverBoundary: LinkBoundary,
        dropClientFinalWrite: Bool,
        dropServerFinalWrite: Bool = false,
        holdServerFinalWrite: Bool
    ) {
        self.dropClientFinalWrite = dropClientFinalWrite
        let c = StressEndpointConnection(
            tracker: tracker,
            remoteIPv4Hint: clientBoundary.remoteAddress,
            boundary: clientBoundary,
            dropFinalWrite: dropClientFinalWrite,
            holdFinalWrite: false
        )
        let s = StressEndpointConnection(
            tracker: tracker,
            remoteIPv4Hint: serverBoundary.remoteAddress,
            boundary: serverBoundary,
            dropFinalWrite: dropServerFinalWrite,
            holdFinalWrite: holdServerFinalWrite
        )
        c.attachPeer(s)
        s.attachPeer(c)
        self.client = c
        self.server = s
    }
}

/// Zero-sleep in-memory framed connection with exact open/close descriptor accounting.
private final class StressEndpointConnection: SignalingConnection, @unchecked Sendable {
    let connectionID = UUID()
    let remoteIPv4Hint: String?
    private let tracker: StressDescriptorTracker
    private let boundary: LinkBoundary
    private let dropFinalWrite: Bool

    private struct State {
        weak var peer: StressEndpointConnection?
        var closed = false
        var holdFinalWrite: Bool
        var incoming: [WireFrame] = []
        var peerClosed = false
        var readWaiter: CheckedContinuation<Result<WireFrame, SignalFailure>, Never>?
        var watchHandler: (@Sendable (SignalFailure) -> Void)?
        var heldFinalWrite: (frame: WireFrame, completion: @Sendable (Result<Void, SignalFailure>) -> Void)?
    }

    private let state: OSAllocatedUnfairLock<State>

    var isClosedSnapshot: Bool { state.withLock { $0.closed } }

    init(
        tracker: StressDescriptorTracker,
        remoteIPv4Hint: String?,
        boundary: LinkBoundary,
        dropFinalWrite: Bool,
        holdFinalWrite: Bool
    ) {
        self.tracker = tracker
        self.remoteIPv4Hint = remoteIPv4Hint
        self.boundary = boundary
        self.dropFinalWrite = dropFinalWrite
        self.state = OSAllocatedUnfairLock(initialState: State(holdFinalWrite: holdFinalWrite))
        tracker.connectionOpened()
    }

    func attachPeer(_ peer: StressEndpointConnection) {
        state.withLock { $0.peer = peer }
    }

    func injectUnsolicitedFrameToPeer(_ frame: WireFrame) {
        let peer = state.withLock { $0.closed ? nil : $0.peer }
        peer?.deliver(frame: frame, isFinal: false)
    }

    func startAndResolveBoundary(
        timeoutMs: UInt64,
        interfaceProvider: any LocalInterfaceProvider
    ) async -> Result<LinkBoundary, SignalFailure> {
        state.withLock { $0.closed } ? .failure(.cancelled) : .success(boundary)
    }

    func connectAndResolveBoundary(
        timeoutMs: UInt64,
        interfaceProvider: any LocalInterfaceProvider
    ) async -> SignalingConnectResult {
        state.withLock { $0.closed } ? .cancelled(connectStarted: false) : .connected(boundary)
    }

    func readFrame(timeoutMs: UInt64) async -> Result<WireFrame, SignalFailure> {
        await withCheckedContinuation { cont in
            let immediate: Result<WireFrame, SignalFailure>? = state.withLock { s in
                if s.closed { return .failure(.cancelled) }
                if !s.incoming.isEmpty { return .success(s.incoming.removeFirst()) }
                if s.peerClosed { return .failure(.cancelled) }
                s.readWaiter = cont
                return nil
            }
            if let immediate {
                cont.resume(returning: immediate)
            }
        }
    }

    func writeFrame(_ frame: WireFrame, isFinal: Bool, timeoutMs: UInt64) async -> Result<Void, SignalFailure> {
        let waiter = EnqueuedWriteWaiter()
        enqueueWriteFrame(frame, isFinal: isFinal, timeoutMs: timeoutMs) { waiter.resolve($0) }
        return await waiter.wait()
    }

    func enqueueWriteFrame(
        _ frame: WireFrame,
        isFinal: Bool,
        timeoutMs: UInt64,
        completion: @escaping @Sendable (Result<Void, SignalFailure>) -> Void
    ) {
        if isFinal && dropFinalWrite {
            close()
            completion(.failure(.unavailable))
            return
        }
        let (peer, held): (StressEndpointConnection?, Bool) = state.withLock { s in
            s.watchHandler = nil
            if s.closed { return (nil, false) }
            if isFinal && s.holdFinalWrite {
                s.heldFinalWrite = (frame, completion)
                return (s.peer, true)
            }
            return (s.peer, false)
        }
        if held { return }
        guard let peer else {
            completion(.failure(.cancelled))
            return
        }
        peer.deliver(frame: frame, isFinal: isFinal)
        completion(.success(()))
    }

    func releaseHeldFinalWriteIfAny() {
        let (peer, held) = state.withLock { s -> (StressEndpointConnection?, (WireFrame, @Sendable (Result<Void, SignalFailure>) -> Void)?) in
            s.holdFinalWrite = false
            let h = s.heldFinalWrite
            s.heldFinalWrite = nil
            return (s.closed ? nil : s.peer, h)
        }
        guard let held else { return }
        if let peer {
            peer.deliver(frame: held.0, isFinal: true)
            held.1(.success(()))
        } else {
            held.1(.failure(.cancelled))
        }
    }

    func startDisconnectWatch(onEvent: @escaping @Sendable (SignalFailure) -> Void) async -> SignalFailure? {
        let immediate: SignalFailure? = state.withLock { s in
            if s.closed { return .cancelled }
            if !s.incoming.isEmpty { return .malformed }
            if s.peerClosed { return .cancelled }
            s.watchHandler = onEvent
            return nil
        }
        if let immediate {
            close()
            return immediate
        }
        return nil
    }

    func checkLiveBeforeTicketTransfer() -> SignalFailure? {
        let immediate: SignalFailure? = state.withLock { s in
            if s.closed { return .cancelled }
            if !s.incoming.isEmpty { return .malformed }
            if s.peerClosed { return .cancelled }
            return nil
        }
        if let immediate {
            close()
            return immediate
        }
        return nil
    }

    func stopDisconnectWatch() {
        state.withLock { $0.watchHandler = nil }
    }

    func close() {
        let (didClose, waiter, peer, held) = state.withLock { s -> (
            Bool,
            CheckedContinuation<Result<WireFrame, SignalFailure>, Never>?,
            StressEndpointConnection?,
            (@Sendable (Result<Void, SignalFailure>) -> Void)?
        ) in
            if s.closed { return (false, nil, nil, nil) }
            s.closed = true
            s.watchHandler = nil
            let w = s.readWaiter
            s.readWaiter = nil
            let h = s.heldFinalWrite?.completion
            s.heldFinalWrite = nil
            return (true, w, s.peer, h)
        }
        guard didClose else { return }
        tracker.connectionClosed()
        waiter?.resume(returning: .failure(.cancelled))
        held?(.failure(.cancelled))
        peer?.notifyPeerClosed()
    }

    func closeAndWaitForDescriptorClosed() async {
        close()
    }

    private func deliver(frame: WireFrame, isFinal: Bool) {
        let (waiter, watcher) = state.withLock { s -> (
            CheckedContinuation<Result<WireFrame, SignalFailure>, Never>?,
            (@Sendable (SignalFailure) -> Void)?
        ) in
            if s.closed { return (nil, nil) }
            if let w = s.readWaiter {
                s.readWaiter = nil
                if isFinal { s.peerClosed = true }
                return (w, nil)
            }
            s.incoming.append(frame)
            if isFinal { s.peerClosed = true }
            if let wh = s.watchHandler {
                s.watchHandler = nil
                return (nil, wh)
            }
            return (nil, nil)
        }
        waiter?.resume(returning: .success(frame))
        watcher?(.malformed)
    }

    private func notifyPeerClosed() {
        let (waiter, watcher) = state.withLock { s -> (
            CheckedContinuation<Result<WireFrame, SignalFailure>, Never>?,
            (@Sendable (SignalFailure) -> Void)?
        ) in
            s.peerClosed = true
            if s.closed { return (nil, nil) }
            if let w = s.readWaiter, s.incoming.isEmpty {
                s.readWaiter = nil
                return (w, nil)
            }
            if let wh = s.watchHandler {
                s.watchHandler = nil
                return (nil, wh)
            }
            return (nil, nil)
        }
        waiter?.resume(returning: .failure(.cancelled))
        watcher?(.cancelled)
    }
}

private final class StressTransportListener: SignalingTransportListener, @unchecked Sendable {
    let port: UInt16
    private let tracker: StressDescriptorTracker
    private let startGate: StressGate?
    private let succeedEvenIfStoppedDuringStart: Bool
    private let forcedBindError: SignalingBindError?

    private struct State {
        var started = false
        var stopped = false
        var descriptorOpen = false
        var onNewConnection: (@Sendable (any SignalingConnection) -> Void)?
        var onRuntimeFailure: (@Sendable (String) -> Void)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var isStopped: Bool { state.withLock { $0.stopped } }
    var isDescriptorOpen: Bool { state.withLock { $0.descriptorOpen } }

    init(
        port: UInt16,
        tracker: StressDescriptorTracker,
        startGate: StressGate?,
        succeedEvenIfStoppedDuringStart: Bool = false,
        forcedBindError: SignalingBindError? = nil
    ) {
        self.port = port
        self.tracker = tracker
        self.startGate = startGate
        self.succeedEvenIfStoppedDuringStart = succeedEvenIfStoppedDuringStart
        self.forcedBindError = forcedBindError
    }

    func start(
        onNewConnection: @escaping @Sendable (any SignalingConnection) -> Void,
        onRuntimeFailure: @escaping @Sendable (String) -> Void
    ) async -> Result<Void, SignalingBindError> {
        state.withLock { s in
            if !s.stopped {
                s.onNewConnection = onNewConnection
                s.onRuntimeFailure = onRuntimeFailure
            }
        }
        if let startGate {
            await startGate.enterAndPause()
        }
        if let forcedBindError {
            return .failure(forcedBindError)
        }
        let ok = state.withLock { s -> Bool in
            guard !s.stopped || succeedEvenIfStoppedDuringStart else { return false }
            s.started = true
            s.descriptorOpen = true
            if !s.stopped {
                s.onNewConnection = onNewConnection
                s.onRuntimeFailure = onRuntimeFailure
            }
            return true
        }
        if ok {
            tracker.listenerOpened()
            return .success(())
        }
        return .failure(.failed("stopped before start completed"))
    }

    func stop() async {
        let needsClose = state.withLock { s -> Bool in
            s.stopped = true
            s.onNewConnection = nil
            s.onRuntimeFailure = nil
            if s.descriptorOpen {
                s.descriptorOpen = false
                return true
            }
            return false
        }
        if needsClose {
            tracker.listenerClosed()
        }
    }

    func injectRuntimeFailure(_ reason: String) {
        let handler = state.withLock { s -> (@Sendable (String) -> Void)? in
            guard !s.stopped else { return nil }
            let h = s.onRuntimeFailure
            s.onRuntimeFailure = nil
            return h
        }
        handler?(reason)
    }

    func accept(_ connection: any SignalingConnection) {
        let handler = state.withLock { s -> (@Sendable (any SignalingConnection) -> Void)? in
            guard s.started, !s.stopped else { return nil }
            return s.onNewConnection
        }
        if let handler {
            handler(connection)
        } else {
            connection.close()
        }
    }
}

private final class StressTransportListenerFactory: SignalingTransportListenerFactory, @unchecked Sendable {
    private let tracker: StressDescriptorTracker
    private struct State {
        var created: [StressTransportListener] = []
        var nextStartGate: StressGate?
        var nextStartSucceedEvenIfStopped = false
        var nextBindError: SignalingBindError?
        var armedGates: [StressGate] = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(tracker: StressDescriptorTracker) {
        self.tracker = tracker
    }

    func armNextStartGate(_ gate: StressGate, succeedEvenIfStopped: Bool = false) {
        state.withLock { s in
            s.nextStartGate = gate
            s.nextStartSucceedEvenIfStopped = succeedEvenIfStopped
            s.armedGates.append(gate)
        }
    }

    func armNextBindError(_ error: SignalingBindError) {
        state.withLock { s in
            s.nextBindError = error
        }
    }

    func releaseAllGates() {
        let gates = state.withLock { s -> [StressGate] in
            s.nextStartGate = nil
            s.nextStartSucceedEvenIfStopped = false
            s.nextBindError = nil
            let list = s.armedGates
            s.armedGates.removeAll()
            return list
        }
        for g in gates { g.release() }
    }

    func makeListener(
        localAddress: String,
        interfaceName: String,
        interfaceIndex: UInt32,
        port: UInt16
    ) throws -> any SignalingTransportListener {
        let (gate, succeedEvenIfStopped, bindErr) = state.withLock { s -> (StressGate?, Bool, SignalingBindError?) in
            let g = s.nextStartGate
            let succ = s.nextStartSucceedEvenIfStopped
            s.nextStartGate = nil
            s.nextStartSucceedEvenIfStopped = false
            let e = s.nextBindError
            s.nextBindError = nil
            return (g, succ, e)
        }
        let listener = StressTransportListener(
            port: port,
            tracker: tracker,
            startGate: gate,
            succeedEvenIfStoppedDuringStart: succeedEvenIfStopped,
            forcedBindError: bindErr
        )
        state.withLock { $0.created.append(listener) }
        return listener
    }

    func latestCreatedListener() -> StressTransportListener? {
        state.withLock { $0.created.last }
    }

    func latestActiveListener(forPort port: UInt16? = nil) -> StressTransportListener? {
        state.withLock { s in
            s.created.last { l in
                !l.isStopped && (port == nil || l.port == port)
            }
        }
    }

    func debugSummary() -> String {
        state.withLock { s in
            s.created.enumerated().map { idx, l in
                "L\(idx)(p=\(l.port),stopped=\(l.isStopped))"
            }.joined(separator: ";")
        }
    }
}

private actor StressIdentityProvider: TailscaleIdentityProvider {
    private var defaultResponse: Result<TailscaleIdentity, Error>
    private var nextGate: StressGate?
    private var allGates: [StressGate] = []

    init(initial: Result<TailscaleIdentity, Error>) {
        self.defaultResponse = initial
    }

    func setDefault(_ response: Result<TailscaleIdentity, Error>) {
        self.defaultResponse = response
    }

    func armNextCallGate(_ gate: StressGate) {
        nextGate = gate
        allGates.append(gate)
    }

    func releaseAllGates() {
        nextGate = nil
        let gates = allGates
        allGates.removeAll()
        for g in gates { g.release() }
    }

    func currentIdentity() async throws -> TailscaleIdentity {
        if let gate = nextGate {
            nextGate = nil
            await gate.enterAndPause()
        }
        return try defaultResponse.get()
    }
}

private actor StressAuthorityProxy: SignalingAdmissionAuthority {
    private let inner: CoreCredentialExecutor
    private var stopGate: StressGate?
    private var activateGate: StressGate?
    private var installIdentityGate: StressGate?
    private var installFailureGate: StressGate?
    private var isListenerActiveGate: StressGate?
    private var allGates: [StressGate] = []

    init(inner: CoreCredentialExecutor) {
        self.inner = inner
    }

    func armMarkListenerStoppedGate(_ gate: StressGate) {
        stopGate = gate
        allGates.append(gate)
    }

    func armActivateListenerGate(_ gate: StressGate) {
        activateGate = gate
        allGates.append(gate)
    }

    func armInstallIdentityGate(_ gate: StressGate) {
        installIdentityGate = gate
        allGates.append(gate)
    }

    func armInstallFailureGate(_ gate: StressGate) {
        installFailureGate = gate
        allGates.append(gate)
    }

    func armIsListenerActiveGate(_ gate: StressGate) {
        isListenerActiveGate = gate
        allGates.append(gate)
    }

    func releaseAllGates() {
        stopGate = nil
        activateGate = nil
        installIdentityGate = nil
        installFailureGate = nil
        isListenerActiveGate = nil
        let gates = allGates
        allGates.removeAll()
        for g in gates { g.release() }
    }

    var pendingTicketCount: Int {
        get async { await inner.pendingTicketCount }
    }

    func attachListenerHooks(_ hooks: AdmissionAuthorityListenerHooks?) async {
        await inner.attachListenerHooks(hooks)
    }

    func beginIdentityQuery(reconcileGeneration: UInt64?) async -> UInt64 {
        await inner.beginIdentityQuery(reconcileGeneration: reconcileGeneration)
    }

    func installReconcileIdentity(generation: UInt64, identity: TailscaleIdentity) async -> AdmissionIdentityInstallOutcome {
        let result = await inner.installReconcileIdentity(generation: generation, identity: identity)
        if let gate = installIdentityGate {
            installIdentityGate = nil
            await gate.enterAndPause()
        }
        return result
    }

    func installIdentityFailure(generation: UInt64) async -> AdmissionFailureInstallOutcome {
        let result = await inner.installIdentityFailure(generation: generation)
        if let gate = installFailureGate {
            installFailureGate = nil
            await gate.enterAndPause()
        }
        return result
    }

    func invalidateIdentityUnconditionally(reconcileGeneration: UInt64?) async {
        await inner.invalidateIdentityUnconditionally(reconcileGeneration: reconcileGeneration)
    }

    func activateListener(
        generation: UInt64,
        reconcileGeneration: UInt64?,
        target: SignalingBoundTarget
    ) async -> Bool {
        if let gate = activateGate {
            activateGate = nil
            await gate.enterAndPause()
        }
        return await inner.activateListener(
            generation: generation,
            reconcileGeneration: reconcileGeneration,
            target: target
        )
    }

    func markListenerStopped(
        newListenerGeneration: UInt64,
        reconcileGeneration: UInt64?,
        invalidateIdentity: Bool,
        notifyTicketCancellation: Bool
    ) async {
        if let gate = stopGate {
            stopGate = nil
            await gate.enterAndPause()
        }
        await inner.markListenerStopped(
            newListenerGeneration: newListenerGeneration,
            reconcileGeneration: reconcileGeneration,
            invalidateIdentity: invalidateIdentity,
            notifyTicketCancellation: notifyTicketCancellation
        )
    }

    func isListenerActive(generation: UInt64, target: SignalingBoundTarget) async -> Bool {
        let result = await inner.isListenerActive(generation: generation, target: target)
        if let gate = isListenerActiveGate {
            isListenerActiveGate = nil
            await gate.enterAndPause()
        }
        return result
    }

    func currentInstalledIdentity() async -> TailscaleIdentity? {
        await inner.currentInstalledIdentity()
    }

    func isBoundaryValid(_ boundary: LinkBoundary) async -> Bool {
        await inner.isBoundaryValid(boundary)
    }

    func isPeerCurrentlyAllowed(
        remoteIP: String,
        expectedTarget: SignalingBoundTarget,
        listenerGeneration: UInt64
    ) async -> Bool {
        await inner.isPeerCurrentlyAllowed(
            remoteIP: remoteIP,
            expectedTarget: expectedTarget,
            listenerGeneration: listenerGeneration
        )
    }

    func beginOrJoinPeerRefresh(
        remoteIP: String,
        expectedSelfAddress: String,
        listenerGeneration: UInt64,
        provider: any TailscaleIdentityProvider
    ) async -> PeerRefreshBeginOutcome {
        await inner.beginOrJoinPeerRefresh(
            remoteIP: remoteIP,
            expectedSelfAddress: expectedSelfAddress,
            listenerGeneration: listenerGeneration,
            provider: provider
        )
    }

    func completePeerRefresh(
        generation: UInt64,
        result: Result<TailscaleIdentity, Error>,
        remoteIP: String,
        expectedSelfAddress: String,
        listenerGeneration: UInt64
    ) async -> PeerRefreshCompleteOutcome {
        await inner.completePeerRefresh(
            generation: generation,
            result: result,
            remoteIP: remoteIP,
            expectedSelfAddress: expectedSelfAddress,
            listenerGeneration: listenerGeneration
        )
    }

    func registerFallbackOfferTicket(
        linkID: UUID,
        ticket: UUID,
        offer: VerifiedOffer,
        exchangeID: UUID,
        boundary: LinkBoundary,
        expectedTarget: SignalingBoundTarget,
        listenerGeneration: UInt64,
        connection: any SignalingConnection,
        watchState: OfferWatchStateBox,
        exchange: any ServerSignalingExchange
    ) async -> Bool {
        await inner.registerFallbackOfferTicket(
            linkID: linkID,
            ticket: ticket,
            offer: offer,
            exchangeID: exchangeID,
            boundary: boundary,
            expectedTarget: expectedTarget,
            listenerGeneration: listenerGeneration,
            connection: connection,
            watchState: watchState,
            exchange: exchange
        )
    }

    func commitAnswer(
        linkID: UUID,
        ticket: UUID,
        session: UUID,
        sdp: Data,
        frameWaitTimeoutMs: UInt64,
        commit: @Sendable (AnswerCommitContext) -> AnswerCommitDecision
    ) async -> AuthorityReplyCommitOutcome {
        await inner.commitAnswer(
            linkID: linkID,
            ticket: ticket,
            session: session,
            sdp: sdp,
            frameWaitTimeoutMs: frameWaitTimeoutMs,
            commit: commit
        )
    }

    func reject(
        linkID: UUID,
        ticket: UUID,
        session: UUID,
        reply: NonAnswerReply,
        frameWaitTimeoutMs: UInt64
    ) async -> AuthorityReplyCommitOutcome {
        await inner.reject(
            linkID: linkID,
            ticket: ticket,
            session: session,
            reply: reply,
            frameWaitTimeoutMs: frameWaitTimeoutMs
        )
    }

    func finishInFlightWrite(connectionID: UUID) async {
        await inner.finishInFlightWrite(connectionID: connectionID)
    }

    func cancelTicket(_ ticket: UUID) async -> (connectionID: UUID, connection: any SignalingConnection)? {
        await inner.cancelTicket(ticket)
    }

    func handleTicketDisconnect(ticket: UUID, reason: SignalFailure) async {
        await inner.handleTicketDisconnect(ticket: ticket, reason: reason)
    }

    func closeConnection(_ connectionID: UUID) async {
        await inner.closeConnection(connectionID)
    }
}

private final class StressControlledServerCodec: AdmissionAuthorityBackedCodec, @unchecked Sendable {
    let inner: CoreServerSignalingCodec
    let proxy: StressAuthorityProxy
    var admissionAuthority: any SignalingAdmissionAuthority { proxy }

    private struct GateState {
        var beforeFrame: (frameType: UInt8, gate: StressGate, onCompleted: StressSignal?)?
        var afterAcceptOffer: StressGate?
        var allGates: [StressGate] = []
        var allSignals: [StressSignal] = []
    }

    private let gates = OSAllocatedUnfairLock(initialState: GateState())

    init(inner: CoreServerSignalingCodec, proxy: StressAuthorityProxy) {
        self.inner = inner
        self.proxy = proxy
    }

    func armBeforeFrameGate(frameType: UInt8, gate: StressGate, onCompleted: StressSignal? = nil) {
        gates.withLock { s in
            s.beforeFrame = (frameType, gate, onCompleted)
            s.allGates.append(gate)
            if let onCompleted { s.allSignals.append(onCompleted) }
        }
    }

    func armAfterAcceptOfferGate(_ gate: StressGate) {
        gates.withLock { s in
            s.afterAcceptOffer = gate
            s.allGates.append(gate)
        }
    }

    func releaseAllGates() {
        let (list, sigs) = gates.withLock { s -> ([StressGate], [StressSignal]) in
            s.beforeFrame = nil
            s.afterAcceptOffer = nil
            let g = s.allGates
            let sg = s.allSignals
            s.allGates.removeAll()
            s.allSignals.removeAll()
            return (g, sg)
        }
        for g in list { g.release() }
        for sg in sigs { sg.signal() }
    }

    fileprivate func takeBeforeGate(forFrameType frameType: UInt8) -> (gate: StressGate, onCompleted: StressSignal?)? {
        gates.withLock { s in
            if let entry = s.beforeFrame, entry.frameType == frameType {
                s.beforeFrame = nil
                return (entry.gate, entry.onCompleted)
            }
            return nil
        }
    }

    fileprivate func takeAfterAcceptOfferGate() -> StressGate? {
        gates.withLock { s in
            let g = s.afterAcceptOffer
            s.afterAcceptOffer = nil
            return g
        }
    }

    func makeExchange(
        connectionID: UUID,
        boundary: LinkBoundary,
        firstFrameType: UInt8,
        closeConnection: @escaping @Sendable () -> Void
    ) async -> (any ServerSignalingExchange)? {
        guard let ex = await inner.makeExchange(
            connectionID: connectionID,
            boundary: boundary,
            firstFrameType: firstFrameType,
            closeConnection: closeConnection
        ) else {
            return nil
        }
        return StressControlledExchange(inner: ex, parent: self)
    }
}

private final class StressControlledExchange: AuthorityOfferAcceptingExchange, @unchecked Sendable {
    let inner: any ServerSignalingExchange
    let parent: StressControlledServerCodec

    init(inner: any ServerSignalingExchange, parent: StressControlledServerCodec) {
        self.inner = inner
        self.parent = parent
    }

    func handleFrame(_ frame: WireFrame, waitToken: UInt64?) async -> ServerFrameAction {
        let hook = parent.takeBeforeGate(forFrameType: frame.rawType)
        if let hook {
            await hook.gate.enterAndPause()
        }
        let result = await inner.handleFrame(frame, waitToken: waitToken)
        hook?.onCompleted?.signal()
        return result
    }

    func acceptOfferOnAuthority(
        frame: WireFrame,
        waitToken: UInt64?,
        connection: any SignalingConnection,
        boundary: LinkBoundary,
        expectedTarget: SignalingBoundTarget,
        listenerGeneration: UInt64,
        watchState: OfferWatchStateBox,
        newID: @escaping @Sendable () -> UUID
    ) async -> AuthorityOfferAction {
        let beforeHook = parent.takeBeforeGate(forFrameType: frame.rawType)
        if let beforeHook {
            await beforeHook.gate.enterAndPause()
        }
        let result: AuthorityOfferAction
        if let authInner = inner as? (any AuthorityOfferAcceptingExchange) {
            result = await authInner.acceptOfferOnAuthority(
                frame: frame,
                waitToken: waitToken,
                connection: connection,
                boundary: boundary,
                expectedTarget: expectedTarget,
                listenerGeneration: listenerGeneration,
                watchState: watchState,
                newID: newID
            )
        } else {
            result = .close
        }
        beforeHook?.onCompleted?.signal()
        if let afterGate = parent.takeAfterAcceptOfferGate() {
            await afterGate.enterAndPause()
        }
        return result
    }

    func encodeReply(_ reply: Reply) async -> EncodedServerReply {
        await inner.encodeReply(reply)
    }

    func handleWaitTimeout(waitToken: UInt64, deadlineMs: UInt64) async {
        await inner.handleWaitTimeout(waitToken: waitToken, deadlineMs: deadlineMs)
    }

    func abort(waitToken: UInt64?, reason: SignalFailure) async {
        await inner.abort(waitToken: waitToken, reason: reason)
    }
}
