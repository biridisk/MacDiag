import Foundation
import Metal

// Carga pesada y verificable para la prueba de estrés. Todo corre en hilos de este proceso: si el proceso
// muere, aunque sea con kill -9, la carga muere con él. Cada hilo se para solo al llegar a su plazo.
//
// El cálculo es el mapa x ← x² − 1,9 en FMA: caótico y acotado en ±1,97, así que mantiene ocupadas las
// unidades de coma flotante con datos que cambian y cualquier error de cálculo se propaga hasta el resultado.
// El resultado es determinista: se compara con una referencia calculada al empezar.

enum LoadKind: String, Codable, CaseIterable {
    case eCores = "nucleos_e"
    case pCores = "nucleos_p"
    case gpu
    case ane
    case memory = "memoria"

    /// Las que usa la prueba de estrés.
    static let stress: [LoadKind] = [.eCores, .pCores, .gpu]

    var label: String {
        switch self {
        case .eCores: "núcleos E"
        case .pCores: "núcleos P"
        case .gpu: "GPU"
        case .ane: "ANE"
        case .memory: "memoria"
        }
    }
}

/// Una carga que comprueba su propio resultado. `LoadRun` lanza `threads` hilos con esa QoS y cada uno llama a
/// `work` con su número: trabaja hasta que `stop` diga basta y devuelve unidades, discrepancias y errores.
/// Al primer error de cálculo o fallo, `work` pone el motivo en `abort`.
protocol VerifiedLoad: AnyObject {
    var kind: LoadKind { get }
    var threads: Int { get }
    var qos: QualityOfService { get }
    func work(worker: Int, abort: Abort, stop: () -> Bool) -> (units: Int, mismatches: Int, errors: [String])
}

struct WorkerResult: Codable {
    let load: LoadKind
    /// Bloques en la CPU, despachos en la GPU.
    let units: Int
    let mismatches: Int
    let errors: [String]
    let seconds: Double
}

// MARK: CPU

private let cpuBlockIterations = 2_000_000
private let cpuSeeds = 16

/// 2 M iteraciones del mapa en 8 vectores de 16 floats: 32 cadenas FMA independientes, suficientes para
/// llenar las unidades de un núcleo P. `seed` cambia el punto de partida para que el compilador no pueda
/// sacar el cálculo del bucle del trabajador.
@inline(never)
private func cpuBlock(seed: Int) -> SIMD16<UInt32> {
    let c = SIMD16<Float>(repeating: -1.9)
    func start(_ k: Int) -> SIMD16<Float> {
        var v = SIMD16<Float>()
        for j in 0..<16 { v[j] = Float((seed * 128 + k * 16 + j) % 2048) / 2048 * 1.8 - 0.9 }
        return v
    }
    var (a0, a1, a2, a3) = (start(0), start(1), start(2), start(3))
    var (a4, a5, a6, a7) = (start(4), start(5), start(6), start(7))
    for _ in 0..<cpuBlockIterations {
        a0 = c.addingProduct(a0, a0); a1 = c.addingProduct(a1, a1)
        a2 = c.addingProduct(a2, a2); a3 = c.addingProduct(a3, a3)
        a4 = c.addingProduct(a4, a4); a5 = c.addingProduct(a5, a5)
        a6 = c.addingProduct(a6, a6); a7 = c.addingProduct(a7, a7)
    }
    return [a0, a1, a2, a3, a4, a5, a6, a7]
        .map { unsafeBitCast($0, to: SIMD16<UInt32>.self) }
        .reduce(SIMD16<UInt32>(), ^)
}

/// Un hilo por núcleo de un tipo. Núcleos E: QoS `background`, la única que macOS deja solo en ellos, aunque a
/// 1,1 GHz (0,7 W): sirve para verificar el cálculo en los E, no para calentarlos. Con `utility` los lleva a los P
/// (probado el 18-dic). Núcleos P: `userInteractive`. Ninguna QoS fija el núcleo: dónde corrieron de verdad lo
/// dice powermetrics (`cluster_active_percent`).
final class CPULoad: VerifiedLoad {
    let kind: LoadKind
    let threads: Int
    let qos: QualityOfService
    private let references: [SIMD16<UInt32>]

    /// `references`: los resultados esperados de cada semilla, calculados una vez con `cpuReferences()`.
    init(_ kind: LoadKind, cores: Int, references: [SIMD16<UInt32>]) {
        self.kind = kind
        threads = cores
        qos = kind == .eCores ? .background : .userInteractive
        self.references = references
    }

    func work(worker: Int, abort: Abort, stop: () -> Bool) -> (units: Int, mismatches: Int, errors: [String]) {
        var units = 0, mismatches = 0
        while !stop() {
            let seed = (worker + units) % references.count
            if cpuBlock(seed: seed) != references[seed] {
                mismatches += 1
                abort.set(.miscalculation, "error de cálculo en \(kind.rawValue) (semilla \(seed))")
            }
            units += 1
        }
        return (units, mismatches, [])
    }
}

/// Resultados esperados de cada semilla.
func cpuReferences() -> [SIMD16<UInt32>] {
    (0..<cpuSeeds).map(cpuBlock)
}

