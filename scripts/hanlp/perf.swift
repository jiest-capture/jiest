import Darwin
import Foundation
import PresidioKernelFFI

private func require(_ condition: Bool, _ message: String) {
    if !condition {
        FileHandle.standardError.write(Data("Benchmark failed: \(message)\n".utf8))
        exit(EXIT_FAILURE)
    }
}

private func sysctlString(_ name: String) -> String {
    var size = 0
    require(sysctlbyname(name, nil, &size, nil, 0) == 0, "sysctl size")
    var bytes = [UInt8](repeating: 0, count: size)
    require(sysctlbyname(name, &bytes, &size, nil, 0) == 0, "sysctl")
    return String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
}

private func usage(_ pid: pid_t) -> rusage_info_v4 {
    var info = rusage_info_v4()
    if pid > 0 {
        let status = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        require(status == 0 && info.ri_phys_footprint > 0, "proc_pid_rusage")
    }
    return info
}

private func memory(_ engine: OpaquePointer) -> [String: Any] {
    var vm = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: vm) / MemoryLayout<integer_t>.stride)
    let status = withUnsafeMutablePointer(to: &vm) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    require(status == KERN_SUCCESS && vm.ledger_phys_footprint_peak > 0, "task_info")
    let pid = presidio_hanlp_pid(engine)
    let child = usage(pid)
    require((pid > 0) == (presidio_hanlp_loaded(engine) != 0), "worker state")
    return [
        "loaded": pid > 0,
        "host_footprint": vm.phys_footprint,
        "worker_footprint": child.ri_phys_footprint,
        "physical_footprint": vm.phys_footprint + child.ri_phys_footprint,
        "host_peak": vm.ledger_phys_footprint_peak,
        "worker_peak": child.ri_lifetime_max_phys_footprint,
        "host_rss": vm.resident_size,
        "worker_rss": child.ri_resident_size,
        "rss": vm.resident_size + child.ri_resident_size
    ]
}

// A sum of two lifetime peaks would not represent simultaneous usage.
private final class PeakSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var maxBytes: UInt64 = 0
    private let timer = DispatchSource.makeTimerSource()

    init(worker: pid_t) {
        require(worker > 0, "no worker to sample")
        timer.setEventHandler { [weak self] in
            let bytes = usage(getpid()).ri_phys_footprint + usage(worker).ri_phys_footprint
            guard let self else { return }
            self.lock.withLock { self.maxBytes = max(self.maxBytes, bytes) }
        }
        timer.schedule(deadline: .now(), repeating: .microseconds(500), leeway: .nanoseconds(0))
        timer.resume()
    }

    func finish() -> UInt64 {
        timer.cancel()
        let bytes = lock.withLock { maxBytes }
        require(bytes > 0, "first inference peak was not sampled")
        return bytes
    }
}

private func verifyExit(_ pid: pid_t) {
    require(pid > 0 && kill(pid, 0) == -1 && errno == ESRCH, "worker was not reaped")
}

private func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
private func milliseconds(_ start: UInt64) -> Double { Double(now() - start) / 1e6 }

private func stats(_ ms: [Double]) -> [String: Any] {
    let sorted = ms.sorted()
    func percentile(_ p: Int) -> Double { sorted[(p * ms.count + 99) / 100 - 1] }
    return ["n": ms.count, "p50": percentile(50), "p95": percentile(95), "p99": percentile(99)]
}

private struct Response: Decodable {
    struct Hit: Decodable { let entity_type: String }
    let ok: Bool
    let results: [Hit]
}

// Synthetic order view. The varying order number prevents a single-input cache hit.
private let lines = [
    "📦 订单详情  JS-20260415-0000",
    "收件人：陈晓峰",
    "工作单位：杭州星橙信息技术有限公司",
    "配送地址：浙江省杭州市西湖区文三路218号",
    "星桥花园6栋2单元305室",
    "电子邮箱：demo@example.com",
    "快递状态：运输中，请保持电话畅通",
    "Order support | 申请售后"
]

private func request(ai: Bool, index: Int) throws -> Data {
    let blocks = lines.enumerated().map { row, line -> [String: Any] in
        let text = row == 0 ? String(line.dropLast(4)) + String(1000 + index) : line
        return ["text": text, "left": 10, "top": 10 + 30 * row,
                "width": 16 * text.count, "height": 24, "confidence": 0.99]
    }
    let document: [String: Any] = [
        "lines": blocks, "request": ["text": "", "chinese_ai_mask": ai ? 7 : 0] as [String: Any]
    ]
    var data = try JSONSerialization.data(withJSONObject: document)
    data.append(0)
    return data
}

