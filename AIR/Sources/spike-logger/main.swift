// Throwaway evidence logger: com.apple.Music.playerInfo + mediaremote-adapter stream -> JSONL.
// Usage: spike-logger <scenario-label>
// Env:   ADAPTER_DIR (default ./vendor/mediaremote-adapter)
// Press Enter while running to write a {"src":"mark"} line (e.g. "now seeking").
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)

guard CommandLine.arguments.count >= 2 else {
    FileHandle.standardError.write(Data("usage: spike-logger <scenario-label>\n".utf8))
    exit(2)
}
let label = CommandLine.arguments[1]

let isoFmt = ISO8601DateFormatter()
isoFmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

let fm = FileManager.default
try? fm.createDirectory(atPath: "logs", withIntermediateDirectories: true)
let stamp = isoFmt.string(from: Date()).replacingOccurrences(of: ":", with: "-")
let logPath = "logs/\(stamp)-\(label).jsonl"
fm.createFile(atPath: logPath, contents: nil)
let logHandle = FileHandle(forWritingAtPath: logPath)!
let logQueue = DispatchQueue(label: "log")

/// Make any plist-ish value JSON-safe, keeping type hints for non-JSON types.
func jsonSafe(_ v: Any) -> Any {
    switch v {
    case let d as [String: Any]: return d.mapValues(jsonSafe)
    case let a as [Any]: return a.map(jsonSafe)
    case let s as String: return s
    case let n as NSNumber: return n
    case let d as Date: return ["__date": isoFmt.string(from: d)]
    case let d as Data: return ["__data_b64": d.base64EncodedString()]
    case is NSNull: return NSNull()
    default: return ["__type": String(describing: type(of: v)), "__desc": String(describing: v)]
    }
}

func log(_ src: String, _ payload: Any) {
    let line: [String: Any] = [
        "t": isoFmt.string(from: Date()),
        "epoch": Date().timeIntervalSince1970,
        "scenario": label,
        "src": src,
        "raw": jsonSafe(payload),
    ]
    logQueue.async {
        guard let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return }
        logHandle.write(data)
        logHandle.write(Data("\n".utf8))
        print("[\(src)] \(String(data: data, encoding: .utf8)!.prefix(300))")
    }
}

log("start", ["logPath": logPath, "argv": CommandLine.arguments])

// 1. playerInfo notifications
let dnc = DistributedNotificationCenter.default()
dnc.addObserver(forName: NSNotification.Name("com.apple.Music.playerInfo"), object: nil, queue: nil) { note in
    log("playerInfo", ["name": note.name.rawValue, "userInfo": note.userInfo ?? [:]])
}

// 2. mediaremote-adapter stream
let adapterDir = ProcessInfo.processInfo.environment["ADAPTER_DIR"]
    ?? fm.currentDirectoryPath + "/vendor/mediaremote-adapter"
let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
proc.arguments = [
    adapterDir + "/bin/mediaremote-adapter.pl",
    adapterDir + "/build/MediaRemoteAdapter.framework",
    "stream", "--no-artwork",
]
let outPipe = Pipe(), errPipe = Pipe()
proc.standardOutput = outPipe
proc.standardError = errPipe

var outBuf = Data()
outPipe.fileHandleForReading.readabilityHandler = { h in
    let chunk = h.availableData
    if chunk.isEmpty { return }
    outBuf.append(chunk)
    while let nl = outBuf.firstIndex(of: 0x0A) {
        let lineData = outBuf.subdata(in: outBuf.startIndex..<nl)
        outBuf.removeSubrange(outBuf.startIndex...nl)
        if let obj = try? JSONSerialization.jsonObject(with: lineData) {
            log("adapter", obj)
        } else {
            log("adapter_unparsed", String(decoding: lineData, as: UTF8.self))
        }
    }
}
errPipe.fileHandleForReading.readabilityHandler = { h in
    let chunk = h.availableData
    if !chunk.isEmpty { log("adapter_stderr", String(decoding: chunk, as: UTF8.self)) }
}
do { try proc.run() } catch { log("adapter_error", "\(error)") }

// Manual marks: press Enter (optionally after typing a note).
DispatchQueue.global().async {
    while let note = readLine() { log("mark", note) }
}

// Clean shutdown on Ctrl-C.
signal(SIGINT, SIG_IGN)
let sig = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
sig.setEventHandler {
    log("stop", "SIGINT")
    if proc.isRunning { proc.terminate() }
    logQueue.sync { try? logHandle.synchronize() }
    exit(0)
}
sig.resume()

print("Logging scenario '\(label)' -> \(logPath). Enter = mark, Ctrl-C = stop.")
RunLoop.main.run()
