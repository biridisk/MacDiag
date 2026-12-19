import CoreML
import Foundation

// Prueba del ANE con Core ML (fase 3). No hay modelo que descargar: se genera aquí, en el formato protobuf de
// Core ML, una red de 16 convoluciones 3×3 de 128 canales sobre 64×64 con tanh (valores acotados) y pesos fijos,
// unos 9,7 GFLOP por inferencia. Core ML no deja forzar el ANE: se le pide CPU y ANE, `MLComputePlan` dice dónde
// coloca cada capa y el rendimiento lo confirma (la CPU no llega a esos TFLOPS).
// Comprueba dos cosas: que el ANE repite bit a bit su propio resultado en cada inferencia y que ese resultado
// se parece al de la CPU en fp32 dentro de la tolerancia del fp16. Se alternan varias entradas para que ninguna
// salida pueda venir de la anterior. El modelo y su versión compilada van a la carpeta temporal del usuario
// (Core ML compila siempre allí) y se borran al acabar, también tras un aborto o un segundo Ctrl-C.

private let channels = 128
private let side = 64
private let layers = 16
private let inputCount = 4
/// Medido el 18-dic en el M4: 0,031 de error relativo RMS frente a la CPU. El triple ya no es redondeo de fp16.
let aneCPUTolerance = 0.1
private let maxReportedMismatches = 8

// MARK: Modelo

/// Codificación protobuf mínima: lo justo para escribir el modelo.
private struct Protobuf {
    var data = Data()
    mutating func varint(_ value: UInt64) {
        var v = value
        while v >= 0x80 {
            data.append(UInt8(v & 0x7f) | 0x80)
            v >>= 7
        }
        data.append(UInt8(v))
    }
    mutating func uint(_ field: Int, _ value: UInt64) {
        varint(UInt64(field << 3))
        varint(value)
    }
    mutating func bytes(_ field: Int, _ value: Data) {
        varint(UInt64(field << 3 | 2))
        varint(UInt64(value.count))
        data.append(value)
    }
    mutating func message(_ field: Int, _ value: Protobuf = Protobuf()) { bytes(field, value.data) }
    mutating func string(_ field: Int, _ value: String) { bytes(field, Data(value.utf8)) }
    mutating func packed(_ field: Int, _ values: [UInt64]) {
        var p = Protobuf()
        values.forEach { p.varint($0) }
        bytes(field, p.data)
    }
    mutating func floats(_ field: Int, _ values: [Float]) {
        bytes(field, values.withUnsafeBufferPointer { Data(buffer: $0) })
    }
}

/// Número repetible en [−1, 1) a partir de un índice.
private func unitFloat(_ index: Int) -> Float {
    Float(splitMix(UInt64(index)) >> 40) / Float(1 << 23) - 1
}

/// Model.proto de Core ML (especificación 4): una NeuralNetwork con entrada x y salida y de 128×64×64 en fp32.
private func modelSpec() -> Data {
    func feature(_ name: String) -> Protobuf {
        var array = Protobuf()
        array.packed(1, [UInt64(channels), UInt64(side), UInt64(side)])  // ArrayFeatureType.shape
        array.uint(2, 65568)  // dataType FLOAT32
        var type = Protobuf()
        type.message(5, array)  // FeatureType.multiArrayType
        var f = Protobuf()
        f.string(1, name)
        f.message(3, type)
        return f
    }
    let weightCount = channels * channels * 9
    let scale = 1.6 / Float(channels * 9).squareRoot()
    var network = Protobuf()
    var previous = "x"
    for i in 0..<layers {
        var conv = Protobuf()  // ConvolutionLayerParams
        conv.uint(1, UInt64(channels))  // outputChannels
        conv.uint(2, UInt64(channels))  // kernelChannels
        conv.uint(10, 1)  // nGroups
        conv.packed(20, [3, 3])  // kernelSize
        conv.packed(30, [1, 1])  // stride
        conv.packed(40, [1, 1])  // dilationFactor
        conv.message(51)  // same padding
        var weights = Protobuf()
        weights.floats(1, (0..<weightCount).map { unitFloat(i * weightCount + $0) * scale })
        conv.message(90, weights)
        var convLayer = Protobuf()
        convLayer.string(1, "conv\(i)")
        convLayer.string(2, previous)
        convLayer.string(3, "c\(i)")
        convLayer.message(100, conv)
        network.message(1, convLayer)

        let output = i == layers - 1 ? "y" : "a\(i)"
        var activation = Protobuf()
        activation.message(30)  // ActivationParams.tanh
        var activationLayer = Protobuf()
        activationLayer.string(1, "tanh\(i)")
        activationLayer.string(2, "c\(i)")
        activationLayer.string(3, output)
        activationLayer.message(130, activation)
        network.message(1, activationLayer)
        previous = output
    }
    var description = Protobuf()
    description.message(1, feature("x"))
    description.message(10, feature("y"))
    var model = Protobuf()
    model.uint(1, 4)  // specificationVersion
    model.message(2, description)
    model.message(500, network)  // neuralNetwork
    return model.data
}

