import SwiftUI

struct ExamsTabView: View {
    var exams: ExamStore
    var onImportICS: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if exams.displayedExams.isEmpty {
                emptyState
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 7) {
                        ForEach(exams.displayedExams) { exam in
                            examRow(exam)
                        }
                    }
                    .padding(.vertical, 1)
                }

                // Bottom micro-bar with sync feedback & past-exams toggle
                HStack(spacing: 8) {
                    if !exams.lastSyncMessage.isEmpty {
                        Text(exams.lastSyncMessage)
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.48))
                            .lineLimit(1)
                    }
                    Spacer()
                    if !exams.pastExams.isEmpty && !exams.upcomingExams.isEmpty {
                        Button {
                            exams.showPastExams.toggle()
                        } label: {
                            Text(exams.showPastExams ? "Ẩn kỳ thi cũ" : "Xem kỳ thi cũ (\(exams.pastExams.count))")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.white.opacity(0.6))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "calendar.badge.plus")
                .font(.system(size: 24))
                .foregroundStyle(.white.opacity(0.45))
            Text("Chưa có lịch thi nào")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.88))
            Text(exams.classes.isEmpty
                 ? "Kéo thả file Lịch Thi hoặc TKB (.ics) vào tai thỏ để hiện lịch & đồng hồ."
                 : "Đã nạp \(exams.classes.count) buổi TKB. Thả thêm file Lịch Thi (.ics) khi có lịch thi mới.")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.55))
                .multilineTextAlignment(.center)
            HStack(spacing: 10) {
                Button(action: onImportICS) {
                    Label("Nhập file .ics", systemImage: "doc.badge.plus")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.white, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    exams.syncFromAppleCalendar()
                } label: {
                    Label("Đọc Apple Calendar", systemImage: "calendar")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 2)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func examRow(_ exam: ExamItem) -> some View {
        let urgency = exam.urgency()
        return HStack(spacing: 10) {
            // Left urgency badge (<24h, 1-3 ngày, >3 ngày)
            Text(urgency.badgeText)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(urgency.accentColor)
                .frame(width: 58, height: 22)
                .background(urgency.accentColor.opacity(0.16), in: Capsule())
                .overlay(Capsule().stroke(urgency.accentColor.opacity(0.32), lineWidth: 0.6))

            // Center course title & room/group/time
            VStack(alignment: .leading, spacing: 2.5) {
                Text("\(exam.examType) · \(exam.courseCode) — \(exam.courseName)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Text(exam.detailSubtitle)
                    .font(.system(size: 10.5, weight: .regular))
                    .foregroundStyle(.white.opacity(0.58))
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            // Right countdown pill + 4 mốc nhắc
            VStack(alignment: .trailing, spacing: 3) {
                Text(exam.countdownText())
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(urgency.accentColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2.5)
                    .background(urgency.accentColor.opacity(0.16), in: Capsule())

                if urgency != .past {
                    HStack(spacing: 3) {
                        Image(systemName: "bell.fill")
                            .font(.system(size: 8.5))
                        Text("\(exam.alarmCount) mốc nhắc")
                            .font(.system(size: 9.5))
                    }
                    .foregroundStyle(.white.opacity(0.45))
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color.white.opacity(0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(urgency.accentColor.opacity(urgency == .urgent ? 0.32 : 0.12), lineWidth: 0.7)
        )
        .contextMenu {
            Button("Xóa môn thi này", role: .destructive) {
                exams.removeExam(id: exam.id)
            }
        }
    }
}
