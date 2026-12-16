import Foundation
import SwiftUI

enum ExamUrgency: Equatable, Sendable {
    case urgent      // < 24h
    case soon        // 1 - 3 days
    case upcoming    // > 3 days
    case past

    var badgeText: String {
        switch self {
        case .urgent: return "<24h"
        case .soon: return "1–3 ngày"
        case .upcoming: return ">3 ngày"
        case .past: return "Đã thi"
        }
    }

    var accentColor: Color {
        switch self {
        case .urgent: return Color(red: 1.0, green: 0.27, blue: 0.23)
        case .soon: return Color(red: 1.0, green: 0.62, blue: 0.04)
        case .upcoming: return Color(red: 0.24, green: 0.62, blue: 1.0)
        case .past: return Color.gray
        }
    }
}

struct ExamItem: Identifiable, Codable, Equatable, Sendable {
    let id: String
    var examType: String       // e.g. "THI GK", "THI CK"
    var courseCode: String     // e.g. "IT013IU"
    var courseName: String     // e.g. "Algorithms & Data Structures"
    var room: String           // e.g. "A1.208"
    var locationFull: String   // e.g. "A1.208 · Cơ sở IU"
    var groupInfo: String      // e.g. "Tổ 001" or "Ghép 03"
    var examFormat: String     // e.g. "Thi tập trung"
    var startDate: Date
    var endDate: Date
    var alarmCount: Int
    var source: String         // "ics" or "calendar"
    var sourceFileId: String? = nil

    func urgency(relativeTo now: Date = Date()) -> ExamUrgency {
        let diff = startDate.timeIntervalSince(now)
        if diff < 0 { return .past }
        if diff <= 24 * 3600 { return .urgent }
        if diff <= 3 * 24 * 3600 { return .soon }
        return .upcoming
    }

    func countdownText(relativeTo now: Date = Date()) -> String {
        let diff = startDate.timeIntervalSince(now)
        if diff <= 0 {
            if endDate > now { return "Đang thi" }
            return "Đã qua"
        }
        let totalMinutes = Int(diff / 60)
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        let days = hours / 24

        if days >= 1 {
            return "Còn \(days) ngày"
        } else if hours >= 1 {
            return minutes > 0 ? "Còn \(hours)g \(minutes)p" : "Còn \(hours) giờ"
        } else {
            return "Còn \(max(1, minutes)) phút"
        }
    }

    func compactPillText(relativeTo now: Date = Date()) -> String {
        let diff = startDate.timeIntervalSince(now)
        let code = courseCode.isEmpty ? examType : courseCode
        if diff <= 0 {
            return "\(code) · Now"
        }
        let hours = Int(diff / 3600)
        let days = hours / 24
        if days >= 1 {
            return "\(code) · \(days)d"
        } else {
            return "\(code) · \(max(1, hours))h"
        }
    }

    var timeRangeString: String {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        return "\(fmt.string(from: startDate))–\(fmt.string(from: endDate))"
    }

    var shortDateString: String {
        let fmt = DateFormatter()
        fmt.dateFormat = "dd/MM"
        return fmt.string(from: startDate)
    }

    var startTimeString: String {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        return fmt.string(from: startDate)
    }

    var detailSubtitle: String {
        var parts: [String] = []
        if !room.isEmpty { parts.append("Phòng \(room)") }
        if !groupInfo.isEmpty { parts.append(groupInfo) }
        parts.append("\(shortDateString) · \(timeRangeString)")
        return parts.joined(separator: " · ")
    }

    var glanceFooter: String {
        var parts: [String] = []
        if !room.isEmpty { parts.append("Phòng \(room)") }
        if !groupInfo.isEmpty { parts.append(groupInfo) }
        if !examFormat.isEmpty { parts.append(examFormat) }
        return parts.joined(separator: " · ")
    }
}

struct ClassSession: Identifiable, Codable, Equatable, Sendable {
    let id: String
    var courseCode: String      // e.g. "MP001IU"
    var courseName: String      // e.g. "Military Education"
    var room: String            // e.g. "A1.208" or "Khác"
    var periodInfo: String      // e.g. "Tiết 1–5"
    var weekday: Int            // Calendar weekday (1=Sun, 2=Mon..7=Sat)
    var startHour: Int
    var startMinute: Int
    var endHour: Int
    var endMinute: Int
    var validFrom: Date
    var validUntil: Date
    var semesterId: String?     // e.g. "HK2-2026-2027" or explicit X-HCMIU-SEMESTER
    var semesterLabel: String?  // e.g. "HK2 26–27"
    var baseWeekNumber: Int?    // e.g. 22 (from X-HCMIU-WEEK-START:22)
    var semesterOriginDate: Date? // Monday of baseWeekNumber (from X-HCMIU-TERM-START)
    var excludedDayKeys: [String]? // ["2027-02-08", ...] from EXDATE
    var sourceFileId: String?

    var resolvedSemesterId: String {
        if let semesterId, !semesterId.isEmpty { return semesterId }
        return Self.inferSemesterInfo(from: validFrom, until: validUntil).id
    }

    var resolvedSemesterLabel: String {
        if let semesterLabel, !semesterLabel.isEmpty { return semesterLabel }
        return Self.inferSemesterInfo(from: validFrom, until: validUntil).label
    }

    static func inferSemesterInfo(from start: Date, until end: Date) -> (id: String, label: String) {
        let cal = Calendar.current
        let year = cal.component(.year, from: start)
        let month = cal.component(.month, from: start)
        if month >= 8 {
            let y1 = year % 100
            let y2 = (year + 1) % 100
            return ("HK1-\(year)-\(year + 1)", "HK1 \(y1)–\(y2)")
        } else if month <= 5 {
            let y1 = (year - 1) % 100
            let y2 = year % 100
            return ("HK2-\(year - 1)-\(year)", "HK2 \(y1)–\(y2)")
        } else {
            let y1 = (year - 1) % 100
            let y2 = year % 100
            return ("HK3-\(year - 1)-\(year)", "HK Hè \(y1)–\(y2)")
        }
    }

    func occurs(on date: Date, calendar: Calendar = .current) -> Bool {
        let dayStart = calendar.startOfDay(for: date)
        let fromDay = calendar.startOfDay(for: validFrom)
        let untilDay = calendar.startOfDay(for: validUntil)
        guard dayStart >= fromDay && dayStart <= untilDay else { return false }
        guard calendar.component(.weekday, from: date) == weekday else { return false }
        if let excluded = excludedDayKeys, !excluded.isEmpty {
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.dateFormat = "yyyy-MM-dd"
            if excluded.contains(fmt.string(from: dayStart)) {
                return false
            }
        }
        return true
    }

    func todayStartEnd(on date: Date, calendar: Calendar = .current) -> (start: Date, end: Date)? {
        var sComps = calendar.dateComponents([.year, .month, .day], from: date)
        sComps.hour = startHour
        sComps.minute = startMinute
        var eComps = sComps
        eComps.hour = endHour
        eComps.minute = endMinute
        guard let s = calendar.date(from: sComps), let e = calendar.date(from: eComps) else { return nil }
        return (s, e)
    }

    var timeRangeString: String {
        String(format: "%02d:%02d–%02d:%02d", startHour, startMinute, endHour, endMinute)
    }
}

struct ImportedICSFile: Identifiable, Codable, Equatable, Sendable {
    let id: String
    var fileName: String
    var semesterLabel: String
    var examCount: Int
    var classCount: Int
    var importedAt: Date
}
