import Foundation
import VidLingoCore

struct SavedTranscript: Identifiable, Equatable {
    let id: String
    let artifactKind: TranscriptArtifactKind
    let manifest: TranscriptArtifactManifest?
    let title: String
    let sourceText: String
    let translatedText: String
    let sourceFileURL: URL
    let translationFileURL: URL
    let timedSegments: [TimedTranscriptSegment]
    let updatedAt: Date

    var isVisualGeneratedCopy: Bool { artifactKind == .visualGeneratedCopy }
    var hasTimeline: Bool { !timedSegments.isEmpty }

    init(
        id: String,
        sourceFileURL: URL,
        translationFileURL: URL,
        sourceText: String,
        translatedText: String,
        updatedAt: Date,
        artifactKind: TranscriptArtifactKind = .transcriptionTranslation,
        manifest: TranscriptArtifactManifest? = nil,
        timedSegments: [TimedTranscriptSegment] = []
    ) {
        self.id = id
        self.artifactKind = artifactKind
        self.manifest = manifest
        self.title = SavedTranscript.title(from: sourceText, fallback: id)
        self.sourceText = sourceText
        self.translatedText = translatedText
        self.sourceFileURL = sourceFileURL
        self.translationFileURL = translationFileURL
        self.timedSegments = timedSegments
        self.updatedAt = updatedAt
    }

    private static func title(from text: String, fallback: String) -> String {
        let title = text
            .split(separator: "\n", omittingEmptySubsequences: true)
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard let title, !title.isEmpty else {
            return fallback.replacingOccurrences(of: ".txt", with: "")
        }

        return String(title.prefix(48))
    }
}
