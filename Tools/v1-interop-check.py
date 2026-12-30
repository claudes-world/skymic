#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Bidirectional v1 (0.3.0 commit e4b587c) <-> v2 (HEAD) interop check using the real MicLinkCore implementations."""

import os, pathlib, subprocess, sys, tarfile, tempfile

V1_COMMIT = os.environ.get("V1_COMMIT", "e4b587c")
REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent

SWIFT_MAIN = r"""import Foundation
import MicLinkCore

let idI = DeviceID(bytes: [0x71,0x71,0x71,0x71,0x71,0x71,0x71,0x71,0x71,0x71,0x71,0x71,0x71,0x71,0x71,0x71])!
let idR = DeviceID(bytes: [0x72,0x72,0x72,0x72,0x72,0x72,0x72,0x72,0x72,0x72,0x72,0x72,0x72,0x72,0x72,0x72])!
let rev = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
let key = Data(repeating: 0xAB, count: 32)
let recR = PeerRecord(id: idI, revision: rev, name: "PeerI", key: key, endpoint: nil)!
let recI = PeerRecord(id: idR, revision: rev, name: "PeerR", key: key, endpoint: "100.64.0.1:47611")!
let fixedNonce = Data(repeating: 0x31, count: 16)
func toHex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
func fromHex(_ s: String) -> Data {
    var out = Data(); var idx = s.startIndex
    while idx < s.endIndex {
        let nxt = s.index(idx, offsetBy: 2)
        out.append(UInt8(s[idx..<nxt], radix: 16)!); idx = nxt
    }
    return out
}
struct FixedRandom: RandomSource {
    func bytes(count: Int) throws -> Data { count == 16 ? fixedNonce : Data(repeating: 0x42, count: count) }
}
let args = Array(CommandLine.arguments.dropFirst())
switch args[0] {
case "emit-hello":
    var initer = SessionInitiator(localID: idI, pinnedPeer: recI, random: FixedRandom())
    guard case let .sendHello(frame, _) = try initer.start(nowMs: 1_000) else { exit(2) }
    print(toHex(frame))
case "respond-hello":
    let store = InMemoryPairingStore(active: [recR], now: { Date(timeIntervalSince1970: 1_700_000_000) })
    var resp = SessionResponder(localID: idR, store: store, random: FixedRandom())
    _ = resp.begin(nowMs: 1_000)
    guard case let .rejectPlain(reason, frame) = resp.receiveHello(rawFrame: fromHex(args[1]), nowMs: 1_010, wallNow: Date(timeIntervalSince1970: 1_700_000_000)),
          reason == .version, resp.phase == .closed else { exit(3) }
    print(toHex(frame))
case "handle-reject":
    var initer = SessionInitiator(localID: idI, pinnedPeer: recI, random: FixedRandom())
    _ = try initer.start(nowMs: 1_000)
    guard initer.receiveChallenge(rawFrame: fromHex(args[1]), nowMs: 1_010) == .failed(.plainVersion) else { exit(4) }
    var sender = SenderMachine()
    _ = sender.step(.credential(active: rev), nowMs: 2_000, newID: UUID.init)
    _ = sender.step(.foreground(true), nowMs: 2_000, newID: UUID.init)
    _ = sender.step(.start(idR, revision: rev), nowMs: 2_000, newID: UUID.init)
    let ep = sender.state.epoch
    _ = sender.step(.permission(ep, granted: true), nowMs: 2_010, newID: UUID.init)
    _ = sender.step(.capture(ep, .running), nowMs: 2_020, newID: UUID.init)
    let linkID = sender.state.staged!.id
    _ = sender.step(.link(epoch: ep, id: linkID, .opened(.failure(.plainVersion))), nowMs: 2_030, newID: UUID.init)
    print(sender.state.message ?? "")
case "emit-ctl":
    let codec = ControlCodec()
    #if V1_PEER
    print(toHex(try codec.encode(.state(seq: 1, ack: 0, capture: "running", muted: false), direction: .initiatorToResponder)))
    #else
    if args[1] == "state" {
        print(toHex(try codec.encode(.state(seq: 1, ack: 0, capture: "running", muted: false, muteRev: 0), direction: .initiatorToResponder)))
    } else {
        print(toHex(try codec.encode(.muteRequest(seq: 1, id: 1, muted: true, muteRev: 0), direction: .responderToInitiator)))
    }
    #endif
case "decode-ctl":
    let dir: ControlDirection = (args[1] == "i2r") ? .initiatorToResponder : .responderToInitiator
    do { _ = try ControlCodec().decode(fromHex(args[2]), direction: dir); exit(5) }
    catch let err as ControlCodecError { print(err) }
default: exit(9)
}
"""

