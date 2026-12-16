import EventKit
import Foundation
import Observation
@preconcurrency import UserNotifications

@MainActor
@Observable
final class ExamStore {
    static let shared = ExamStore()

    var exams: [ExamItem] = []
    var classes: [ClassSession] = []
    var importedFiles: [ImportedICSFile] = []
    var selectedSemesterId: String? = nil
    var selectedWeekIndex: Int? = nil
    var calendarAuthorized: Bool = false
    var lastSyncMessage: String = ""
    var showPastExams: Bool = false

    private let eventStore = EKEventStore()
    private let storageURL: URL
    private let classesStorageURL: URL
    private let filesStorageURL: URL

    private init() {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("Luma", isDirectory: true)
        let legacyDir = appSupport.appendingPathComponent("NotchIsland", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        // Seamless one-time migration from NotchIsland -> Luma so saved TKB & Exams stay intact
        for filename in ["exams.json", "classes.json", "imported_files.json"] {
            let newPath = dir.appendingPathComponent(filename)
            let oldPath = legacyDir.appendingPathComponent(filename)
            if !fm.fileExists(atPath: newPath.path), fm.fileExists(atPath: oldPath.path) {
                try? fm.copyItem(at: oldPath, to: newPath)
            }
        }

        self.storageURL = dir.appendingPathComponent("exams.json")
        self.classesStorageURL = dir.appendingPathComponent("classes.json")
        self.filesStorageURL = dir.appendingPathComponent("imported_files.json")

        loadFromDisk()
        checkCalendarAuthStatus()
    }

    var upcomingExams: [ExamItem] {
        let now = Date()
        return exams
            .filter { $0.endDate > now }
            .sorted { $0.startDate < $1.startDate }
    }

    var pastExams: [ExamItem] {
        let now = Date()
        return exams
            .filter { $0.endDate <= now }
            .sorted { $0.startDate > $1.startDate }
    }

    var displayedExams: [ExamItem] {
        if showPastExams || upcomingExams.isEmpty {
            return upcomingExams + pastExams
        }
        return upcomingExams
    }

    var nextExam: ExamItem? {
        upcomingExams.first ?? pastExams.first
    }

    struct SemesterSummary: Identifiable, Equatable {
        let id: String
        let label: String
        let startDate: Date
        let endDate: Date
        let classCount: Int
        let baseWeekNumber: Int
        let originMonday: Date

        var isActiveToday: Bool {
            let cal = Calendar.current
            let today = cal.startOfDay(for: Date())
            return today >= cal.startOfDay(for: startDate) && today <= cal.startOfDay(for: endDate)
        }
    }

    struct WeekSlot: Identifiable, Equatable {
        let index: Int          // 0-based index in semester
        let weekNumber: Int     // e.g. 1..20 or 22..43
        let monday: Date
        let sunday: Date

        var id: Int { index }

        var shortRangeLabel: String {
            let fmt = DateFormatter()
            fmt.dateFormat = "dd/MM"
            return "\(fmt.string(from: monday))–\(fmt.string(from: sunday))"
        }

        func date(forWeekday weekday: Int) -> Date {
            // weekday: 2=Mon(offset 0), 3=Tue(1), ..., 7=Sat(5), 1=Sun(6)
            let offset = (weekday == 1) ? 6 : (weekday - 2)
            return Calendar.current.date(byAdding: .day, value: offset, to: monday) ?? monday
        }
    }

    private static func mondayOfWeek(containing date: Date) -> Date {
        let cal = Calendar.current
        let dayStart = cal.startOfDay(for: date)
        let weekday = cal.component(.weekday, from: dayStart) // 1=Sun, 2=Mon..7=Sat
        let daysSinceMonday = (weekday == 1) ? 6 : (weekday - 2)
        return cal.date(byAdding: .day, value: -daysSinceMonday, to: dayStart) ?? dayStart
    }

    var availableSemesters: [SemesterSummary] {
        let grouped = Dictionary(grouping: classes, by: { $0.resolvedSemesterId })
        return grouped.compactMap { id, items -> SemesterSummary? in
            guard let first = items.first else { return nil }
            let minStart = items.map(\.validFrom).min() ?? first.validFrom
            let maxEnd = items.map(\.validUntil).max() ?? first.validUntil
            let explicitBaseWeek = items.compactMap(\.baseWeekNumber).first ?? 1
            let explicitOrigin = items.compactMap(\.semesterOriginDate).first ?? minStart
            let originMon = Self.mondayOfWeek(containing: explicitOrigin)
            return SemesterSummary(
                id: id,
                label: first.resolvedSemesterLabel,
                startDate: minStart,
                endDate: maxEnd,
                classCount: items.count,
                baseWeekNumber: explicitBaseWeek,
                originMonday: originMon
            )
        }
        .sorted { $0.startDate < $1.startDate }
    }

    var activeSemester: SemesterSummary? {
        let list = availableSemesters
        guard !list.isEmpty else { return nil }
        if let sel = selectedSemesterId, let match = list.first(where: { $0.id == sel }) {
            return match
        }
        if let ongoing = list.first(where: { $0.isActiveToday }) {
            return ongoing
        }
        let today = Calendar.current.startOfDay(for: Date())
        if let upcoming = list.first(where: { $0.startDate >= today }) {
            return upcoming
        }
        return list.last
    }

    var weeksInActiveSemester: [WeekSlot] {
        guard let sem = activeSemester else { return [] }
        let cal = Calendar.current
        let startMon = sem.originMonday
        let endMon = Self.mondayOfWeek(containing: sem.endDate)
        let diffDays = cal.dateComponents([.day], from: startMon, to: endMon).day ?? 0
        let totalWeeks = max(1, min(30, (diffDays / 7) + 1))

        return (0..<totalWeeks).map { idx in
            let mon = cal.date(byAdding: .day, value: idx * 7, to: startMon) ?? startMon
            let sun = cal.date(byAdding: .day, value: 6, to: mon) ?? mon
            return WeekSlot(index: idx, weekNumber: sem.baseWeekNumber + idx, monday: mon, sunday: sun)
        }
    }

    var activeWeekSlot: WeekSlot? {
        let weeks = weeksInActiveSemester
        guard !weeks.isEmpty else { return nil }
        if let idx = selectedWeekIndex, weeks.indices.contains(idx) {
            return weeks[idx]
        }
        let today = Calendar.current.startOfDay(for: Date())
        if let current = weeks.first(where: { today >= $0.monday && today <= $0.sunday }) {
            return current
        }
        return weeks.first
    }

    func selectSemester(_ id: String) {
        selectedSemesterId = id
        selectedWeekIndex = nil
    }

    func stepWeek(by delta: Int) {
        let weeks = weeksInActiveSemester
        guard !weeks.isEmpty, let cur = activeWeekSlot else { return }
        let next = max(0, min(weeks.count - 1, cur.index + delta))
        selectedWeekIndex = next
    }

    func jumpToCurrentWeek() {
        selectedWeekIndex = nil
    }

    var todayClasses: [ClassSession] {
        let now = Date()
        guard let sem = activeSemester, sem.isActiveToday else { return [] }
        return classes
            .filter { $0.resolvedSemesterId == sem.id && $0.occurs(on: now) }
            .sorted { ($0.startHour * 60 + $0.startMinute) < ($1.startHour * 60 + $1.startMinute) }
    }

    /// Classes strictly inside the active semester AND active selected week for a given weekday!
    func classes(forWeekday weekday: Int) -> [ClassSession] {
        guard let sem = activeSemester else { return [] }
        if let week = activeWeekSlot {
            let targetDate = week.date(forWeekday: weekday)
            return classes
                .filter { $0.resolvedSemesterId == sem.id && $0.occurs(on: targetDate) }
                .sorted { ($0.startHour * 60 + $0.startMinute) < ($1.startHour * 60 + $1.startMinute) }
        }
        return classes
            .filter { $0.resolvedSemesterId == sem.id && $0.weekday == weekday }
            .sorted { ($0.startHour * 60 + $0.startMinute) < ($1.startHour * 60 + $1.startMinute) }
    }

    var isShowingUpcomingSemesterTKB: Bool {
        guard let sem = activeSemester else { return false }
        return !sem.isActiveToday
    }

    var earliestTKBStartDateString: String? {
        guard let sem = activeSemester else { return nil }
        let fmt = DateFormatter()
        fmt.dateFormat = "dd/MM/yyyy"
        return fmt.string(from: sem.startDate)
    }

    func removeClass(id: String) {
        classes.removeAll { $0.id == id }
        saveToDisk()
    }

    func removeSemester(id: String) {
        classes.removeAll { $0.resolvedSemesterId == id }
        if selectedSemesterId == id {
            selectedSemesterId = nil
            selectedWeekIndex = nil
        }
        cleanupEmptyImportedFiles()
        saveToDisk()
        lastSyncMessage = "Đã xóa TKB kỳ đã chọn"
    }

    func removeImportedFile(id: String) {
        exams.removeAll { $0.sourceFileId == id }
        classes.removeAll { $0.sourceFileId == id }
        importedFiles.removeAll { $0.id == id }
        selectedWeekIndex = nil
        if let sel = selectedSemesterId, !availableSemesters.contains(where: { $0.id == sel }) {
            selectedSemesterId = nil
        }
        saveToDisk()
        lastSyncMessage = "Đã xóa file đã nhập"
    }

    func clearAllClasses() {
        classes.removeAll()
        importedFiles.removeAll { $0.examCount == 0 }
        selectedSemesterId = nil
        selectedWeekIndex = nil
        saveToDisk()
        lastSyncMessage = "Đã xóa toàn bộ TKB"
    }

    private func cleanupEmptyImportedFiles() {
        importedFiles.removeAll { file in
            let hasExams = exams.contains { $0.sourceFileId == file.id }
            let hasClasses = classes.contains { $0.sourceFileId == file.id }
            return !hasExams && !hasClasses
        }
    }

    struct UpcomingClassGlance: Equatable {
        let session: ClassSession
        let dayLabel: String // "Đang học", "Hôm nay", "Ngày mai"
        let isOngoing: Bool
    }

    var activeOrNextClassToday: ClassSession? {
        let now = Date()
        return todayClasses.first { cls in
            guard let range = cls.todayStartEnd(on: now) else { return false }
            return range.end > now
        }
    }

    /// Shows ongoing/next class today, OR tomorrow's first class if today's classes have already finished!
    var nextClassGlance: UpcomingClassGlance? {
        let now = Date()
        let cal = Calendar.current

        // 1. Check remaining/ongoing classes today across all active-today semesters
        let activeTodayClasses = classes
            .filter { $0.occurs(on: now, calendar: cal) }
            .sorted { ($0.startHour * 60 + $0.startMinute) < ($1.startHour * 60 + $1.startMinute) }

        if let todayNext = activeTodayClasses.first(where: { cls in
            guard let r = cls.todayStartEnd(on: now, calendar: cal) else { return false }
            return r.end > now
        }) {
            let ongoing: Bool = {
                guard let r = todayNext.todayStartEnd(on: now, calendar: cal) else { return false }
                return now >= r.start && now <= r.end
            }()
            return UpcomingClassGlance(
                session: todayNext,
                dayLabel: ongoing ? "Đang học" : "Hôm nay",
                isOngoing: ongoing
            )
        }

        // 2. If today's classes already finished (e.g. evening 18:27), show tomorrow's first class!
        if let tomorrow = cal.date(byAdding: .day, value: 1, to: now) {
            let tomorrowClasses = classes
                .filter { $0.occurs(on: tomorrow, calendar: cal) }
                .sorted { ($0.startHour * 60 + $0.startMinute) < ($1.startHour * 60 + $1.startMinute) }
            if let firstTomorrow = tomorrowClasses.first {
                return UpcomingClassGlance(
                    session: firstTomorrow,
                    dayLabel: "Ngày mai",
                    isOngoing: false
                )
            }
        }

        return nil
    }

    func importICS(from url: URL) -> Int {
        do {
            let fileId = "ics-\(UUID().uuidString)"
            let result = try ICSParser.parseAll(from: url, sourceFileId: fileId)
            if result.exams.isEmpty && result.classes.isEmpty {
                lastSyncMessage = "Không tìm thấy lịch thi hay TKB trong \(url.lastPathComponent)"
                return 0
            }

            // Replace any previous import with the exact same filename to avoid duplicates
            if let existing = importedFiles.first(where: { $0.fileName == url.lastPathComponent }) {
                exams.removeAll { $0.sourceFileId == existing.id }
                classes.removeAll { $0.sourceFileId == existing.id }
                importedFiles.removeAll { $0.id == existing.id }
            }

            if !result.exams.isEmpty {
                mergeExams(result.exams)
                scheduleNotifications(for: upcomingExams)
            }
            if !result.classes.isEmpty {
                mergeClasses(result.classes)
                if let importedSemId = result.classes.first?.resolvedSemesterId {
                    selectedSemesterId = importedSemId
                    selectedWeekIndex = nil
                }
            }

            let record = ImportedICSFile(
                id: fileId,
                fileName: url.lastPathComponent,
                semesterLabel: result.semesterLabel ?? (result.exams.isEmpty ? "TKB" : "Lịch Thi"),
                examCount: result.exams.count,
                classCount: result.classes.count,
                importedAt: Date()
            )
            importedFiles.insert(record, at: 0)
            saveToDisk()

            if !result.exams.isEmpty && !result.classes.isEmpty {
                lastSyncMessage = "Đã nhập \(result.exams.count) môn thi & \(result.classes.count) buổi TKB"
            } else if !result.exams.isEmpty {
                lastSyncMessage = "Đã nhập \(result.exams.count) môn thi từ \(url.lastPathComponent)"
            } else {
                lastSyncMessage = "Đã nhập \(result.classes.count) buổi học TKB từ \(url.lastPathComponent)"
            }
            return result.exams.count + result.classes.count
        } catch {
            lastSyncMessage = "Lỗi đọc file .ics: \(error.localizedDescription)"
            return 0
        }
    }

    func removeExam(id: String) {
        exams.removeAll { $0.id == id }
        cleanupEmptyImportedFiles()
        saveToDisk()
    }

    func clearAll() {
        exams.removeAll()
        classes.removeAll()
        importedFiles.removeAll()
        selectedSemesterId = nil
        selectedWeekIndex = nil
        saveToDisk()
        lastSyncMessage = "Đã xóa danh sách lịch thi & TKB"
    }

    private func mergeExams(_ incoming: [ExamItem]) {
        var map = Dictionary(uniqueKeysWithValues: exams.map { ($0.id, $0) })
        for item in incoming {
            map[item.id] = item
        }
        exams = Array(map.values).sorted { $0.startDate < $1.startDate }
        saveToDisk()
    }

    private func mergeClasses(_ incoming: [ClassSession]) {
        var map = Dictionary(uniqueKeysWithValues: classes.map { ($0.id, $0) })
        for item in incoming {
            map[item.id] = item
        }
        classes = Array(map.values)
        saveToDisk()
    }

    private func checkCalendarAuthStatus() {
        let status = EKEventStore.authorizationStatus(for: .event)
        calendarAuthorized = (status == .fullAccess)
        if calendarAuthorized && AppSettings.shared.enableCalendarSync {
            syncFromAppleCalendar()
        }
    }

    func requestCalendarAccessAndSync() {
        Task {
            do {
                let granted = try await eventStore.requestFullAccessToEvents()
                self.calendarAuthorized = granted
                if granted {
                    self.syncFromAppleCalendar()
                } else {
                    self.lastSyncMessage = "Chưa được cấp quyền đọc Apple Calendar"
                }
            } catch {
                self.lastSyncMessage = "Lỗi Calendar: \(error.localizedDescription)"
            }
        }
    }

    func syncFromAppleCalendar() {
        let status = EKEventStore.authorizationStatus(for: .event)
        guard status == .fullAccess else {
            requestCalendarAccessAndSync()
            return
        }
        calendarAuthorized = true

        let keyword = AppSettings.shared.calendarFilterKeyword.lowercased()
        let allCalendars = eventStore.calendars(for: .event)
        let examCalendars = allCalendars.filter { cal in
            let title = cal.title.lowercased()
            return title.contains("lịch thi") || title.contains("exam") || (!keyword.isEmpty && title.contains(keyword))
        }

        let targetCalendars = examCalendars.isEmpty ? allCalendars : examCalendars
        let start = Calendar.current.date(byAdding: .day, value: -14, to: Date()) ?? Date()
        let end = Calendar.current.date(byAdding: .month, value: 9, to: Date()) ?? Date()
        let predicate = eventStore.predicateForEvents(withStart: start, end: end, calendars: targetCalendars)
        let events = eventStore.events(matching: predicate)

        var imported: [ExamItem] = []
        for ev in events {
            let title = ev.title ?? ""
            let isInDedicatedExamCal = examCalendars.contains { $0.calendarIdentifier == ev.calendar.calendarIdentifier }
            let upper = title.uppercased()
            let looksLikeExam = upper.contains("THI GK") || upper.contains("THI CK") || upper.contains("📝 THI") || upper.contains("EXAM")
            guard isInDedicatedExamCal || looksLikeExam else { continue }
            guard !ev.hasRecurrenceRules else { continue }

            let parsed = ICSParser.parseSummaryAndDescription(
                summary: title,
                location: ev.location ?? "",
                description: ev.notes ?? ""
            )
            let item = ExamItem(
                id: "cal-\(ev.eventIdentifier ?? UUID().uuidString)",
                examType: parsed.examType,
                courseCode: parsed.courseCode,
                courseName: parsed.courseName,
                room: parsed.room,
                locationFull: ev.location ?? "",
                groupInfo: parsed.groupInfo,
                examFormat: parsed.examFormat,
                startDate: ev.startDate,
                endDate: ev.endDate,
                alarmCount: max(ev.alarms?.count ?? 0, 4),
                source: "calendar"
            )
            imported.append(item)
        }

        if !imported.isEmpty {
            mergeExams(imported)
            lastSyncMessage = "Đồng bộ \(imported.count) môn từ Apple Calendar"
            scheduleNotifications(for: upcomingExams)
        } else {
            lastSyncMessage = "Không thấy lịch thi mới trong Apple Calendar"
        }
    }

    private func scheduleNotifications(for items: [ExamItem]) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let milestones: [(String, TimeInterval, String)] = [
                ("7d", -7 * 86400, "📚 Còn 7 ngày thi"),
                ("3d", -3 * 86400, "🔥 Còn 3 ngày thi — Ôn nước rút!"),
                ("1d", -1 * 86400, "🎒 Ngày mai thi — Chuẩn bị thẻ SV, máy tính, ngủ sớm!"),
                ("2h", -2 * 3600, "⏰ Còn 2 tiếng nữa thi — Xuất phát đi thi!")
            ]

            for item in items {
                for (tag, offset, prefix) in milestones {
                    let fireDate = item.startDate.addingTimeInterval(offset)
                    guard fireDate > Date() else { continue }

                    let content = UNMutableNotificationContent()
                    content.title = "\(prefix): \(item.courseCode)"
                    content.body = "\(item.examType) \(item.courseName) · Phòng \(item.room) (\(item.startTimeString))"
                    content.sound = .default

                    let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
                    let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
                    let req = UNNotificationRequest(identifier: "exam-\(item.id)-\(tag)", content: content, trigger: trigger)
                    center.add(req)
                }
            }
        }
    }

    private func saveToDisk() {
        do {
            let data = try JSONEncoder().encode(exams)
            try data.write(to: storageURL, options: .atomic)
            let clsData = try JSONEncoder().encode(classes)
            try clsData.write(to: classesStorageURL, options: .atomic)
            let filesData = try JSONEncoder().encode(importedFiles)
            try filesData.write(to: filesStorageURL, options: .atomic)
        } catch {
            // Ignore write errors silently
        }
    }

    private func loadFromDisk() {
        if let data = try? Data(contentsOf: storageURL),
           let decoded = try? JSONDecoder().decode([ExamItem].self, from: data) {
            exams = decoded.sorted { $0.startDate < $1.startDate }
        }
        if let clsData = try? Data(contentsOf: classesStorageURL),
           let decodedCls = try? JSONDecoder().decode([ClassSession].self, from: clsData) {
            classes = decodedCls
        }
        if let filesData = try? Data(contentsOf: filesStorageURL),
           let decodedFiles = try? JSONDecoder().decode([ImportedICSFile].self, from: filesData) {
            importedFiles = decodedFiles
        }
    }
}
