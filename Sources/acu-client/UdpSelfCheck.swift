import AcuShared
import Foundation

// `--udp-check`: the receive side of HEVC over UDP with synthetic datagrams. No socket, no decoder session, no window, no network.
enum UdpSelfCheck {
  // One single-datagram frame `seq`.
  private static func datagram(_ seq: UInt32, key: Bool) -> Data {
    var d = Data(count: UdpVideo.headerSize)
    d.withUnsafeMutableBytes { writeUdpHeader($0.baseAddress!.assumingMemoryBound(to: UInt8.self), seq: seq, index: 0, count: 1) }
    d.append(FrameMessage(isKeyframe: key, captureNs: 0, data: Data([1, 2, 3])).payload())
    return d
  }

  private final class Rx {
    let rx: UdpReceiver, decoder: Decoder
    var requests = 0
    init(_ decoder: Decoder) {
      self.decoder = decoder
      rx = UdpReceiver(host: "127.0.0.1", port: 1, ifName: nil, token: Data(count: UdpVideo.tokenSize), stats: Stats(), decoder: decoder)!
      rx.onEvicted = { [self] in requests += 1 }
    }
    func feed(_ seq: UInt32, key: Bool = false) { datagram(seq, key: key).withUnsafeBytes { rx.ingest($0) } }
    // The 1 Hz tick: how many keyframe requests it made.
    func tick() -> Int { let before = requests; _ = rx.lossTick(); return requests - before }
  }

  private static func hevcDecoder() -> Decoder {
    let d = Decoder(stats: Stats())
    d.setCodecText("HEVC 4:4:4")
    return d
  }

  // Nil when every case matches.
  static func run() -> String? {
    var bad: [String] = []
    func expect(_ ok: Bool, _ what: String) { if !ok { bad.append(what) } }

    // A frame whose every datagram was lost leaves no partial: seq 5 then 7 must still ask for a keyframe.
    do {
      let r = Rx(hevcDecoder()); r.decoder.noteKeyframe()
      r.feed(5)
      expect(r.tick() == 0, "seq 5 alone requested a keyframe")
      r.feed(7)
      expect(r.tick() == 1, "seq 5 then 7 (6 lost whole) made no keyframe request")
      r.feed(8)
      expect(r.tick() == 0, "seq 8 after 7 requested a keyframe")
    }
    // Hold overflow: 257 datagrams before any keyframe drop the whole hold and ask for a keyframe.
    do {
      let r = Rx(hevcDecoder())
      for s in 0..<257 { r.feed(UInt32(s)) }
      expect(r.rx.heldCount == 0, "hold after 257 datagrams is \(r.rx.heldCount), want 0")
      expect(r.tick() == 1, "hold overflow made no keyframe request")
    }
    // The hold is per receiver: a second receiver on a decoder that already has a picture holds until its own keyframe.
    do {
      let d = hevcDecoder()
      let first = Rx(d)
      first.decoder.noteKeyframe()
      first.feed(0)
      expect(first.rx.heldCount == 0, "first receiver holds after a keyframe was decoded")
      let second = Rx(d)
      second.feed(0)
      expect(second.rx.heldCount == 1, "second receiver does not hold (held \(second.rx.heldCount))")
      // It started on a decoder that already had a chain, so only a keyframe over UDP releases it: it must ask for one.
      expect(second.tick() == 1, "second receiver did not ask for a keyframe at its first tick")
      expect(first.tick() == 0, "first receiver asked for a keyframe at its first tick")
      d.noteKeyframe()
      second.feed(1)
      expect(second.rx.heldCount == 0, "second receiver still holds after its keyframe")
      // A codec switch breaks the chain for the running receiver too.
      d.setCodecText("HEVC 4:2:0")
      second.feed(2)
      expect(second.rx.heldCount == 1, "receiver does not hold after a codec switch")
    }
    // A keyframe over UDP releases the hold without a decoded keyframe (tcp -> udp re-offer: the server sends none).
    do {
      let d = hevcDecoder(); d.noteKeyframe()
      let r = Rx(d)
      r.feed(0)
      expect(r.rx.heldCount == 1, "P-frame was not held")
      r.feed(1, key: true)
      expect(r.rx.heldCount == 0, "keyframe over UDP did not release the hold (held \(r.rx.heldCount))")
    }
    return bad.isEmpty ? nil : bad.joined(separator: "; ")
  }

  static func runAndExit() -> Never {
    if let e = run() { fputs("udp-check: FAIL \(e)\n", stderr); exit(1) }
    print("udp-check: ok gap, hold overflow, per-receiver hold")
    exit(0)
  }
}