/// Capas por dispositivo preferido según Core ML; nil y el motivo si no se puede saber.
private func computePlanDevices(_ compiled: URL, configuration: MLModelConfiguration) -> ([String: Int]?, String?) {
    guard #available(macOS 14.4, *) else { return (nil, "MLComputePlan necesita macOS 14.4") }
    // Solo hay versión async: se espera desde este hilo con un semáforo.
    var outcome: ([String: Int]?, String?) = (nil, "MLComputePlan no responde")
    let done = DispatchSemaphore(value: 0)
    Task {
        defer { done.signal() }
        do {
            let plan = try await MLComputePlan.load(contentsOf: compiled, configuration: configuration)
            guard case .neuralNetwork(let network) = plan.modelStructure else {
                outcome = (nil, "estructura inesperada")
                return
            }
            var counts: [String: Int] = [:]
            for layer in network.layers {
                let device: String
                switch plan.deviceUsage(for: layer)?.preferred {
                case .neuralEngine: device = "ane"
                case .gpu: device = "gpu"
                case .cpu: device = "cpu"
                default: device = "desconocido"
                }
                counts[device, default: 0] += 1
            }
            outcome = (counts, nil)
        } catch {
            outcome = (nil, "MLComputePlan: \(error.localizedDescription)")
        }
    }
    guard done.wait(timeout: .now() + 60) == .success else { return (nil, "MLComputePlan no responde") }
    return outcome
}

// MARK: Carga

private func floats(_ data: Data) -> [Float] {
    data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
}

/// Error RMS relativo. NaN o infinito (salida no finita o nula) da un valor fuera de tolerancia que el JSON admite.
private func relativeRMSError(expected: [Float], found: [Float]) -> Double {
    var squaredError = 0.0, squaredValue = 0.0
    for i in expected.indices {
        squaredError += Double((expected[i] - found[i]) * (expected[i] - found[i]))
        squaredValue += Double(expected[i] * expected[i])
    }
    let error = (squaredError / squaredValue).squareRoot()
    return error.isFinite ? error : 1e9
}

/// El modelo compilado y cargado para CPU y ANE, con sus entradas y la referencia del ANE de cada una.
final class ANELoad: VerifiedLoad {
    let kind = LoadKind.ane
    let threads = 1
    let qos = QualityOfService.userInitiated
    let gflopPerInference = Double(2 * channels * channels * 9 * side * side * layers) / 1e9
    /// El peor error relativo RMS de las entradas frente a la CPU en fp32.
    let cpuRelativeError: Double
    /// Capas por dispositivo preferido (MLComputePlan); nil y el motivo si no se pudo saber.
    let layerDevices: [String: Int]?
    let layerDevicesError: String?
    private let model: MLModel
    private let inputs: [MLFeatureProvider]
    private let references: [Data]

