// Development check: decode a sync journal with the Swift code and print what
// came out, so it can be compared with pendant_drain.py's result.
//   PendantKitCheck decode <journal> <library>
//   PendantKitCheck packets <file.opus>         (prints packet count and a digest)
import Foundation
import PendantKit

let args = CommandLine.arguments
func digest(_ packets: [Data]) -> String {
    var h: UInt64 = 1469598103934665603
    for p in packets { for b in p { h = (h ^ UInt64(b)) &* 1099511628211 }; h = (h ^ 0xFF) &* 1099511628211 }
    return String(h, radix: 16)
}
if args.count == 4, args[1] == "decode" {
    let recs = try RecordingDecoder.decode(journal: URL(fileURLWithPath: args[2]), library: URL(fileURLWithPath: args[3]))
    for r in recs {
        let packets = try OggOpusReader.packets(in: r.url)
        print("\(r.start) \(r.seconds) pages=\(r.pages) packets=\(packets.count) digest=\(digest(packets)) uncertain=\(r.timeUncertain)")
    }
} else if args.count == 3, args[1] == "packets" {
    let packets = try OggOpusReader.packets(in: URL(fileURLWithPath: args[2]))
    print("packets=\(packets.count) digest=\(digest(packets))")
} else if args.count == 2, args[1] == "commands" {
    // Hex of each command and of a fragment, for comparing with pendant-cli's encoding.
    func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
    print(hex(Command.setCurrentTime(unixMilliseconds: 1795455600123).encoded(requestID: 1, expectsReply: false)))
    print(hex(Command.getDeviceInfo.encoded(requestID: 2, expectsReply: true)))
    print(hex(Command.downloadFlashPages(batch: true).encoded(requestID: 3, expectsReply: false)))
    print(hex(Command.downloadFlashPages(batch: false).encoded(requestID: 4, expectsReply: false)))
    print(hex(Command.deleteFlashPage(olderThanOrEqualTo: 10485).encoded(requestID: 5, expectsReply: false)))
    let message = Data((0..<1000).map { UInt8($0 % 251) })
    for f in Fragment.split(message, index: 9, size: 468) { print(hex(f.encoded())) }
    print(hex(Fragment.split(Data(), index: 10, size: 468)[0].encoded()))
} else {
    print("usage: PendantKitCheck decode <journal> <library> | packets <file.opus>")
    exit(1)
}