private func run(_ engine: OpaquePointer, ai: Bool, index: Int) throws -> Double {
    try autoreleasepool {
        let input = try request(ai: ai, index: index)
        let start = now()
        let raw = input.withUnsafeBytes {
            presidio_analyze_ocr_lines_json(engine, $0.bindMemory(to: CChar.self).baseAddress)
        }
        guard let raw else { throw CocoaError(.coderReadCorrupt) }
        defer { presidio_free_string(raw) }
        let reply = try JSONDecoder().decode(Response.self, from: Data(bytes: raw, count: strlen(raw)))
        let ms = milliseconds(start)
        require(reply.ok && reply.results.contains { $0.entity_type == "EMAIL_ADDRESS" }, "rules unavailable")
        let detected = reply.results.contains { $0.entity_type == "CN_PERSON" || $0.entity_type == "CN_ORGANIZATION" }
        require(detected == ai && (presidio_hanlp_loaded(engine) != 0) == ai, "unexpected AI state or fallback")
        return ms
    }
}

@main
private enum Benchmark {
    static func main() throws {
        let args = CommandLine.arguments
        require(args.count == 5, "expected model directory, runtime, worker and output path")
        let model = URL(fileURLWithPath: args[1])
        let file = model.appendingPathComponent("model.onnx")
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize
        var report: [String: Any] = [
            "model": model.lastPathComponent, "model_bytes": size ?? 0,
            "hardware": sysctlString("hw.model"), "cpu": sysctlString("machdep.cpu.brand_string"),
            "macOS": ProcessInfo.processInfo.operatingSystemVersionString,
            "ram_bytes": ProcessInfo.processInfo.physicalMemory,
            "input_scalars": lines.joined(separator: "\n").unicodeScalars.count, "lines": lines.count
        ]
        guard let engine = presidio_engine_new() else { throw CocoaError(.executableLoad) }
        defer { presidio_engine_free(engine) }
        var samples = ["initialized": memory(engine)]
        presidio_set_hanlp_worker(engine, args[3])
        presidio_configure_hanlp(engine, model.path, args[2])
        require(presidio_hanlp_loaded(engine) == 0, "model was not lazy")
        samples["configured"] = memory(engine)
        _ = try run(engine, ai: false, index: 0)
        let rules = try (1...1000).map { try run(engine, ai: false, index: $0) }
        report["rules_ms"] = stats(rules)
        samples["rules_only"] = memory(engine)

        let start = now()
        require(presidio_preload_hanlp(engine) != 0 && presidio_hanlp_loaded(engine) != 0, "load")
        report["load_ms"] = milliseconds(start)
        samples["loaded"] = memory(engine)
        let worker = presidio_hanlp_pid(engine)
        let sampler = PeakSampler(worker: worker)
        report["first_ms"] = try run(engine, ai: true, index: 0)
        report["cold_total_ms"] = milliseconds(start)
        report["first_sampled_peak_bytes"] = sampler.finish()
        samples["first"] = memory(engine)

        var times = [Double]()
        times.reserveCapacity(1000)
        for i in 1...1000 {
            times.append(try run(engine, ai: true, index: i))
            if i.isMultiple(of: 100) { samples["hot_\(i)"] = memory(engine) }
        }
        require(presidio_hanlp_pid(engine) == worker, "worker restarted during benchmark")
        let idleStart = now()
        report["hot_ms"] = stats(times)
        report["hot_samples_ms"] = times
        print("\(model.lastPathComponent) hot ms \(stats(times)), waiting for automatic release")
        Thread.sleep(forTimeInterval: 59)
        samples["idle_59s"] = memory(engine)
        require(presidio_hanlp_loaded(engine) != 0, "premature idle eviction")
        while presidio_hanlp_loaded(engine) != 0, milliseconds(idleStart) < 65_000 {
            Thread.sleep(forTimeInterval: 0.02)
        }
        report["idle_release_ms"] = milliseconds(idleStart)
        require(presidio_hanlp_loaded(engine) == 0, "model still loaded after idle timeout")
        // The reaper drops the session outside the cache lock.
        Thread.sleep(forTimeInterval: 0.25)
        verifyExit(worker)
        samples["idle_released"] = memory(engine)
        report["idle_sample_ms"] = milliseconds(idleStart)
        for cycle in 1...10 {
            let reload = try run(engine, ai: true, index: cycle)
            let pid = presidio_hanlp_pid(engine)
            let releaseStart = now()
            presidio_release_hanlp(engine)
            let release = milliseconds(releaseStart)
            require(presidio_hanlp_loaded(engine) == 0, "explicit release failed")
            _ = try run(engine, ai: false, index: cycle)
            Thread.sleep(forTimeInterval: 0.25)
            verifyExit(pid)
            samples["disabled_\(cycle)"] = memory(engine)
            if cycle == 1 {
                report["reload_ms"] = reload
                report["disable_ms"] = release
            }
        }
        report["memory_bytes"] = samples
        let json = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        try json.write(to: URL(fileURLWithPath: args[4]), options: .atomic)
        print("Saved \(args[4])")
    }
}
