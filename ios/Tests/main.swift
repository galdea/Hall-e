import Foundation

let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
defer { try? FileManager.default.removeItem(at: root) }
let store = Library(root: root)
let initial = try store.meetings()
precondition(initial.isEmpty)
for invalid in [" ", "..", "../otro", ".oculto", "dos/nombres", String(repeating: "ñ", count: 101)] {
    precondition((try? store.destination(project: invalid)) == nil)
}
let first = try store.destination(project: "  Café  ")
let second = try store.destination(project: "Café")
precondition(first != second)
try Data("fixture".utf8).write(to: first)
try Data("fixture2".utf8).write(to: second)
let meetings = try Library(root: root).meetings()
precondition(meetings.count == 2 && meetings.allSatisfy { $0.project == "Café" })
try "Hola, hello.".write(to: meetings[0].notes, atomically: true, encoding: .utf8)
let reopened = try store.meetings()
precondition(reopened == meetings)
let original = try Data(contentsOf: first)
precondition(original == Data("fixture".utf8))
print("Library OK: empty, invalid names, isolated audio, reopen, separate transcript")
