// Compiled alongside the production scanner and bridge extracted by address_compare.py.
private extension PresidioKernelEngine {
    func preload() throws {
        guard presidio_preload_hanlp(handle) != 0, isChineseAILoaded, chineseAIWorkerPID > 0 else {
            throw PresidioKernelError.engineInitializationFailed
        }
    }
}

@main
private enum AddressComparison {
    struct Predictions: Encodable {
        let swift: [[[Int]]]
        let rust_off: [[[Int]]]
        let rust_on: [[[Int]]]
        let ai_address_hits: Int
        let worker_stable: Bool
    }

    static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 4 else { throw CocoaError(.fileNoSuchFile) }
        let texts = try JSONDecoder().decode([String].self, from: FileHandle.standardInput.readDataToEndOfFile())
        let engine = try PresidioKernelEngine(
            modelDirectory: URL(fileURLWithPath: args[1]),
            runtimeURL: URL(fileURLWithPath: args[2]),
            workerURL: URL(fileURLWithPath: args[3])
        )
        defer { engine.releaseChineseAI() }

        let native = texts.map { text in
            let scalars = text.unicodeScalars
            return SensitiveEntityScanner.addressRanges(in: text).map { range in
                [scalars.distance(from: scalars.startIndex, to: range.lowerBound),
                 scalars.distance(from: scalars.startIndex, to: range.upperBound)]
            }
        }

        var aiHits = 0
        func run(ai: Bool) throws -> [[[Int]]] {
            let types = ai ? ["LOCATION_ADDRESS", "CN_ADDRESS"] : ["LOCATION_ADDRESS"]
            let expectedPID = engine.chineseAIWorkerPID
            return try texts.map { text in
                let request = PresidioAnalyzeRequest(text: text, entities: types, chineseAIMask: ai ? 4 : 0)
                let results = try engine.analyze(request)
                guard engine.isChineseAILoaded == ai, engine.chineseAIWorkerPID == expectedPID,
                      results.allSatisfy({ types.contains($0.entityType) }) else {
                    throw PresidioKernelError.invalidRegion
                }
                aiHits += results.filter { $0.entityType == "CN_ADDRESS" }.count
                return results.map { [$0.start, $0.end] }
            }
        }

        let rules = try run(ai: false)
        try engine.preload()
        let combined = try run(ai: true)
        let output = Predictions(swift: native, rust_off: rules, rust_on: combined,
                                 ai_address_hits: aiHits, worker_stable: engine.isChineseAILoaded)
        FileHandle.standardOutput.write(try JSONEncoder().encode(output))
    }
}
