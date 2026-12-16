import SwiftUI

/// Compact transient Notch HUD matching Notchy Image #1 (Volume & Brightness bar right below the notch)
struct NotchHUDBannerView: View {
    let hud: NotchHUDState

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: hud.iconName)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(hud.isMuted ? Color.red.opacity(0.9) : Color.white)
                .frame(width: 20, alignment: .center)
                .contentTransition(.symbolEffect(.replace))

            GeometryReader { geo in
                let w = max(1, geo.size.width)
                let fillFrac = hud.isMuted ? 0.0 : CGFloat(max(0, min(1, hud.value)))
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.20))
                        .frame(height: 6.5)

                    Capsule()
                        .fill(hud.kind == .brightness ? Color(red: 1.0, green: 0.96, blue: 0.84) : Color.white)
                        .frame(width: max(fillFrac > 0 ? 6.5 : 0, w * fillFrac), height: 6.5)
                        .animation(.spring(response: 0.18, dampingFraction: 0.88), value: fillFrac)
                }
                .frame(maxHeight: .infinity)
            }
            .frame(height: 16)

            Text("\(hud.percentage)%")
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.92))
                .frame(width: 38, alignment: .trailing)
        }
        .padding(.horizontal, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Compact transient Clipboard Toast matching Notchy Image #2 ("Đã chép vào bộ nhớ tạm")
struct NotchClipboardToastView: View {
    let toast: ClipboardToastInfo
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 11) {
                ZStack {
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [Color(red: 0.44, green: 0.30, blue: 0.72), Color(red: 0.28, green: 0.18, blue: 0.48)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 30, height: 30)

                    Image(systemName: toast.isImage ? "photo.fill" : "doc.on.clipboard.fill")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("Đã chép vào bộ nhớ tạm")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    Text("\(toast.preview) · \(toast.todayCount) mục hôm nay")
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundStyle(.white.opacity(0.58))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.45))
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