    /// Los archivos del modelo se borran al acabar la sesión.
    init(_ session: TestSession) throws {
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("macdiag-ane-\(getpid())")
        session.removeOnExit(workDir)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        let specURL = workDir.appendingPathComponent("macdiag-ane.mlmodel")
        try modelSpec().write(to: specURL)
        let compiled = try MLModel.compileModel(at: specURL)
        session.removeOnExit(compiled)

        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        (layerDevices, layerDevicesError) = computePlanDevices(compiled, configuration: configuration)
        let model = try MLModel(contentsOf: compiled, configuration: configuration)
        let cpuConfiguration = MLModelConfiguration()
        cpuConfiguration.computeUnits = .cpuOnly
        let cpu = try MLModel(contentsOf: compiled, configuration: cpuConfiguration)
        let count = channels * side * side
        inputs = try (0..<inputCount).map { k in
            let array = try MLMultiArray(shape: [channels, side, side].map { NSNumber(value: $0) }, dataType: .float32)
            let values = array.dataPointer.bindMemory(to: Float.self, capacity: count)
            for i in 0..<count { values[i] = unitFloat((k + 1) << 32 | i) }
            return try MLDictionaryFeatureProvider(dictionary: ["x": array])
        }
        references = try inputs.map { try ANELoad.predict(model, $0) }
        cpuRelativeError = try zip(inputs, references).map { input, reference in
            relativeRMSError(expected: floats(try ANELoad.predict(cpu, input)), found: floats(reference))
        }.max() ?? 0
        self.model = model
    }

    private static func predict(_ model: MLModel, _ input: MLFeatureProvider) throws -> Data {
        guard let y = try model.prediction(from: input).featureValue(for: "y")?.multiArrayValue else {
            throw ProbeError("Core ML no devuelve la salida y")
        }
        // Los bytes en bruto solo valen si la salida es fp32 contigua con la forma del modelo.
        let shape = [channels, side, side], strides = [side * side, side, 1]
        guard y.dataType == .float32, y.shape.map(\.intValue) == shape, y.strides.map(\.intValue) == strides else {
            throw ProbeError("salida inesperada: tipo \(y.dataType.rawValue), forma \(y.shape), pasos \(y.strides)")
        }
        return y.withUnsafeBytes { Data($0) }
    }

    /// Una inferencia con la entrada `n` (en turno): 0 si repite bit a bit su referencia; si no, cuántos valores
    /// difieren.
    func verifiedInference(_ n: Int) throws -> Int {
        let k = n % inputCount
        let output = try ANELoad.predict(model, inputs[k])
        guard output != references[k] else { return 0 }
        return zip(floats(output), floats(references[k])).filter { $0.bitPattern != $1.bitPattern }.count
    }

    func work(worker: Int, abort: Abort, stop: () -> Bool) -> (units: Int, mismatches: Int, errors: [String]) {
        var units = 0, mismatches = 0
        while !stop() {
            do {
                if try verifiedInference(units) > 0 {
                    mismatches += 1
                    abort.set(.miscalculation, "error de cálculo en el ANE")
                }
            } catch {
                abort.set(.loadFailure, "Core ML ha fallado: \(describe(error))")
                return (units, mismatches, [describe(error)])
            }
            units += 1
        }
        return (units, mismatches, [])
    }
}

// MARK: Prueba

struct ANEMismatch: Codable {
    let inference: Int
    let input: Int
    let differingValues: Int
}

struct ANETest: TestResult {
    var schemaVersion = 1
    let startedAt: Date
    let system: SystemInfo
    let plannedSeconds: Int
    let seconds: Double
    let layers: Int
    let gflopPerInference: Double
    /// Capas de Core ML por dispositivo preferido (MLComputePlan); nil si no se pudo saber.
    let layerDevices: [String: Int]?
    let layerDevicesError: String?
    let inferences: Int
    let inferencesPerSecond: Double
    /// Billones de operaciones en coma flotante (fp16 en el ANE) por segundo.
    let tflops: Double
    /// El peor error relativo RMS de las entradas frente a la CPU en fp32.
    let cpuRelativeRmsError: Double
    let cpuTolerance: Double
    /// Inferencias cuya salida no repite bit a bit la primera de su entrada.
    let mismatches: Int
    let mismatchDetails: [ANEMismatch]
    /// Inferencias completadas en cada segundo de la prueba: una caída sostenida es limitación térmica.
    let inferencesEachSecond: [Int]
    let abortCause: AbortCause?
    let abortReason: String?
    let problems: [String]
    let ticks: [Tick]
}