def build_peer(root: pathlib.Path, name: str, core_path: pathlib.Path, v1: bool) -> pathlib.Path:
    pkg = root / name
    src = pkg / "Sources" / name
    src.mkdir(parents=True)
    flags = ', swiftSettings: [.define("V1_PEER")]' if v1 else ""
    (pkg / "Package.swift").write_text(
        f'// swift-tools-version: 6.0\nimport PackageDescription\nlet package = Package(\n'
        f'  name: "{name}", platforms: [.macOS(.v14)],\n'
        f'  dependencies: [.package(path: "{core_path.resolve()}")],\n'
        f'  targets: [.executableTarget(name: "{name}", dependencies: [.product(name: "MicLinkCore", package: "MicLinkCore")]{flags})]\n)\n'
    )
    (src / "main.swift").write_text(SWIFT_MAIN)
    subprocess.run(["swift", "build", "--package-path", str(pkg)], check=True)
    return pkg / ".build" / "debug" / name

def run_cmd(exe: pathlib.Path, *args: str) -> str:
    return subprocess.run([str(exe), *args], check=True, capture_output=True, text=True).stdout.strip()

def main() -> None:
    with tempfile.TemporaryDirectory(prefix="skymic-v1-interop-") as td:
        tmp = pathlib.Path(td)
        v1_env = os.environ.get("V1_CORE_DIR")
        if v1_env:
            v1_core = pathlib.Path(v1_env)
        else:
            tar_path = tmp / "v1.tar"
            subprocess.run(["git", "-C", str(REPO_ROOT), "archive", "--output", str(tar_path), V1_COMMIT, "Packages/MicLinkCore"], check=True)
            with tarfile.open(tar_path) as tf:
                if hasattr(tarfile, "data_filter"):
                    tf.extractall(tmp / "v1src", filter="data")
                else:
                    tf.extractall(tmp / "v1src")
            v1_core = tmp / "v1src" / "Packages" / "MicLinkCore"

        v1_bin = build_peer(tmp, "v1peer", v1_core, v1=True)
        v2_bin = build_peer(tmp, "v2peer", REPO_ROOT / "Packages" / "MicLinkCore", v1=False)

        # 1. Real v1 iPad -> Real v2 Mac
        v1_hello = run_cmd(v1_bin, "emit-hello")
        assert bytes.fromhex(v1_hello)[5] == 0x01, f"Expected v1 byte 0x01, got {v1_hello}"
        v2_reject = run_cmd(v2_bin, "respond-hello", v1_hello)
        v1_msg = run_cmd(v1_bin, "handle-reject", v2_reject)
        assert v1_msg == "Protocol version mismatch with Mac", f"Unexpected v1 message: {v1_msg!r}"

        # 2. Real v2 iPad -> Real v1 Mac (v0.3.0 SessionResponder)
        v2_hello = run_cmd(v2_bin, "emit-hello")
        assert bytes.fromhex(v2_hello)[5] == 0x02, f"Expected v2 byte 0x02, got {v2_hello}"
        v1_reject = run_cmd(v1_bin, "respond-hello", v2_hello)
        v2_msg = run_cmd(v2_bin, "handle-reject", v1_reject)
        assert v2_msg == "Update SkyMic on both devices", f"Unexpected v2 message: {v2_msg!r}"

        # 3. Real v1 ControlCodec (v0.3.0) <-> Real v2 ControlCodec (HEAD)
        v1_state = run_cmd(v1_bin, "emit-ctl", "state")
        v2_state = run_cmd(v2_bin, "emit-ctl", "state")
        v2_mute = run_cmd(v2_bin, "emit-ctl", "mute")
        assert run_cmd(v2_bin, "decode-ctl", "i2r", v1_state) == "unsupportedVersion(1)"
        assert run_cmd(v1_bin, "decode-ctl", "i2r", v2_state) == "unsupportedVersion(2)"
        assert run_cmd(v1_bin, "decode-ctl", "r2i", v2_mute) == "unsupportedVersion(2)"
        print("v1-interop-check (v1 <-> v2): PASS")

if __name__ == "__main__":
    main()
