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
}