/// Lo que falla en la preparación del ANE, para cualquier prueba que lo use.
func aneProblems(_ ane: ANELoad) -> [String] {
    var problems: [String] = []
    if let devices = ane.layerDevices, devices["ane", default: 0] == 0 {
        problems.append("Core ML no coloca ninguna capa en el ANE (\(devices))")
    }
    if ane.cpuRelativeError > aneCPUTolerance {
        problems.append("el ANE se aleja de la CPU: error relativo RMS \(num(ane.cpuRelativeError, 3)) "
                        + "(tolerancia \(num(aneCPUTolerance, 1)))")
    }
    return problems
}

func aneTest(_ session: TestSession, seconds plannedSeconds: Int) throws -> ExitCode {
    guard session.confirm(duration: plannedSeconds) else { return .cancelled }
    let ane = try ANELoad(session)
    session.problems += aneProblems(ane)

    print("  en marcha…")
    session.begin()
    session.step = "ane"
    let startedAt = session.startedAt, abort = session.abort
    let deadline = startedAt.addingTimeInterval(Double(plannedSeconds))
    var inferences = 0
    var details: [ANEMismatch] = []
    var mismatches = 0
    var eachSecond: [Int] = []
    while Date() < deadline, abort.reason == nil {
        do {
            let differing = try ane.verifiedInference(inferences)
            if differing > 0 {
                mismatches += 1
                if details.count < maxReportedMismatches {
                    details.append(ANEMismatch(inference: inferences, input: inferences % inputCount,
                                               differingValues: differing))
                }
            }
        } catch {
            abort.set(.loadFailure, "Core ML ha fallado: \(describe(error))")
            break
        }
        inferences += 1
        let second = Int(Date().timeIntervalSince(startedAt))
        while eachSecond.count <= second { eachSecond.append(0) }
        eachSecond[second] += 1
    }
    let seconds = Date().timeIntervalSince(startedAt)
    let ticks = session.end()

    let rate = Double(inferences) / seconds
    let test = ANETest(startedAt: startedAt, system: session.system, plannedSeconds: plannedSeconds, seconds: seconds,
                       layers: layers, gflopPerInference: ane.gflopPerInference, layerDevices: ane.layerDevices,
                       layerDevicesError: ane.layerDevicesError, inferences: inferences, inferencesPerSecond: rate,
                       tflops: rate * ane.gflopPerInference / 1000, cpuRelativeRmsError: ane.cpuRelativeError,
                       cpuTolerance: aneCPUTolerance, mismatches: mismatches, mismatchDetails: details,
                       inferencesEachSecond: eachSecond, abortCause: abort.reason?.cause,
                       abortReason: session.redactedAbort, problems: session.redactedProblems, ticks: ticks)
    let placement = ane.layerDevices.map { $0.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }
        .joined(separator: ", ") } ?? "no se sabe (\(ane.layerDevicesError ?? ""))"
    printSection("Resultado", [
        ("Repeticiones", "\(inferences)"), ("Por segundo", num(rate)), ("Rendimiento", "\(num(test.tflops, 1)) TFLOPS"),
        ("Resultados distintos", "\(mismatches)"), ("Temperatura máxima", "\(num(ticks.compactMap(\.socDieMaxC).max(), 1)) °C"),
    ])
    printSection("Modelo", [
        ("Capas por dispositivo", placement), ("Diferencia con la CPU", "\(num(ane.cpuRelativeError, 3)) (RMS relativo)"),
    ])
    return session.finish(test, failures: countedErrors(mismatches, "en el Neural Engine"))
}
