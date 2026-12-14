import Foundation

@main struct LocalCalendarProtectionCheck {
    static func main() {
        precondition(LocalCalendarProtection.shouldMirror(isAllDay: false, isCancelled: false, isFree: false, isDeclined: false, title: "Reunión"))
        precondition(!LocalCalendarProtection.shouldMirror(isAllDay: true, isCancelled: false, isFree: false, isDeclined: false, title: "Reunión"))
        precondition(!LocalCalendarProtection.shouldMirror(isAllDay: false, isCancelled: true, isFree: false, isDeclined: false, title: "Reunión"))
        precondition(!LocalCalendarProtection.shouldMirror(isAllDay: false, isCancelled: false, isFree: true, isDeclined: false, title: "Reunión"))
        precondition(!LocalCalendarProtection.shouldMirror(isAllDay: false, isCancelled: false, isFree: false, isDeclined: true, title: "Reunión"))
        precondition(!LocalCalendarProtection.shouldMirror(isAllDay: false, isCancelled: false, isFree: false, isDeclined: false, title: "Ocupado"))
        print("Local calendar protection rules passed")
    }
}