/// Una CPULoad por tipo de núcleo según sysctl hw.perflevel*.
func cpuLoads(_ system: SystemInfo) throws -> [CPULoad] {
    var cores: [LoadKind: Int] = [:]
    for level in system.perfLevels { cores[level.name == "Performance" ? .pCores : .eCores] = Int(level.cores) }
    guard let p = cores[.pCores], let e = cores[.eCores] else {
        throw ProbeError("no se distinguen núcleos P y E en sysctl hw.perflevel*")
    }
    let references = cpuReferences()
    return [CPULoad(.eCores, cores: e, references: references), CPULoad(.pCores, cores: p, references: references)]
}

// MARK: GPU

private let kernelSource = """
    #include <metal_stdlib>
    using namespace metal;
    kernel void load(device const float4 *seeds [[buffer(0)]], device float4 *out [[buffer(1)]],
                     constant uint &iterations [[buffer(2)]], uint id [[thread_position_in_grid]]) {
        float4 c = float4(-1.9f);
        float4 a = seeds[id], b = a.yzwx, d = a.zwxy, e = a.wxyz;
        for (uint i = 0; i < iterations; i++) {
            a = fma(a, a, c); b = fma(b, b, c); d = fma(d, d, c); e = fma(e, e, c);
        }
        out[id] = a + b + d + e;
    }
    """

/// Un despacho de cómputo con resultado conocido. Las iteraciones se calibran para que cada despacho dure
/// unos 30 ms: más largo bloquearía la pantalla, más corto dejaría la GPU parada entre despachos.
final class GPULoad: VerifiedLoad {
    let kind = LoadKind.gpu
    let threads = 1
    let qos = QualityOfService.userInitiated
    private static let threads = 65_536
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let seeds: MTLBuffer
    private let out: MTLBuffer
    private(set) var iterations: UInt32 = 1024
    private var reference = Data()

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw Unavailable(reason: "no hay GPU Metal") }
        guard let queue = device.makeCommandQueue() else { throw ProbeError("Metal: sin cola de órdenes") }
        let function = try device.makeLibrary(source: kernelSource, options: nil).makeFunction(name: "load")
        guard let function else { throw ProbeError("Metal: el kernel no tiene la función load") }
        let values = (0..<Self.threads * 4).map { Float($0 % 2048) / 2048 * 1.8 - 0.9 }
        let length = Self.threads * MemoryLayout<SIMD4<Float>>.stride
        guard let seeds = device.makeBuffer(bytes: values, length: length, options: .storageModeShared),
              let out = device.makeBuffer(length: length, options: .storageModeShared) else {
            throw ProbeError("Metal: no se pudieron crear los búferes")
        }
        self.queue = queue
        self.pipeline = try device.makeComputePipelineState(function: function)
        self.seeds = seeds
        self.out = out

        try dispatch()  // el primero incluye la puesta en marcha: no sirve para medir
        while iterations < 1 << 22 {
            let start = Date()
            try dispatch()
            if Date().timeIntervalSince(start) >= 0.03 { break }
            iterations *= 2
        }
        try dispatch()
        reference = Data(bytes: out.contents(), count: out.length)
        guard try verifiedDispatch() else { throw ProbeError("la GPU no repite su propio resultado") }
    }

    private func dispatch() throws {
        guard let buffer = queue.makeCommandBuffer(), let encoder = buffer.makeComputeCommandEncoder() else {
            throw ProbeError("Metal: no se pudo crear el búfer de órdenes")
        }
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(seeds, offset: 0, index: 0)
        encoder.setBuffer(out, offset: 0, index: 1)
        encoder.setBytes(&iterations, length: MemoryLayout<UInt32>.size, index: 2)
        encoder.dispatchThreads(MTLSize(width: Self.threads, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: pipeline.threadExecutionWidth,
                                                               height: 1, depth: 1))
        encoder.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
        if let error = buffer.error { throw ProbeError("Metal: \(error.localizedDescription)") }
    }

    /// true si el resultado coincide con la referencia.
    private func verifiedDispatch() throws -> Bool {
        try dispatch()
        return memcmp(out.contents(), (reference as NSData).bytes, out.length) == 0
    }

    func work(worker: Int, abort: Abort, stop: () -> Bool) -> (units: Int, mismatches: Int, errors: [String]) {
        var units = 0, mismatches = 0
        while !stop() {
            do {
                if try !verifiedDispatch() {
                    mismatches += 1
                    abort.set(.miscalculation, "error de cálculo en la GPU")
                }
            } catch {
                abort.set(.loadFailure, "la GPU ha fallado: \(describe(error))")
                return (units, mismatches, [describe(error)])
            }
            units += 1
        }
        return (units, mismatches, [])
    }
}

// MARK: Hilos

/// Los hilos de carga de un paso. `join` espera a que acaben, cosa que hacen solos al llegar al plazo.
final class LoadRun {
    private let group = DispatchGroup()
    private let lock = NSLock()
    private var results: [WorkerResult] = []

    init(_ loads: [VerifiedLoad], until deadline: Date, abort: Abort) {
        for load in loads {
            for worker in 0..<load.threads {
                group.enter()
                let thread = Thread { [self] in
                    let start = Date()
                    let (units, mismatches, errors) = load.work(worker: worker, abort: abort) {
                        Date() >= deadline || abort.reason != nil
                    }
                    let result = WorkerResult(load: load.kind, units: units, mismatches: mismatches, errors: errors,
                                              seconds: Date().timeIntervalSince(start))
                    lock.withLock { results.append(result) }
                    group.leave()
                }
                thread.qualityOfService = load.qos
                thread.start()
            }
        }
    }

    func join() -> [WorkerResult] {
        group.wait()
        return lock.withLock { results }
    }
}
