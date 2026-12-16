import Foundation

struct ICSImportResult: Sendable {
    var exams: [ExamItem]
    var classes: [ClassSession]
    var semesterLabel: String?
}

enum ICSParser {
    static func parseAll(from url: URL, sourceFileId: String? = nil) throws -> ICSImportResult {
        let content = try String(contentsOf: url, encoding: .utf8)
        return parseAll(from: content, sourceFileId: sourceFileId)
    }

    static func parseExams(from url: URL) throws -> [ExamItem] {
        try parseAll(from: url).exams
    }

    static func parseExams(from rawContent: String) -> [ExamItem] {
        parseAll(from: rawContent).exams
    }

    static func parseAll(from rawContent: String, sourceFileId: String? = nil) -> ICSImportResult {
        let unfolded = unfoldLines(rawContent)
        var exams: [ExamItem] = []
        var classes: [ClassSession] = []

        var inEvent = false
        var inAlarm = false
        var calendarSemesterHeader: String? = nil
        var calendarTermIdHeader: String? = nil
        var calendarBaseWeekNumber: Int? = nil
        var calendarTermStartDate: Date? = nil
        var uid = ""
        var summary = ""
        var location = ""
        var description = ""
        var categories = ""
        var dtStartRaw = ""
        var dtEndRaw = ""
        var rruleRaw = ""
        var exdateRaws: [String] = []
        var alarmCount = 0

        for line in unfolded {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == "BEGIN:VEVENT" {
                inEvent = true
                inAlarm = false
                uid = ""
                summary = ""
                location = ""
                description = ""
                categories = ""
                dtStartRaw = ""
                dtEndRaw = ""
                rruleRaw = ""
                exdateRaws = []
                alarmCount = 0
                continue
            }
            if trimmed == "END:VEVENT" {
                if inEvent {
                    let s = unescapeICS(summary)
                    let loc = unescapeICS(location)
                    let desc = unescapeICS(description)
                    let hasRRule = !rruleRaw.isEmpty

                    if isExamEvent(uid: uid, summary: s, categories: categories, hasRRule: hasRRule) {
                        if var item = buildExamItem(
                            uid: uid,
                            summary: s,
                            location: loc,
                            description: desc,
                            categories: categories,
                            dtStartRaw: dtStartRaw,
                            dtEndRaw: dtEndRaw,
                            alarmCount: alarmCount
                        ) {
                            item.sourceFileId = sourceFileId
                            exams.append(item)
                        }
                    } else if var cls = buildClassSession(
                        uid: uid,
                        summary: s,
                        location: loc,
                        description: desc,
                        dtStartRaw: dtStartRaw,
                        dtEndRaw: dtEndRaw,
                        rruleRaw: rruleRaw,
                        exdateRaws: exdateRaws,
                        calendarSemesterHeader: calendarSemesterHeader,
                        calendarTermIdHeader: calendarTermIdHeader,
                        calendarBaseWeekNumber: calendarBaseWeekNumber,
                        calendarTermStartDate: calendarTermStartDate
                    ) {
                        cls.sourceFileId = sourceFileId
                        classes.append(cls)
                    }
                }
                inEvent = false
                inAlarm = false
                continue
            }
            if !inEvent {
                if let colonIdx = trimmed.firstIndex(of: ":") {
                    let keyPart = String(trimmed[..<colonIdx]).uppercased()
                    let val = String(trimmed[trimmed.index(after: colonIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if keyPart == "X-HCMIU-SEMESTER" || keyPart == "X-WR-SEMESTER" {
                        calendarSemesterHeader = unescapeICS(val)
                    } else if keyPart == "X-HCMIU-TERM-ID" {
                        calendarTermIdHeader = unescapeICS(val)
                    } else if keyPart == "X-HCMIU-WEEK-START" {
                        calendarBaseWeekNumber = Int(val)
                    } else if keyPart == "X-HCMIU-TERM-START" {
                        let isoFmt = DateFormatter()
                        isoFmt.locale = Locale(identifier: "en_US_POSIX")
                        isoFmt.dateFormat = "yyyy-MM-dd"
                        calendarTermStartDate = isoFmt.date(from: val) ?? parseICSDate(line: "DTSTART:\(val)")
                    }
                }
                continue
            }

            if trimmed == "BEGIN:VALARM" {
                inAlarm = true
                alarmCount += 1
                continue
            }
            if trimmed == "END:VALARM" {
                inAlarm = false
                continue
            }
            guard !inAlarm else { continue }

            if let colonIdx = trimmed.firstIndex(of: ":") {
                let keyPart = String(trimmed[..<colonIdx]).uppercased()
                let valuePart = String(trimmed[trimmed.index(after: colonIdx)...])

                if keyPart == "UID" {
                    uid = valuePart
                } else if keyPart == "SUMMARY" || keyPart.hasPrefix("SUMMARY;") {
                    summary = valuePart
                } else if keyPart == "LOCATION" || keyPart.hasPrefix("LOCATION;") {
                    location = valuePart
                } else if keyPart == "DESCRIPTION" || keyPart.hasPrefix("DESCRIPTION;") {
                    description = valuePart
                } else if keyPart == "CATEGORIES" || keyPart.hasPrefix("CATEGORIES;") {
                    categories = valuePart.uppercased()
                } else if keyPart == "DTSTART" || keyPart.hasPrefix("DTSTART;") {
                    dtStartRaw = trimmed
                } else if keyPart == "DTEND" || keyPart.hasPrefix("DTEND;") {
                    dtEndRaw = trimmed
                } else if keyPart == "RRULE" {
                    rruleRaw = valuePart.uppercased()
                } else if keyPart == "EXDATE" || keyPart.hasPrefix("EXDATE;") {
                    exdateRaws.append(trimmed)
                }
            }
        }

        let resolvedSemLabel = calendarSemesterHeader ?? classes.first?.resolvedSemesterLabel
        return ICSImportResult(
            exams: exams.sorted { $0.startDate < $1.startDate },
            classes: classes,
            semesterLabel: resolvedSemLabel
        )
    }

    private static func unfoldLines(_ text: String) -> [String] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let rawLines = normalized.components(separatedBy: "\n")
        var result: [String] = []
        for line in rawLines {
            if (line.hasPrefix(" ") || line.hasPrefix("\t")), !result.isEmpty {
                result[result.count - 1] += String(line.dropFirst())
            } else {
                result.append(line)
            }
        }
        return result
    }

    private static func unescapeICS(_ str: String) -> String {
        str
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\,", with: ",")
            .replacingOccurrences(of: "\\;", with: ";")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }

    private static func isExamEvent(uid: String, summary: String, categories: String, hasRRule: Bool) -> Bool {
        if categories.contains("EXAM") { return true }
        if categories.contains("CLASS") || categories.contains("TKB") { return false }
        if uid.lowercased().contains("exam") { return true }
        if uid.lowercased().contains("class") { return false }
        let upper = summary.uppercased()
        if upper.contains("THI GK") || upper.contains("THI CK") || upper.contains("LỊCH THI") || upper.contains("EXAM") || upper.contains("FINAL") || upper.contains("MIDTERM") {
            return true
        }
        return !hasRRule
    }

    private static func buildExamItem(
        uid: String,
        summary: String,
        location: String,
        description: String,
        categories: String,
        dtStartRaw: String,
        dtEndRaw: String,
        alarmCount: Int
    ) -> ExamItem? {
        guard let startDate = parseICSDate(line: dtStartRaw) else { return nil }
        let endDate = parseICSDate(line: dtEndRaw) ?? startDate.addingTimeInterval(90 * 60)

        let parsed = parseSummaryAndDescription(summary: summary, location: location, description: description, categories: categories)
        let stableId = uid.isEmpty ? "\(parsed.courseCode)-\(Int(startDate.timeIntervalSince1970))" : uid

        return ExamItem(
            id: stableId,
            examType: parsed.examType,
            courseCode: parsed.courseCode,
            courseName: parsed.courseName,
            room: parsed.room,
            locationFull: location,
            groupInfo: parsed.groupInfo,
            examFormat: parsed.examFormat,
            startDate: startDate,
            endDate: endDate,
            alarmCount: max(alarmCount, 4),
            source: "ics"
        )
    }

    private static func buildClassSession(
        uid: String,
        summary: String,
        location: String,
        description: String,
        dtStartRaw: String,
        dtEndRaw: String,
        rruleRaw: String,
        exdateRaws: [String],
        calendarSemesterHeader: String?,
        calendarTermIdHeader: String?,
        calendarBaseWeekNumber: Int?,
        calendarTermStartDate: Date?
    ) -> ClassSession? {
        guard let startDate = parseICSDate(line: dtStartRaw) else { return nil }
        let endDate = parseICSDate(line: dtEndRaw) ?? startDate.addingTimeInterval(90 * 60)

        let parsed = parseSummaryAndDescription(summary: summary, location: location, description: description)
        let cal = Calendar.current
        let weekday = cal.component(.weekday, from: startDate)
        let startComps = cal.dateComponents([.hour, .minute], from: startDate)
        let endComps = cal.dateComponents([.hour, .minute], from: endDate)

        var validFrom = startDate
        var untilDate = cal.date(byAdding: .month, value: 5, to: startDate) ?? endDate
        if let range = rruleRaw.range(of: "UNTIL=") {
            let rawUntil = String(rruleRaw[range.upperBound...]).components(separatedBy: ";").first ?? ""
            if let parsedUntil = parseICSDate(line: "DTEND:\(rawUntil)") {
                untilDate = parsedUntil
            }
        }

        var periodInfo = ""
        var explicitSemester: String? = calendarSemesterHeader
        let isoDayFmt = DateFormatter()
        isoDayFmt.locale = Locale(identifier: "en_US_POSIX")
        isoDayFmt.dateFormat = "yyyy-MM-dd"

        for line in description.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = t.lowercased()
            if lower.hasPrefix("tiết:") {
                let raw = String(t.dropFirst("tiết:".count)).trimmingCharacters(in: .whitespaces)
                let clean = raw.components(separatedBy: "(").first?.trimmingCharacters(in: .whitespaces) ?? raw
                if !clean.isEmpty { periodInfo = "Tiết \(clean)" }
            } else if lower.hasPrefix("học kỳ:") {
                let val = String(t.dropFirst("học kỳ:".count)).trimmingCharacters(in: .whitespaces)
                if !val.isEmpty { explicitSemester = val }
            } else if lower.hasPrefix("giai đoạn:") {
                let val = String(t.dropFirst("giai đoạn:".count)).trimmingCharacters(in: .whitespaces)
                let parts = val
                    .replacingOccurrences(of: "→", with: "->")
                    .components(separatedBy: "->")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                if parts.count == 2 {
                    if let d1 = isoDayFmt.date(from: parts[0]) { validFrom = d1 }
                    if let d2 = isoDayFmt.date(from: parts[1]) { untilDate = d2 }
                }
            }
        }

        // Parse EXDATE holiday exclusions into ["yyyy-MM-dd"]
        var excludedDays: [String] = []
        for exLine in exdateRaws {
            if let colonIdx = exLine.firstIndex(of: ":") {
                let prefix = String(exLine[..<colonIdx])
                let vals = String(exLine[exLine.index(after: colonIdx)...]).components(separatedBy: ",")
                for v in vals {
                    if let d = parseICSDate(line: "\(prefix):\(v.trimmingCharacters(in: .whitespaces))") {
                        excludedDays.append(isoDayFmt.string(from: d))
                    }
                }
            }
        }

        let inferred = ClassSession.inferSemesterInfo(from: validFrom, until: untilDate)
        let semId = calendarTermIdHeader ?? explicitSemester ?? inferred.id
        let semLabel = Self.shortenSemesterLabel(explicitSemester ?? inferred.label)

        let stableId = uid.isEmpty ? "class-\(semId)-\(parsed.courseCode)-\(weekday)-\(startComps.hour ?? 8)" : uid
        return ClassSession(
            id: stableId,
            courseCode: parsed.courseCode,
            courseName: parsed.courseName,
            room: location.trimmingCharacters(in: .whitespacesAndNewlines),
            periodInfo: periodInfo,
            weekday: weekday,
            startHour: startComps.hour ?? 8,
            startMinute: startComps.minute ?? 0,
            endHour: endComps.hour ?? 9,
            endMinute: endComps.minute ?? 30,
            validFrom: validFrom,
            validUntil: untilDate,
            semesterId: semId,
            semesterLabel: semLabel,
            baseWeekNumber: calendarBaseWeekNumber,
            semesterOriginDate: calendarTermStartDate,
            excludedDayKeys: excludedDays.isEmpty ? nil : excludedDays,
            sourceFileId: nil
        )
    }

    private static func shortenSemesterLabel(_ raw: String) -> String {
        // e.g. "Học kỳ 2 - Năm học 2026-2027" -> "HK2 26–27"
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.replacingOccurrences(of: "Học kỳ ", with: "HK")
        s = s.replacingOccurrences(of: " - Năm học ", with: " ")
        s = s.replacingOccurrences(of: "Năm học ", with: "")
        s = s.replacingOccurrences(of: "202", with: "2")
        s = s.replacingOccurrences(of: "-", with: "–")
        return s
    }

    static func parseSummaryAndDescription(
        summary: String,
        location: String,
        description: String,
        categories: String = ""
    ) -> (examType: String, courseCode: String, courseName: String, room: String, groupInfo: String, examFormat: String) {
        var clean = summary
            .replacingOccurrences(of: "📝", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var examType = "THI"
        if categories.contains("GK") || clean.uppercased().contains("THI GK") {
            examType = "THI GK"
        } else if categories.contains("CK") || clean.uppercased().contains("THI CK") {
            examType = "THI CK"
        }

        for prefix in ["THI GK", "THI CK", "LỊCH THI GK", "LỊCH THI CK", "THI"] {
            if clean.uppercased().hasPrefix(prefix) {
                clean = String(clean.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }

        var courseCode = ""
        if let openBracket = clean.firstIndex(of: "["),
           let closeBracket = clean.firstIndex(of: "]"),
           openBracket < closeBracket {
            courseCode = String(clean[clean.index(after: openBracket)..<closeBracket]).trimmingCharacters(in: .whitespaces)
            clean.removeSubrange(openBracket...closeBracket)
            clean = clean.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var room = ""
        if let openParen = clean.lastIndex(of: "("),
           let closeParen = clean.lastIndex(of: ")"),
           openParen < closeParen,
           clean.index(after: closeParen) == clean.endIndex {
            room = String(clean[clean.index(after: openParen)..<closeParen]).trimmingCharacters(in: .whitespaces)
            clean.removeSubrange(openParen...closeParen)
            clean = clean.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if room.isEmpty, !location.isEmpty {
            let locParts = location.components(separatedBy: "·").first?.components(separatedBy: "-").first ?? location
            room = locParts
                .replacingOccurrences(of: "Phòng thi", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var toThi = ""
        var ghepThi = ""
        var examFormat = ""

        for line in description.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.lowercased().hasPrefix("tổ thi:") {
                let val = t.dropFirst("tổ thi:".count).trimmingCharacters(in: .whitespaces)
                if !val.isEmpty { toThi = "Tổ \(val)" }
            } else if t.lowercased().hasPrefix("ghép thi:") {
                let val = t.dropFirst("ghép thi:".count).trimmingCharacters(in: .whitespaces)
                if !val.isEmpty { ghepThi = "Ghép \(val)" }
            } else if t.lowercased().hasPrefix("hình thức") {
                if let idx = t.firstIndex(of: ":") {
                    examFormat = String(t[t.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
                }
            } else if room.isEmpty && t.lowercased().hasPrefix("phòng thi:") {
                room = String(t.dropFirst("phòng thi:".count)).trimmingCharacters(in: .whitespaces)
            }
        }

        let groupInfo = !toThi.isEmpty ? toThi : ghepThi
        let courseName = clean.isEmpty ? summary : clean

        return (examType, courseCode, courseName, room, groupInfo, examFormat)
    }

    private static func parseICSDate(line: String) -> Date? {
        guard let colonIdx = line.firstIndex(of: ":") else { return nil }
        let meta = String(line[..<colonIdx])
        let value = String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)

        var tz = TimeZone.current
        if value.hasSuffix("Z") {
            tz = TimeZone(secondsFromGMT: 0) ?? .current
        } else if let range = meta.range(of: "TZID=") {
            let tzName = String(meta[range.upperBound...]).components(separatedBy: ";").first ?? ""
            if let parsedTZ = TimeZone(identifier: tzName) {
                tz = parsedTZ
            }
        }

        let cleanVal = value.replacingOccurrences(of: "Z", with: "")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = tz

        for format in ["yyyyMMdd'T'HHmmss", "yyyyMMdd"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: cleanVal) {
                return date
            }
        }
        return nil
    }
}
