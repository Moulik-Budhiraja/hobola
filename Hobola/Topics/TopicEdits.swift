import Foundation

// Changes the owner makes to topics by hand. They work on the stored value
// alone, so `TopicStore` saves what they return.

extension Topic {
    /// Takes the title the owner gave `saved`, over whatever a run wrote.
    mutating func keepManualTitle(of saved: Topic) {
        guard let manual = saved.manualTitle else { return }
        title = manual
        manualTitle = manual
    }
}

extension TopicStore.Stored {
    /// Adds a cut at `time`. The open topic isn't final, so its lines from
    /// the cut on, other than ones filed by hand, go back to be sorted
    /// again by the runs after the cut. False when the cut is already there.
    mutating func addCut(_ time: Date, segmentTimes: [UUID: Date]) -> Bool {
        guard !(cuts ?? []).contains(time) else { return false }
        cuts = ((cuts ?? []) + [time]).sorted()
        lastCut = max(lastCut ?? time, time)
        if let open = topics.last(where: { !$0.isClosed }), open.callId == nil {
            let after = assignments.filter { key, assignment in
                guard assignment.topic == open.id, assignment.isManual != true,
                    let id = UUID(uuidString: key), let start = segmentTimes[id]
                else { return false }
                return start >= time
            }
            if !after.isEmpty {
                for key in after.keys { assignments.removeValue(forKey: key) }
                refreshLineTimes(for: [open.id], segmentTimes: segmentTimes)
            }
        }
        return true
    }

    /// A cut made while `run` was going, before where the run stops, which
    /// it must not file lines past: lines after it wait for later runs.
    func cutBefore(_ run: RunState) -> Date? {
        guard let earliest = cuts?.min() else { return nil }
        if let stop = run.cut, earliest >= stop { return nil }
        return earliest
    }

    /// Reaches each cut with nothing before it left to sort: every cut
    /// before `firstUnsorted`, or every cut when nothing is unsorted. The
    /// topic open at the cut is closed there, unless it started at or after
    /// it. False when there was no such cut.
    mutating func finishCuts(firstUnsorted: Date?, now: Date = Date()) -> Bool {
        let reached = (cuts ?? []).filter { cut in firstUnsorted.map { $0 >= cut } ?? true }
        guard !reached.isEmpty else { return false }
        if let last = reached.max(), let index = topics.lastIndex(where: { !$0.isClosed }),
            topics[index].firstLineAt < last
        {
            topics[index].isClosed = true
            topics[index].updatedAt = now
        }
        let left = (cuts ?? []).filter { !reached.contains($0) }
        cuts = left.isEmpty ? nil : left
        return true
    }

    /// Gives a topic the owner's title. False when there's no such topic.
    mutating func rename(_ id: Int, to title: String, now: Date = Date()) -> Bool {
        guard let index = topics.firstIndex(where: { $0.id == id }) else { return false }
        topics[index].title = title
        topics[index].manualTitle = title
        topics[index].updatedAt = now
        return true
    }

    /// Deletes a topic, where its lines were filed, and links to it from
    /// topics that continued it. False when there was nothing to delete.
    mutating func removeTopic(_ id: Int) -> Bool {
        let before = (topics.count, assignments.count)
        topics.removeAll { $0.id == id }
        assignments = assignments.filter { $0.value.topic != id }
        for index in topics.indices where topics[index].continues == id {
            topics[index].continues = nil
        }
        return before != (topics.count, assignments.count)
    }

    /// What a move by hand changed.
    struct Move: Equatable {
        /// The topic the lines are in now, which is new when none was given.
        let destination: Int
        /// The topics they came from.
        let sources: Set<Int>
        /// The sources left with no lines, which were removed.
        let emptied: Set<Int>
    }

