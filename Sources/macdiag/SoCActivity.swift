import Foundation
import IOKit

// Uso, frecuencia y potencia de cada bloque del SoC sin sudo, con IOReport: API privada de solo lectura, cargada por
// nombre como los sensores HID. En macOS 27 los contadores de energía pueden quedarse parados: entonces no hay vatios.

struct SoCActivity {
    struct Unit {
        let name: String
        let activePercent: Double
        /// Media mientras trabajaba; nil si no ha trabajado o si no se conoce su tabla de frecuencias.
        let mhz: Double?
    }
    let cores: [Unit]
    let gpu: Unit?
    /// Vatios por canal de energía («CPU Energy», «DRAM»…); vacío si los contadores están parados.
    let watts: [String: Double]
    /// Lo que se le manda al Neural Engine; nil si este chip no lo cuenta. Su uso y su frecuencia no los da macOS.
    let aneTasksPerSecond: Double?
    /// Bytes por segundo entre la RAM y el chip, por canal («DCS RD» es todo lo leído; «ANE DCS RD», lo del Neural Engine);
    /// vacío si este chip no los cuenta.
    let memoryTraffic: [String: Double]

    /// Uso medio de todos los núcleos; nil si no hay ninguno.
    var cpuPercent: Double? { mean(cores) }
    var performanceCores: [Unit] { cores.filter { $0.name.contains("PCPU") } }
    var efficiencyCores: [Unit] { cores.filter { !$0.name.contains("PCPU") } }

    func mean(_ cores: [Unit]) -> Double? {
        cores.isEmpty ? nil : cores.map(\.activePercent).reduce(0, +) / Double(cores.count)
    }

    /// Frecuencia media de los núcleos que han trabajado, según cuánto ha trabajado cada uno.
    func meanMhz(_ cores: [Unit]) -> Double? {
        let working = cores.filter { $0.mhz != nil }, total = working.map(\.activePercent).reduce(0, +)
        return total > 0 ? working.map { $0.activePercent * ($0.mhz ?? 0) }.reduce(0, +) / total : nil
    }

    /// CPU, GPU y Neural Engine, como en la prueba de estrés; nil si los contadores están parados.
    var chipWatts: Double? { watts["CPU Energy"].map { $0 + (watts["GPU Energy"] ?? 0) + (watts["ANE"] ?? 0) } }
}

/// Lo que gasta el chip sin que macdiag le dé trabajo, con lo que haya abierto.
struct IdlePower: Codable {
    let seconds: Double
    let chipMw: Double
}

func readIdlePower(seconds: Double = 5) throws -> IdlePower {
    let sampler = try SoCSampler()
    Thread.sleep(forTimeInterval: seconds)
    guard let watts = try sampler.read().chipWatts else {
        throw Unavailable(reason: "macOS no actualiza los contadores de energía")
    }
    return IdlePower(seconds: seconds, chipMw: watts * 1000)
}

