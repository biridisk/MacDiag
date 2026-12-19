import SwiftUI

/// El selector de toda la app, con todas las opciones a la vista: las pestañas y las duraciones.
struct Pills<Option: Hashable, Content: View>: View {
    let options: [Option]
    @Binding var selection: Option
    /// ⌘1, ⌘2…
    var shortcuts = false
    @ViewBuilder let label: (Option) -> Content
    @Namespace private var space

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(options.enumerated()), id: \.element) { index, option in
                let chosen = selection == option
                Button { withAnimation(.snappy(duration: 0.2)) { selection = option } } label: {
                    label(option)
                        .font(.callout.weight(chosen ? .semibold : .regular))
                        .monospacedDigit()
                        .foregroundStyle(chosen ? Color.primary : Color.secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background {
                            if chosen {
                                Capsule().fill(Color.cpuSeries.opacity(0.28)).matchedGeometryEffect(id: "elegida", in: space)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(shortcuts ? KeyboardShortcut(KeyEquivalent(Character("\(index + 1)"))) : nil)
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
        .padding(3)
        .background(.quaternary.opacity(0.5), in: Capsule())
        .fixedSize()
    }
}

/// El botón de toda la app, a juego con las píldoras.
struct PillButtonStyle: ButtonStyle {
    var wide = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.semibold))
            .lineLimit(1)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .frame(maxWidth: wide ? .infinity : nil)
            .background(Color.cpuSeries.opacity(configuration.isPressed ? 0.5 : 0.28), in: Capsule())
            .contentShape(Capsule())
            .opacity(enabled ? 1 : 0.4)
    }
}
