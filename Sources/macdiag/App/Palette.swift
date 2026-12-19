import SwiftUI

// Colores validados para daltonismo en claro y oscuro. Los de estado van siempre con su icono.
extension Color {
    static let cpuSeries = Color(light: 0x257DE0, dark: 0x338CED)
    static let gpuSeries = Color(light: 0xF47230, dark: 0xE76624)
    static let temperatureSeries = Color(light: 0x00B894, dark: 0x00A888)
    static let statusGood = Color(light: 0x0AAC23, dark: 0x0AAC23)
    static let statusWarning = Color(light: 0xFBB315, dark: 0xFBB315)
    static let statusCritical = Color(light: 0xDC3C3D, dark: 0xDC3C3D)

    private init(light: Int, dark: Int) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255,
                           blue: Double(hex & 0xFF) / 255, alpha: 1)
        })
    }
}