private typealias CopyChannels = @convention(c) (CFString, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFMutableDictionary>?
private typealias MergeChannels = @convention(c) (CFMutableDictionary, CFMutableDictionary, CFTypeRef?) -> Void
private typealias Subscribe = @convention(c) (UnsafeRawPointer?, CFMutableDictionary,
                                              UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>, UInt64, CFTypeRef?)
    -> Unmanaged<CFTypeRef>?
private typealias CreateSamples = @convention(c) (CFTypeRef, CFMutableDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
private typealias CreateDelta = @convention(c) (CFDictionary, CFDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
private typealias ChannelText = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
private typealias ChannelCount = @convention(c) (CFDictionary) -> Int32
private typealias ChannelInt = @convention(c) (CFDictionary, Int32) -> Int64
private typealias StateName = @convention(c) (CFDictionary, Int32) -> Unmanaged<CFString>?

/// Mide entre una llamada a `read` y la siguiente. Lo usa un solo hilo a la vez.
final class SoCSampler: @unchecked Sendable {
    private let subscription: CFTypeRef
    private let channels: CFMutableDictionary
    private let createSamples: CreateSamples
    private let createDelta: CreateDelta
    private let group, name, unit: ChannelText
    private let simpleValue, residency: ChannelInt
    private let stateCount: ChannelCount
    private let stateName: StateName
    /// MHz de cada estado activo, por tipo de canal.
    private let frequencies: [String: [Double]]
    private var last: (sample: CFDictionary, at: TimeInterval)

    init() throws {
        guard let library = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW) else {
            throw Unavailable(reason: "IOReport no existe en esta versión de macOS")
        }
        let copyChannels = try symbol(library, "IOReportCopyChannelsInGroup", as: CopyChannels.self)
        let merge = try symbol(library, "IOReportMergeChannels", as: MergeChannels.self)
        let subscribe = try symbol(library, "IOReportCreateSubscription", as: Subscribe.self)
        createSamples = try symbol(library, "IOReportCreateSamples", as: CreateSamples.self)
        createDelta = try symbol(library, "IOReportCreateSamplesDelta", as: CreateDelta.self)
        group = try symbol(library, "IOReportChannelGetGroup", as: ChannelText.self)
        name = try symbol(library, "IOReportChannelGetChannelName", as: ChannelText.self)
        unit = try symbol(library, "IOReportChannelGetUnitLabel", as: ChannelText.self)
        simpleValue = try symbol(library, "IOReportSimpleGetIntegerValue", as: ChannelInt.self)
        residency = try symbol(library, "IOReportStateGetResidency", as: ChannelInt.self)
        stateCount = try symbol(library, "IOReportStateGetCount", as: ChannelCount.self)
        stateName = try symbol(library, "IOReportStateGetNameForIndex", as: StateName.self)

        let wanted: [(String, String?)] = [("CPU Stats", "CPU Core Performance States"), ("GPU Stats", "GPU Performance States"),
                                           ("Energy Model", nil)]
        var groups = try wanted.map { group, subgroup in
            guard let found = copyChannels(group as CFString, subgroup as CFString?, 0, 0, 0)?.takeRetainedValue() else {
                throw Unavailable(reason: "IOReport no da «\(group)» en este equipo")
            }
            return found
        }
        // No todos los chips los tienen.
        groups += [("H11ANE", "H11ANE Events"), ("AMC Stats", "Perf Counters")].compactMap { group, subgroup in
            copyChannels(group as CFString, subgroup as CFString, 0, 0, 0)?.takeRetainedValue()
        }
        groups.dropFirst().forEach { merge(groups[0], $0, nil) }
        var subscribed: Unmanaged<CFMutableDictionary>?
        guard let subscription = subscribe(nil, groups[0], &subscribed, 0, nil)?.takeRetainedValue(),
              let channels = subscribed?.takeRetainedValue(),
              let first = createSamples(subscription, channels, nil)?.takeRetainedValue() else {
            throw ProbeError("IOReport no deja leer sus contadores")
        }
        self.subscription = subscription
        self.channels = channels
        last = (first, ProcessInfo.processInfo.systemUptime)

        let powerManager = try ioProperties(IOServiceNameMatching("pmgr"), "pmgr")
        frequencies = ["ECPU": "voltage-states1-sram", "PCPU": "voltage-states5-sram", "GPUPH": "voltage-states9-sram"]
            .compactMapValues { (powerManager[$0] as? Data).map(megahertz) }
    }

    func read() throws -> SoCActivity {
        let now = ProcessInfo.processInfo.systemUptime
        guard let sample = createSamples(subscription, channels, nil)?.takeRetainedValue(),
              let delta = createDelta(last.sample, sample, nil)?.takeRetainedValue() as? [String: Any],
              let changes = delta["IOReportChannels"] as? [CFDictionary] else {
            throw ProbeError("IOReport no devolvió una muestra")
        }
        let seconds = now - last.at
        last = (sample, now)

        var units: [SoCActivity.Unit] = []
        var watts: [String: Double] = [:]
        var aneTasks: Double?
        var traffic: [String: Double] = [:]
        for channel in changes {
            let name = text(name(channel))
            switch text(group(channel)) {
            case "Energy Model":
                if let joules = ["mJ": 1e-3, "uJ": 1e-6, "nJ": 1e-9][text(unit(channel))] {
                    watts[name] = Double(simpleValue(channel, 0)) * joules / seconds
                }
            case "H11ANE":
                if name == "ANECPU Commands Sent" { aneTasks = Double(simpleValue(channel, 0)) / seconds }
            case "AMC Stats":
                if text(unit(channel)) == "B" { traffic[name] = Double(simpleValue(channel, 0)) / seconds }
            default: units += activity(channel, name).map { [$0] } ?? []
            }
        }
        // Esta misma lectura gasta CPU: un 0 exacto es un contador parado, no un consumo.
        let counting = watts["CPU Energy"].map { $0 > 0 } ?? false
        return SoCActivity(cores: units.filter { $0.name.contains("CPU") }, gpu: units.first { $0.name == "GPUPH" },
                           watts: counting ? watts : [:], aneTasksPerSecond: aneTasks, memoryTraffic: traffic)
    }

    /// Lo que ha trabajado un núcleo o la GPU, según el tiempo en cada estado; nil si el canal no tiene tiempos.
    private func activity(_ channel: CFDictionary, _ name: String) -> SoCActivity.Unit? {
        let states = (0..<max(0, stateCount(channel))).map { (text(stateName(channel, $0)), Double(residency(channel, $0))) }
        let active = states.filter { !["IDLE", "OFF", "DOWN"].contains($0.0) }.map(\.1)
        let total = states.map(\.1).reduce(0, +), working = active.reduce(0, +)
        guard total > 0 else { return nil }
        let table = frequencies.first { name.contains($0.key) }?.value
        let known = working > 0 && table?.count == active.count
        return SoCActivity.Unit(name: name, activePercent: working / total * 100,
                                mhz: known ? zip(active, table ?? []).map { $0 * $1 }.reduce(0, +) / working : nil)
    }

    private func text(_ value: Unmanaged<CFString>?) -> String { (value?.takeUnretainedValue() as String?) ?? "" }
}

/// Pares (frecuencia, voltaje) de 32 bits. El M4 da las de la CPU en kHz; la GPU y los chips anteriores, en Hz.
private func megahertz(_ table: Data) -> [Double] {
    stride(from: 0, to: table.count - 7, by: 8).compactMap { offset -> Double? in
        let raw = table.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
        guard raw > 0 else { return nil }
        return Double(raw) / (raw > 50_000_000 ? 1e6 : 1e3)
    }
}
