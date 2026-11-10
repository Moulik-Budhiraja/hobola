import SwiftUI

/// Who just started talking and what's open with them: their name, when they
/// last talked, then the brief. Without a brief yet, the last notes with them.
struct BriefCard: View {
    let model: AppModel
    let speaker: SpeakerProfile
    /// Closes the card, in the menu bar. Nil on the person's page, where it stays.
    var dismiss: (() -> Void)?
    /// Opens a note, in the menu bar.
    var open: ((Int) -> Void)?

    var body: some View {
        let brief = model.briefs[speaker.id]
        let bullets = brief?.bullets ?? []
        let recent = model.library.threads.filter { !$0.isUnsorted && !$0.isLive && $0.contains(speaker.id) }.prefix(2)
        VStack(alignment: .leading, spacing: 8) {
            if dismiss != nil {
                HStack(spacing: 8) {
                    Avatar(speaker: speaker, size: 22)
                    Text(speaker.displayName)
                        .font(Theme.headline)
                    if let last = recent.first {
                        Text("Last talked \(Format.lastTalked(last.lastTalked).lowercased())")
                            .font(Theme.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Button {
                        dismiss?()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss")
                }
            }
            if !bullets.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(bullets.enumerated()), id: \.offset) { _, bullet in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("•").foregroundStyle(.tertiary)
                            Text(bullet)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .font(Theme.body)
                    }
                }
            } else if let open {
                ForEach(Array(recent)) { thread in
                    Button {
                        open(thread.id)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "text.alignleft")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                            Text(thread.title)
                                .font(Theme.body)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            Text(Format.lastTalked(thread.lastTalked))
                                .font(Theme.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.cardBackground, in: RoundedRectangle(cornerRadius: 10))
    }

    /// Whether there's anything to show for this person.
    @MainActor
    static func hasContent(_ model: AppModel, _ speaker: SpeakerProfile) -> Bool {
        !(model.briefs[speaker.id]?.bullets ?? []).isEmpty
    }
}
