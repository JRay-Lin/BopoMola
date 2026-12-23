import Foundation
import GhostEngine
import GhostWire
import os

// SPIKE ghost text: 善解灰字.xpc. Sandboxed, no network, no files outside its bundle; launchd starts it for the input method that contains
// it and for nothing else. The log has times, counts and codes, never text.
let log = Logger(subsystem: "com.nyanako.inputmethod.shanjie", category: "ghost")

final class Service: NSObject, GhostServing, NSXPCListenerDelegate, @unchecked Sendable {
    let worker: GhostWorker
    private let warmMS = OSAllocatedUnfairLock(initialState: 0)

    override init() {
        let resources = Bundle.main.resourceURL!, warmMS = warmMS
        worker = GhostWorker(lowMemory: {
            var level: Int32 = 0, size = MemoryLayout<Int32>.size
            return sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 && level >= 4
        }, quit: { log.notice("GHOST service ends"); exit(0) }, load: {
            GhostEngine.useKernels(resources.appendingPathComponent("mlx.metallib"))
            let engine = try GhostEngine(folder: resources.appendingPathComponent("model"), files: resources.appendingPathComponent("ghost-model.tsv"))
            let begin = ContinuousClock.now
            try engine.warm()
            let ms = Int((ContinuousClock.now - begin) / .milliseconds(1))
            warmMS.withLock { $0 = ms }
            return engine
        })
    }

    func prepare(reply: @escaping @Sendable (Int) -> Void) {
        worker.prepare { code in
            if code != .ok { log.error("GHOST service load failed, code \(code.rawValue)") }
            reply(code.rawValue)
        }
    }
    func complete(id: UInt64, prompt: String, reply: @escaping @Sendable (String, Int, Int, Int) -> Void) {
        worker.complete(id: id, prompt: prompt) { reply($0, $1.rawValue, $2, $3) }
    }
    func cancel(id: UInt64) { worker.cancel(id: id) }
    func forget() { worker.forget() }
    func status(reply: @escaping @Sendable (Int, Int, Int) -> Void) { reply(GhostEngine.footprintMB, worker.loadTime, warmMS.withLock { $0 }) }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        c.exportedInterface = NSXPCInterface(with: GhostServing.self)
        c.exportedObject = self
        c.resume()
        return true
    }
}

let service = Service()
let pressure = DispatchSource.makeMemoryPressureSource(eventMask: .critical, queue: .global())
pressure.setEventHandler { service.worker.give() }
pressure.resume()
let listener = NSXPCListener.service()
listener.delegate = service
listener.resume()
