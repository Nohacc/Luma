import SwiftUI

struct TKBTabView: View {
    var exams: ExamStore
    var onImportICS: () -> Void

    @State private var selectedWeekday: Int = Calendar.current.component(.weekday, from: Date())
    @State private var showFileManager: Bool = false

    private let weekdays: [(weekday: Int, label: String)] = [
        (2, "T2"),
        (3, "T3"),
        (4, "T4"),
        (5, "T5"),
        (6, "T6"),
        (7, "T7"),
        (1, "CN")
    ]

    private let palette: [Color] = [
        Color(red: 1.0, green: 0.62, blue: 0.16),   // Warm Amber
        Color(red: 0.22, green: 0.78, blue: 0.88),  // Teal
        Color(red: 0.48, green: 0.45, blue: 1.0),   // Indigo
        Color(red: 0.24, green: 0.84, blue: 0.54)   // Emerald
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if showFileManager {
                fileManagerView
            } else if exams.classes.isEmpty {
                emptyState
            } else {
                // Row 1: Semester pill + Week Selector (‹ Tuần 22 · 25/01–31/01 ›) + File Manager Trash button
                HStack(spacing: 6) {
                    if let activeSem = exams.activeSemester {
                        let allSems = exams.availableSemesters
                        Button {
                            guard allSems.count > 1,
                                  let idx = allSems.firstIndex(where: { $0.id == activeSem.id }) else { return }
                            let nextSem = allSems[(idx + 1) % allSems.count]
                            withAnimation(.spring(response: 0.24, dampingFraction: 0.85)) {
                                exams.selectSemester(nextSem.id)
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Text(activeSem.label)
                                    .font(.system(size: 10, weight: .semibold))
                                if allSems.count > 1 {
                                    Image(systemName: "arrow.triangle.2.circlepath")
                                        .font(.system(size: 8, weight: .bold))
                                }
                            }
                            .foregroundStyle(activeSem.isActiveToday ? Color.green : Color(red: 0.55, green: 0.84, blue: 1.0))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background((activeSem.isActiveToday ? Color.green : Color.cyan).opacity(0.16), in: Capsule())
                            .overlay(
                                Capsule().stroke((activeSem.isActiveToday ? Color.green : Color.cyan).opacity(0.32), lineWidth: 0.6)
                            )
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .help(allSems.count > 1 ? "Bấm để đổi học kỳ (\(allSems.count) kỳ)" : activeSem.label)
                    }

                    // School-style Week Navigator: ‹ Tuần 22 · 25/01–31/01 ›
                    if let week = exams.activeWeekSlot {
                        let total = exams.weeksInActiveSemester.count
                        HStack(spacing: 4) {
                            Button {
                                withAnimation(.easeOut(duration: 0.16)) {
                                    exams.stepWeek(by: -1)
                                }
                            } label: {
                                Image(systemName: "chevron.left")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundStyle(week.index > 0 ? .white.opacity(0.85) : .white.opacity(0.25))
                                    .frame(width: 20, height: 20)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .disabled(week.index <= 0)

                            Button {
                                withAnimation(.easeOut(duration: 0.16)) {
                                    exams.jumpToCurrentWeek()
                                    selectedWeekday = Calendar.current.component(.weekday, from: Date())
                                }
                            } label: {
                                Text("Tuần \(week.weekNumber) · \(week.shortRangeLabel)")
                                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                                    .foregroundStyle(.white.opacity(0.90))
                                    .lineLimit(1)
                            }
                            .buttonStyle(.plain)
                            .help("Bấm để về tuần hiện tại")

                            Button {
                                withAnimation(.easeOut(duration: 0.16)) {
                                    exams.stepWeek(by: 1)
                                }
                            } label: {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundStyle(week.index < total - 1 ? .white.opacity(0.85) : .white.opacity(0.25))
                                    .frame(width: 20, height: 20)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .disabled(week.index >= total - 1)
                        }
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.08), in: Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 0.6))
                    }

                    Spacer(minLength: 4)

                    // Open File Manager to inspect & pick which imported .ics file to delete
                    Button {
                        withAnimation(.easeOut(duration: 0.18)) {
                            showFileManager = true
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "trash")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text("Xóa file")
                                .font(.system(size: 9.5, weight: .medium))
                        }
                        .foregroundStyle(.white.opacity(0.76))
                        .padding(.horizontal, 7.5)
                        .padding(.vertical, 3.5)
                        .background(Color.white.opacity(0.09), in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Xem danh sách file .ics đã nhập và chọn file để xóa")
                }

                // Row 2: 7-day strip showing exact calendar date of the selected week (e.g. T2 25, T3 26...)
                HStack(spacing: 5) {
                    ForEach(weekdays, id: \.weekday) { day in
                        let isSelected = (selectedWeekday == day.weekday)
                        let dayDate = exams.activeWeekSlot?.date(forWeekday: day.weekday)
                        let isToday = dayDate.map { Calendar.current.isDateInToday($0) } ?? false
                        let hasClass = !exams.classes(forWeekday: day.weekday).isEmpty
                        let dayNum = dayDate.map { Calendar.current.component(.day, from: $0) }

                        Button {
                            withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
                                selectedWeekday = day.weekday
                            }
                        } label: {
                            HStack(spacing: 3.5) {
                                Text(day.label)
                                    .font(.system(size: 10, weight: isSelected ? .bold : .medium))
                                if let dayNum {
                                    Text("\(dayNum)")
                                        .font(.system(size: 10, weight: isSelected ? .bold : .regular, design: .rounded))
                                        .opacity(isSelected ? 1.0 : 0.72)
                                }
                                Circle()
                                    .fill(hasClass ? (isToday ? Color.orange : Color.cyan) : Color.clear)
                                    .frame(width: 4, height: 4)
                            }
                            .foregroundStyle(isSelected ? Color.white : Color.white.opacity(hasClass ? 0.84 : 0.38))
                            .frame(maxWidth: .infinity)
                            .frame(height: 24)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(isSelected ? Color.orange.opacity(0.30) : Color.white.opacity(0.05))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(
                                        isSelected ? Color.orange.opacity(0.70) : Color.white.opacity(isToday ? 0.32 : 0.08),
                                        lineWidth: isSelected ? 0.9 : 0.6
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }

                // Row 3: Class cards for selected weekday in selected week
                let dayClasses = exams.classes(forWeekday: selectedWeekday)
                if dayClasses.isEmpty {
                    VStack(spacing: 4) {
                        Spacer()
                        Image(systemName: "sun.max.fill")
                            .font(.system(size: 17))
                            .foregroundStyle(Color.orange.opacity(0.75))
                        Text("Ngày này không có lịch học")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.85))
                        Text("Dùng nút ‹ › để đổi tuần hoặc bấm thứ khác.")
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.5))
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(spacing: 6) {
                            ForEach(Array(dayClasses.enumerated()), id: \.element.id) { idx, cls in
                                classRow(cls, color: palette[idx % palette.count])
                            }
                        }
                        .padding(.vertical, 1)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - Inline File Manager (see every imported .ics file & pick which one to delete!)

    private var fileManagerView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Quản lý file .ics đã nhập")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)

                Spacer()

                if !exams.classes.isEmpty {
                    Button {
                        withAnimation(.easeOut(duration: 0.18)) {
                            exams.clearAllClasses()
                            showFileManager = false
                        }
                    } label: {
                        Text("Xóa hết TKB")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color(red: 1.0, green: 0.38, blue: 0.35))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(Color.red.opacity(0.16), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        showFileManager = false
                    }
                } label: {
                    Text("Xong")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3.5)
                        .background(Color.white, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            if exams.importedFiles.isEmpty {
                // Fallback for legacy TKB imported before file-tracking was added -> group by semester
                if exams.availableSemesters.isEmpty {
                    VStack(spacing: 4) {
                        Spacer()
                        Text("Chưa có file .ics nào được lưu")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.white.opacity(0.6))
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(spacing: 6) {
                            ForEach(exams.availableSemesters) { sem in
                                HStack {
                                    Image(systemName: "calendar")
                                        .foregroundStyle(.cyan)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("TKB \(sem.label) (nhập trước đây)")
                                            .font(.system(size: 11.5, weight: .semibold))
                                            .foregroundStyle(.white)
                                        Text("\(sem.classCount) buổi học")
                                            .font(.system(size: 10))
                                            .foregroundStyle(.white.opacity(0.55))
                                    }
                                    Spacer()
                                    Button {
                                        withAnimation(.easeOut(duration: 0.18)) {
                                            exams.removeSemester(id: sem.id)
                                        }
                                    } label: {
                                        Label("Xóa", systemImage: "trash")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 9)
                                            .padding(.vertical, 4)
                                            .background(Color.red.opacity(0.75), in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                        }
                    }
                }
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 6) {
                        ForEach(exams.importedFiles) { file in
                            HStack(spacing: 9) {
                                Image(systemName: "doc.text.fill")
                                    .font(.system(size: 14))
                                    .foregroundStyle(Color.orange)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(file.fileName)
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                        .truncationMode(.middle)

                                    let details = [
                                        file.semesterLabel,
                                        file.classCount > 0 ? "\(file.classCount) buổi TKB" : nil,
                                        file.examCount > 0 ? "\(file.examCount) môn thi" : nil
                                    ].compactMap { $0 }.joined(separator: " · ")

                                    Text(details)
                                        .font(.system(size: 10))
                                        .foregroundStyle(.white.opacity(0.6))
                                        .lineLimit(1)
                                }

                                Spacer()

                                Button {
                                    withAnimation(.easeOut(duration: 0.18)) {
                                        exams.removeImportedFile(id: file.id)
                                    }
                                } label: {
                                    Label("Xóa", systemImage: "trash")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 4)
                                        .background(Color.red.opacity(0.75), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(Color.white.opacity(0.12), lineWidth: 0.6)
                            )
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func classRow(_ cls: ClassSession, color: Color) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Circle()
                    .fill(color)
                    .frame(width: 7, height: 7)
                    .shadow(color: color.opacity(0.7), radius: 3)

                VStack(alignment: .leading, spacing: 1.5) {
                    Text(cls.timeRangeString)
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.92))
                    if !cls.periodInfo.isEmpty {
                        Text(cls.periodInfo)
                            .font(.system(size: 9.5))
                            .foregroundStyle(.white.opacity(0.52))
                    }
                }
            }
            .frame(width: 92, alignment: .leading)

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2.5) {
                    Text(cls.courseCode.isEmpty ? cls.courseName : "\(cls.courseCode) — \(cls.courseName)")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    let roomStr = cls.room.isEmpty ? "Chưa rõ phòng" : "Phòng \(cls.room)"
                    Text(roomStr)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.68))
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if let status = liveStatusBadge(for: cls) {
                    Text(status)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(color.opacity(0.32), in: Capsule())
                }

                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        exams.removeClass(id: cls.id)
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white.opacity(0.45))
                        .frame(width: 18, height: 18)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Xóa buổi học này")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7.5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [color.opacity(0.24), color.opacity(0.10)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(
                        LinearGradient(
                            colors: [Color.white.opacity(0.30), color.opacity(0.35), Color.white.opacity(0.08)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.8
                    )
            )
        }
    }

    private func liveStatusBadge(for cls: ClassSession) -> String? {
        guard let dayDate = exams.activeWeekSlot?.date(forWeekday: cls.weekday),
              Calendar.current.isDateInToday(dayDate),
              let range = cls.todayStartEnd(on: Date()) else { return nil }
        let now = Date()
        if now >= range.start && now <= range.end {
            return "Đang học"
        }
        let diffMins = Int(range.start.timeIntervalSince(now) / 60)
        if diffMins > 0 && diffMins <= 60 {
            return "Còn \(diffMins)p"
        }
        return nil
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "calendar.badge.plus")
                .font(.system(size: 24))
                .foregroundStyle(.white.opacity(0.55))
            Text("Chưa có Thời khóa biểu")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
            Text("Kéo thả file HCMIU_TKB_CaNhan (.ics) vào tai thỏ hoặc bấm + .ics.")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.55))
                .multilineTextAlignment(.center)
            Button(action: onImportICS) {
                Label("Nhập file TKB (.ics)", systemImage: "doc.badge.plus")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.white, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 2)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
