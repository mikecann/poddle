import SwiftUI
import PoddleKit

/// "Archived *Episode*  Undo": the one inverted cloud (cocoa on cream, cream on cocoa), so it stands
/// apart from the mini player it sits above.
struct UndoToastView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        Group {
            if let toast = app.undo.toast {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.uturn.backward.circle.fill")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(Palette.inverseAccent)
                    HStack(spacing: 5) {
                        Text(toast.verb).fontWeight(.heavy).foregroundStyle(Palette.inverseInk).fixedSize()
                        Text(toast.subject).foregroundStyle(Palette.inverseInk.opacity(0.78)).lineLimit(1)
                    }
                    .textFont(14.5, .semibold)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Button { undo() } label: {
                        Text("Undo").roundedFont(16, .heavy).foregroundStyle(Palette.inverseAccent)
                            .padding(.horizontal, 14).frame(height: 40)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.pressable)
                    .accessibilityIdentifier("undoToast.undo")
                }
                .padding(.leading, 16).padding(.trailing, 6)
                .frame(minHeight: 52)
                .background {
                    CloudShape(cornerRadius: 22, scallop: 28, depth: 2)
                        .fill(Palette.inverse)
                        .floatShadow(10, y: 6, opacity: 0.25)
                }
                .id(toast.id)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(toast.verb) \(toast.subject)")
                .accessibilityAction(named: "Undo") { undo() }
                .accessibilityIdentifier("undoToast")
                .onAppear { AccessibilityNotification.Announcement("\(toast.verb) \(toast.subject). Undo available.").post() }
            }
        }.animation(.spring(response: 0.35, dampingFraction: 0.85), value: app.undo.toast?.id)
    }

    /// The rows it puts back slide into place along with the toast.
    private func undo() {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { app.undo.undo() }
    }
}