    /// Files these utterances under `destination`, or under a new closed
    /// topic when it's nil, so the note writer writes that note next. An
    /// aside stays an aside. A topic left with no lines is removed, as when
    /// its lines are forgotten. Nil when there was nothing to move.
    mutating func move(_ segmentIds: Set<UUID>, to destination: Int?, segmentTimes: [UUID: Date], now: Date = Date())
        -> Move?
    {
        if let destination, !topics.contains(where: { $0.id == destination }) { return nil }
        let moving = segmentIds.filter { segmentTimes[$0] != nil && assignments[$0.uuidString]?.topic != destination }
        guard !moving.isEmpty else { return nil }
        let sources = Set(moving.compactMap { assignments[$0.uuidString]?.topic })

        let target: Int
        if let destination {
            target = destination
        } else {
            let times = moving.compactMap { segmentTimes[$0] }
            let from = sources.sorted().compactMap { id in topics.first { $0.id == id } }
                .map { "\($0.label) \"\($0.title)\"" }.joined(separator: ", ")
            target = nextTopicId
            nextTopicId += 1
            topics.append(
                Topic(
                    id: target, title: "New note",
                    description: from.isEmpty ? "A conversation filed by hand." : "A conversation moved out of \(from) by hand.",
                    continues: nil, isClosed: true, firstLineAt: times.min() ?? now, lastLineAt: times.max() ?? now,
                    createdAt: now, updatedAt: now))
            topics.sort { $0.id < $1.id }
        }
        for id in moving {
            let old = assignments[id.uuidString]
            let isAside = old?.kind == .aside
            assignments[id.uuidString] = TopicAssignment(
                kind: isAside ? .aside : .topic, topic: target, note: isAside ? old?.note : nil, isManual: true)
        }

        let remaining = Set(assignments.values.compactMap(\.topic))
        let emptied = sources.subtracting(remaining)
        topics.removeAll { emptied.contains($0.id) }
        for index in topics.indices {
            if let earlier = topics[index].continues, emptied.contains(earlier) { topics[index].continues = nil }
            if sources.contains(topics[index].id) || topics[index].id == target { topics[index].updatedAt = now }
        }
        refreshLineTimes(for: sources.union([target]), segmentTimes: segmentTimes)
        return Move(destination: target, sources: sources, emptied: emptied)
    }

    /// Sets when these topics' first and last lines were said, from the lines filed in them.
    mutating func refreshLineTimes(for ids: Set<Int>, segmentTimes: [UUID: Date]) {
        var first: [Int: Date] = [:]
        var last: [Int: Date] = [:]
        for (key, assignment) in assignments {
            guard let id = assignment.topic, ids.contains(id), let uuid = UUID(uuidString: key),
                let time = segmentTimes[uuid]
            else { continue }
            first[id] = min(first[id] ?? time, time)
            last[id] = max(last[id] ?? time, time)
        }
        for index in topics.indices {
            let id = topics[index].id
            if let time = first[id] { topics[index].firstLineAt = time }
            if let time = last[id] { topics[index].lastLineAt = time }
        }
    }
}

extension RunState {
    /// The run with the topics it made moved past numbers the store gave out
    /// while it was going. A run copies the store's next number when it
    /// begins, and "New Note" on a conversation takes that same number if
    /// it's used before the run is saved. Without this the run's topic would
    /// replace the one made by hand and the two conversations would be filed
    /// together.
    func renumbered(storeNext: Int) -> RunState {
        guard let base = baseTopicId, storeNext > base, nextTopicId > base else { return self }
        let shift = storeNext - base
        func moved(_ id: Int) -> Int { id >= base ? id + shift : id }
        var run = self
        run.topics = topics.map { topic in
            guard topic.id >= base || (topic.continues ?? 0) >= base else { return topic }
            return Topic(
                id: moved(topic.id), title: topic.title, description: topic.description,
                continues: topic.continues.map(moved), isClosed: topic.isClosed, firstLineAt: topic.firstLineAt,
                lastLineAt: topic.lastLineAt, createdAt: topic.createdAt, updatedAt: topic.updatedAt,
                callId: topic.callId, manualTitle: topic.manualTitle)
        }
        for index in run.lines.indices {
            if let id = run.lines[index].assignment?.topic { run.lines[index].assignment?.topic = moved(id) }
        }
        run.openTopicId = openTopicId.map(moved)
        run.editableTopicIds = Set(editableTopicIds.map(moved))
        run.nextTopicId = nextTopicId + shift
        run.baseTopicId = storeNext
        return run
    }
}
