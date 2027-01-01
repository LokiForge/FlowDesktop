import Foundation
import FlowKit

final class Service: @unchecked Sendable {
    private let lock = NSLock()
    private var engine: Engine?
    private var heartbeat = ProcessInfo.processInfo.systemUptime
    private let resources = Bundle.main.executableURL!.deletingLastPathComponent()

    func process(_ data: Data) -> Data {
        lock.lock()
        defer { lock.unlock() }
        var snapshot = Snapshot()
        do {
            let command = try JSONDecoder().decode(Command.self, from: data)
            heartbeat = ProcessInfo.processInfo.systemUptime
            switch command {
            case .start(let profile):
                if engine?.running != true { engine = try Engine(resources: resources, tun: true) }
                snapshot = try engine!.apply(profile)
            case .stop:
                engine = nil
            case .status:
                snapshot = try engine?.status() ?? Snapshot()
            case .keepAlive:
                break
            case .select(let name):
                guard let engine else { throw FlowError("尚未连接。") }
                try engine.select(name)
                snapshot = try engine.status()
            case .test(let target):
                guard let engine else { throw FlowError("尚未连接。") }
                snapshot.delays = try engine.test(target)
            }
        } catch {
            snapshot.error = (error as? FlowError)?.localizedDescription ?? "后台服务无法处理这次操作。"
        }
        return (try? JSONEncoder().encode(snapshot)) ?? Data()
    }

    func expire(force: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        if force || ProcessInfo.processInfo.systemUptime - heartbeat > 90 { engine = nil }
    }
}

guard getuid() == 0, CommandLine.arguments.count == 2, let uid = uid_t(CommandLine.arguments[1]),
      uid >= 501, uid != uid_t.max else { exit(1) }
umask(0o077)
let service = Service()
let timer = DispatchSource.makeTimerSource(queue: .global())
timer.schedule(deadline: .now() + 15, repeating: 15)
timer.setEventHandler { service.expire() }
timer.resume()
signal(SIGTERM, SIG_IGN)
let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
termination.setEventHandler {
    service.expire(force: true)
    exit(0)
}
termination.resume()
try Channel.serve(clientUID: uid) { service.process($0) }
