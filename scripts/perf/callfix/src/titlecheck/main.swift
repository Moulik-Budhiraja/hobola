// Runs Hobola's own MeetingPages rules on page titles: one per line on stdin.
while let line = readLine() {
    let tab = MeetingPages.Tab(title: line, url: "127.0.0.1:3918/meet.html", isUsingMicrophone: true, isSelected: true)
    print("\(MeetingPages.service(url: nil, title: line) ?? "nil")\t| meeting(in:) = \(MeetingPages.meeting(in: [tab]) ?? "nil")\t| \(line)")
}
