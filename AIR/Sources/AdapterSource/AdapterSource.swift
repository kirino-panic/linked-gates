#if os(macOS)
import Foundation
import MelodiniqStrings
import Tracker
import MelodiniqCore

/// Playback from Music.app via mediaremote-adapter (Apple-signed /usr/bin/perl loads our helper framework and streams JSON).
/// Owns the process (restarts it if it exits), the normalizer, the 1s heartbeat, and an optional replayable recording.
public actor AdapterSource: PlaybackSource {
    public struct Command: Sendable {
        public var executable: URL
        public var arguments: [String]
        /// Run once before starting; a non-zero exit means the adapter does not work on this macOS.
        public var selfTest: (executable: URL, arguments: [String])?
        public init(executable: URL, arguments: [String], selfTest: (executable: URL, arguments: [String])? = nil) {
            self.executable = executable; self.arguments = arguments; self.selfTest = selfTest
        }
    }

    public nonisolated let displayName = "Music.app (mediaremote-adapter)"
    nonisolated var launchArguments: [String] { command.arguments }

    private let command: Command
    private let recordTo: URL?
    private let restartDelay: TimeInterval
    private let tickInterval: TimeInterval

    private var normalizer = AdapterNormalizer()
    private var eventsOut: AsyncStream<PlaybackEvent>.Continuation?
    private var statusOut: AsyncStream<SourceStatus>.Continuation?
    private var process: Process?
    private var recorder: FileHandle?
    private var lineBuffer = Data()
    private var tasks: [Task<Void, Never>] = []
    private var stopping = false
    private var started = false

    public init(command: Command, recordTo: URL? = nil, restartDelay: TimeInterval = 2, tickInterval: TimeInterval = 1) {
        self.command = command; self.recordTo = recordTo; self.restartDelay = restartDelay; self.tickInterval = tickInterval
    }

    /// Standard layout: `<dir>/bin/mediaremote-adapter.pl`, `<dir>/build/MediaRemoteAdapter.framework`, optional `<dir>/build/MediaRemoteAdapterTestClient`.
    /// - Parameter includeArtwork: ask the helper for cover art too (several hundred KB per track change). The UI wants it; the CLI does not.
    public init(adapterDirectory dir: URL, recordTo: URL? = nil, includeArtwork: Bool = false) {
        let perl = URL(fileURLWithPath: "/usr/bin/perl")
        let script = dir.appendingPathComponent("bin/mediaremote-adapter.pl").path
        let framework = dir.appendingPathComponent("build/MediaRemoteAdapter.framework").path
        let client = dir.appendingPathComponent("build/MediaRemoteAdapterTestClient").path
        let test: (URL, [String])? = FileManager.default.fileExists(atPath: client) ? (perl, [script, framework, client, "test"]) : nil
        self.init(command: Command(executable: perl, arguments: [script, framework, "stream"] + (includeArtwork ? [] : ["--no-artwork"]), selfTest: test),
                  recordTo: recordTo)
    }

    // MARK: PlaybackSource

    public func start() async throws -> (events: AsyncStream<PlaybackEvent>, status: AsyncStream<SourceStatus>) {
        guard !started else { throw SourceError.adapterNotFound("already started") }
        started = true; stopping = false
        let (events, eventsCont) = AsyncStream.makeStream(of: PlaybackEvent.self, bufferingPolicy: .bufferingNewest(1024))
        let (status, statusCont) = AsyncStream.makeStream(of: SourceStatus.self, bufferingPolicy: .bufferingNewest(64))
        eventsOut = eventsCont; statusOut = statusCont
        statusCont.yield(.starting)

        guard FileManager.default.isExecutableFile(atPath: command.executable.path) else {
            statusCont.yield(.unavailable(Str.sourceCannotRun.with(command.executable.path)))
            throw SourceError.adapterNotFound(command.executable.path)
        }
        if let test = command.selfTest {
            let code = await Self.runToCompletion(test.executable, test.arguments)
            guard code == 0 else {
                statusCont.yield(.unavailable(Str.sourceSelfTestFailed.with(Int(code))))
                throw SourceError.selfTestFailed(code)
            }
        }
        if let recordTo {
            try? FileManager.default.createDirectory(at: recordTo.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: recordTo.path, contents: nil)
            recorder = FileHandle(forWritingAtPath: recordTo.path)
        }
        launch()
        tasks.append(Task { [tickInterval] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(tickInterval * 1_000_000_000))
                if Task.isCancelled { break }
                await self.tick()
            }
        })
        return (events, status)
    }

    public func stop() async {
        stopping = true
        tasks.forEach { $0.cancel() }; tasks = []
        process?.terminationHandler = nil
        process?.terminate(); process = nil
        try? recorder?.synchronize(); try? recorder?.close(); recorder = nil
        eventsOut?.finish(); statusOut?.finish()
        eventsOut = nil; statusOut = nil
        started = false
    }

    // MARK: process

    private func launch() {
        let p = Process()
        p.executableURL = command.executable
        p.arguments = command.arguments
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err
        err.fileHandleForReading.readabilityHandler = { h in _ = h.availableData }   // drain; the adapter logs nothing we need

        // Pipe chunks go through one ordered stream so lines reach the normalizer in the order they were read.
        let (chunks, chunkCont) = AsyncStream.makeStream(of: (Data, Date).self, bufferingPolicy: .unbounded)
        out.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; chunkCont.finish() } else { chunkCont.yield((d, Date())) }
        }
        tasks.append(Task { for await (data, at) in chunks { await self.feed(data, at: at) } })

        p.terminationHandler = { [weak self] proc in
            chunkCont.finish()
            Task { await self?.processExited(status: proc.terminationStatus) }
        }
        do {
            try p.run(); process = p
            lineBuffer = Data()
            statusOut?.yield(.running)
        } catch {
            statusOut?.yield(.unavailable(Str.sourceCouldNotStart.with("\(error)")))
        }
    }

    private func processExited(status code: Int32) async {
        guard !stopping else { return }
        statusOut?.yield(.restarting(Str.sourceExited.with(Int(code))))
        try? await Task.sleep(nanoseconds: UInt64(restartDelay * 1_000_000_000))
        guard !stopping else { return }
        launch()
    }

    private static func runToCompletion(_ exe: URL, _ args: [String]) async -> Int32 {
        await withCheckedContinuation { cont in
            let p = Process(); p.executableURL = exe; p.arguments = args
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            p.terminationHandler = { cont.resume(returning: $0.terminationStatus) }
            do { try p.run() } catch { cont.resume(returning: -1) }
        }
    }

    // MARK: data

    func feed(_ chunk: Data, at: Date) {
        lineBuffer.append(chunk)
        while let nl = lineBuffer.firstIndex(of: 0x0A) {
            let line = lineBuffer.subdata(in: lineBuffer.startIndex..<nl)
            lineBuffer.removeSubrange(lineBuffer.startIndex...nl)
            ingest(line: line, at: at)
        }
    }

    func ingest(line: Data, at: Date) {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        record(obj, at: at)
        guard obj["type"] as? String == "data", let payload = obj["payload"] as? [String: Any] else { return }
        let message = AdapterMessage(receivedAt: at, diff: obj["diff"] as? Bool ?? false, payload: payload)
        for e in normalizer.ingest(message) { eventsOut?.yield(e) }
    }

    func tick() {
        for e in normalizer.tick(at: Date()) { eventsOut?.yield(e) }
    }

    /// Same schema as spike-logger, so a recording replays with `dry-run` and can become a test fixture.
    private func record(_ raw: [String: Any], at: Date) {
        guard let recorder else { return }
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let wrapped: [String: Any] = ["t": f.string(from: at), "epoch": at.timeIntervalSince1970, "scenario": "live", "src": "adapter", "raw": raw]
        if let d = try? JSONSerialization.data(withJSONObject: wrapped, options: [.sortedKeys]) {
            recorder.write(d); recorder.write(Data("\n".utf8))
        }
    }
}
#endif
