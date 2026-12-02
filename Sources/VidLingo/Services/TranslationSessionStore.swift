import AVFoundation
import AppKit
import Foundation
import Observation
import VidLingoCore

private enum SettingsKey {
    static let sourceLanguageID = "sourceLanguageID"
    static let isSourceAutoDetectionEnabled = "isSourceAutoDetectionEnabled"
    static let allowsCloudAudioTranscription = "allowsCloudAudioTranscription"
    static let allowsCloudVideoFrames = "allowsCloudVideoFrames"
    static let allowsVisualSalesCopy = "allowsVisualSalesCopy"
    static let translationProviderID = "translationProviderID"
    static let customTranslationBaseURL = "customTranslationBaseURL"

    static func translationModelName(provider: TranslationProviderID) -> String {
        "translationModelName.\(provider.rawValue)"
    }
}

@Observable
@MainActor
final class TranslationSessionStore {
    var sourceLanguage = LanguageOption.english {
        didSet { persistSelectedSettings() }
    }
    private let targetLanguage = LanguageOption.simplifiedChinese
    var isSourceAutoDetectionEnabled = true {
        didSet { persistSelectedSettings() }
    }
    var translationProvider = TranslationProviderID.rootify {
        didSet {
            guard !isRestoringSelectedSettings else { return }
            translationModelName = storedTranslationModelName(for: translationProvider)
            refreshAPIKeyAvailabilities()
            persistSelectedSettings()
        }
    }
    var translationModelName = TranslationProviderID.rootify.defaultModel {
        didSet { persistTranslationModelName() }
    }
    var customTranslationBaseURL = "" {
        didSet {
            persistSelectedSettings()
            guard !isRestoringSelectedSettings,
                  translationProvider == .custom,
                  Self.translationCredentialIdentity(provider: .custom, customEndpointText: oldValue) != translationCredentialIdentity else {
                return
            }
            refreshTranslationAPIKeyAvailability()
        }
    }
    private var translationAPIKeyState = APIKeyAvailabilityState()
    var translationAPIKeyAvailability: KeychainAvailability {
        get { translationAPIKeyState.value }
        set { translationAPIKeyState.set(newValue) }
    }
    var translationCredentialIdentity: String {
        Self.translationCredentialIdentity(
            provider: translationProvider,
            customEndpointText: customTranslationBaseURL
        )
    }
    var hasTranslationAPIKey: Bool { translationAPIKeyAvailability == .configured }
    private var funASRAPIKeyState = APIKeyAvailabilityState()
    var funASRAPIKeyAvailability: KeychainAvailability {
        get { funASRAPIKeyState.value }
        set { funASRAPIKeyState.set(newValue) }
    }
    var hasFunASRAPIKey: Bool { funASRAPIKeyAvailability == .configured }
    var allowsCloudAudioTranscription = false {
        didSet { persistSelectedSettings() }
    }
    var allowsCloudVideoFrames = false {
        didSet { persistSelectedSettings() }
    }
    var allowsVisualSalesCopy = false {
        didSet { persistSelectedSettings() }
    }
    var statusMessage = AppText.ready
    private(set) var transcript: (sourceText: String, translatedText: String)?
    var timedSegments: [TimedTranscriptSegment] = []
    var offlineVideoProductContext = ""
    var offlineVideoURL: URL?
    var offlineVideoFileName = ""
    var offlineVideoDurationText = ""
    private var offlineVideoHasAudio: Bool?
    var isOfflineVideoProcessing = false
    var isProductContextInferenceEnabled = true
    var savedTranscripts: [SavedTranscript] = []
    var selectedSavedTranscriptID: String?
    var savedDraftSourceText = ""
    var savedDraftTranslationText = ""
    private var draftTextByTranscriptID: [String: (source: String, translation: String)] = [:]

    var offlineTranslationConfigurationWarning: String? {
        if offlineVideoHasAudio == false {
            guard allowsCloudVideoFrames, allowsVisualSalesCopy else {
                return AppText.videoOnlyNeedsVisualPermissions
            }
            guard LLMTranslationService.supportsProductContextFrames(provider: translationProvider, modelName: translationModelName) else {
                return AppText.videoOnlyNeedsVisionModel
            }
        } else {
            guard funASRAPIKeyAvailability == .configured else {
                return AppText.funASRKeyConfigurationWarning(funASRAPIKeyAvailability)
            }
            guard allowsCloudAudioTranscription else {
                return AppText.cloudAudioConsentRequired
            }
        }
        if translationProvider == .custom, validatedCustomTranslationEndpoint == nil {
            return AppText.translationEndpointInvalid
        }
        guard translationAPIKeyAvailability == .configured else {
            if translationProvider == .custom, translationAPIKeyAvailability == .missing {
                return AppText.customEndpointAPIKeyMissing
            }
            return AppText.keychainAvailabilityText(translationAPIKeyAvailability)
        }
        guard !translationModelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return AppText.translationModelMissing
        }
        return nil
    }

    var canStartOfflineVideoTranslation: Bool {
        offlineVideoURL != nil && !isOfflineVideoProcessing && offlineTranslationConfigurationWarning == nil
    }

    private var isRestoringSelectedSettings = false
    private var videoInspectionTask: Task<Void, Never>?
    private var processingTask: Task<Void, Never>?
    private var processingToken: ProcessCancellationToken?
    private let transcriptRepository: TranscriptRepository

    init() {
        transcriptRepository = TranscriptRepository()
        restoreSelectedSettings()
        loadSavedTranscripts()
        refreshAPIKeyAvailabilities()
    }

    init(transcriptRepository: TranscriptRepository) {
        self.transcriptRepository = transcriptRepository
        loadSavedTranscripts()
    }

    func selectOfflineVideo(_ videoURL: URL) {
        transcript = nil
        timedSegments.removeAll()
        offlineVideoProductContext = ""
        offlineVideoURL = videoURL
        offlineVideoFileName = videoURL.lastPathComponent
        offlineVideoDurationText = ""
        offlineVideoHasAudio = nil
        statusMessage = AppText.confirmVideoContent

        videoInspectionTask?.cancel()
        videoInspectionTask = Task { @MainActor [weak self] in
            let didAccess = videoURL.startAccessingSecurityScopedResource()
            defer { if didAccess { videoURL.stopAccessingSecurityScopedResource() } }
            let metadata = await OfflineTranslationCoordinator.previewMetadata(for: videoURL)
            guard !Task.isCancelled, let self, self.offlineVideoURL == videoURL else { return }
            self.offlineVideoDurationText = metadata.durationText
            self.offlineVideoHasAudio = metadata.hasAudio
            self.videoInspectionTask = nil
        }
    }

    func startOfflineVideoTranslation() {
        guard let offlineVideoURL else { return }
        guard canStartOfflineVideoTranslation else {
            statusMessage = offlineTranslationConfigurationWarning ?? AppText.translationInvalidResponse
            return
        }
        translateOfflineShortVideo(offlineVideoURL)
    }

    func cancelOfflineVideoTranslation() {
        guard isOfflineVideoProcessing else { return }
        processingToken?.cancel()
        processingTask?.cancel()
        statusMessage = AppText.offlineVideoCancelled
    }

    private func translateOfflineShortVideo(_ videoURL: URL) {
        guard !isOfflineVideoProcessing else { return }
        guard offlineTranslationConfigurationWarning == nil else {
            statusMessage = offlineTranslationConfigurationWarning ?? AppText.translationInvalidResponse
            return
        }

        // 快照当前设置，避免任务运行中用户改动影响结果。
        let request = OfflineTranslationRunRequest(
            videoURL: videoURL,
            fallbackSource: sourceLanguage,
            target: targetLanguage,
            initialProductContext: offlineVideoProductContext,
            provider: translationProvider,
            modelName: translationModelName,
            customBaseURL: customTranslationBaseURL,
            shouldAutoDetectLanguage: isSourceAutoDetectionEnabled,
            shouldInferProductContext: isProductContextInferenceEnabled,
            allowsCloudAudioTranscription: allowsCloudAudioTranscription,
            allowsCloudVideoFrames: allowsCloudVideoFrames,
            allowsVisualSalesCopy: allowsVisualSalesCopy
        )
        let token = ProcessCancellationToken(timeout: MediaProcessingLimits.totalTaskTimeout)
        processingToken = token
        let didAccess = videoURL.startAccessingSecurityScopedResource()

        offlineVideoURL = videoURL
        offlineVideoFileName = videoURL.lastPathComponent
        isOfflineVideoProcessing = true
        transcript = nil
        timedSegments.removeAll()
        statusMessage = AppText.offlineVideoExtractingAudio(videoURL.lastPathComponent)

        let task = Task { @MainActor in
            defer {
                if didAccess { videoURL.stopAccessingSecurityScopedResource() }
                isOfflineVideoProcessing = false
                processingToken = nil
                processingTask = nil
            }

            do {
                offlineVideoDurationText = await OfflineTranslationCoordinator.formattedVideoDuration(for: videoURL)
                let result = try await OfflineTranslationCoordinator().run(
                    request: request,
                    token: token,
                    reportProgress: { message in
                        await MainActor.run {
                            self.statusMessage = message
                        }
                    }
                )
                if !result.productContext.isEmpty {
                    offlineVideoProductContext = result.productContext
                }
                try token.check()
                timedSegments = result.timedSegments
                transcript = (result.sourceText, result.translatedText)
                if let kind = result.artifactKind {
                    try saveOfflineVideoTranscript(result, request: request, kind: kind)
                }
                statusMessage = AppText.offlineVideoComplete(videoURL.lastPathComponent)
            } catch ProcessSupervisorError.cancelled {
                statusMessage = AppText.offlineVideoCancelled
            } catch is CancellationError {
                statusMessage = AppText.offlineVideoCancelled
            } catch ProcessSupervisorError.deadlineExceeded {
                statusMessage = AppText.offlineVideoFailed(ProcessSupervisorError.deadlineExceeded.localizedDescription)
            } catch {
                statusMessage = AppText.offlineVideoFailed(sanitizedErrorDescription(error))
            }
        }
        processingTask = task
    }

    func clearProductContext() {
        guard !isOfflineVideoProcessing else { return }
        offlineVideoProductContext = ""
    }

    func saveTranslationAPIKey(_ key: String) {
        updateTranslationAPIKey(key)
    }

    func removeTranslationAPIKey() {
        updateTranslationAPIKey(nil)
    }

    func saveFunASRAPIKey(_ key: String) {
        updateAPIKey(key, service: FunASRConfiguration.keychainService, name: "Fun-ASR", availability: \.funASRAPIKeyAvailability)
    }

    func removeFunASRAPIKey() {
        updateAPIKey(nil, service: FunASRConfiguration.keychainService, name: "Fun-ASR", availability: \.funASRAPIKeyAvailability)
    }

    private func updateTranslationAPIKey(_ key: String?) {
        let provider = translationProvider
        let endpoint = provider == .custom ? validatedCustomTranslationEndpoint : nil
        guard let service = try? TranslationAPIKeyStore.keychainService(for: provider, customEndpoint: endpoint) else {
            translationAPIKeyAvailability = .missing
            statusMessage = AppText.translationEndpointInvalid
            return
        }
        updateAPIKey(key, service: service, name: provider.title, availability: \.translationAPIKeyAvailability)
    }

    private func updateAPIKey(
        _ key: String?,
        service: String,
        name: String,
        availability: ReferenceWritableKeyPath<TranslationSessionStore, KeychainAvailability>
    ) {
        do {
            if let key {
                try TranslationAPIKeyStore.saveAPIKey(key, service: service)
                self[keyPath: availability] = .configured
                statusMessage = AppText.translationAPIKeySaved(name)
            } else {
                try TranslationAPIKeyStore.deleteAPIKey(service: service)
                self[keyPath: availability] = .missing
                statusMessage = AppText.translationAPIKeyRemoved(name)
            }
        } catch let error as TranslationAPIKeyStoreError {
            self[keyPath: availability] = error.availability
            statusMessage = error.localizedDescription
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func openTranscriptsFolder() {
        do {
            try FileManager.default.createDirectory(
                at: transcriptRepository.currentDirectoryURL,
                withIntermediateDirectories: true
            )
            NSWorkspace.shared.open(transcriptRepository.currentDirectoryURL)
        } catch {
            statusMessage = AppText.saveLibraryFailed(error.localizedDescription)
        }
    }

    func clearDiagnostics() {
        do {
            try OfflineTranslationDiagnostics.clear()
            statusMessage = AppText.diagnosticsCleared
        } catch {
            statusMessage = AppText.diagnosticsClearFailed(error.localizedDescription)
        }
    }

    @discardableResult
    func loadSavedTranscripts(selecting transcriptID: String? = nil) -> Bool {
        if let transcriptID {
            selectedSavedTranscriptID = transcriptID
        }
        do {
            try reloadSavedTranscripts()
            if transcriptID != nil, let transcript = selectedSavedTranscript {
                restoreDraftText(for: transcript)
            }
            return true
        } catch {
            statusMessage = AppText.saveLibraryFailed(error.localizedDescription)
            return false
        }
    }

    var selectedSavedTranscript: SavedTranscript? {
        guard let selectedSavedTranscriptID else { return nil }
        return savedTranscripts.first { $0.id == selectedSavedTranscriptID }
    }

    func selectSavedTranscript(_ id: String) {
        guard id != selectedSavedTranscriptID,
              let transcript = savedTranscripts.first(where: { $0.id == id }) else { return }
        rememberSelectedDraftText()
        selectedSavedTranscriptID = id
        restoreDraftText(for: transcript)
    }

    private func rememberSelectedDraftText() {
        guard let transcript = selectedSavedTranscript else { return }
        if savedDraftSourceText == transcript.sourceText,
           savedDraftTranslationText == transcript.translatedText {
            draftTextByTranscriptID.removeValue(forKey: transcript.id)
        } else {
            draftTextByTranscriptID[transcript.id] = (savedDraftSourceText, savedDraftTranslationText)
        }
    }

    private func restoreDraftText(for transcript: SavedTranscript) {
        let draft = draftTextByTranscriptID[transcript.id]
        savedDraftSourceText = draft?.source ?? transcript.sourceText
        savedDraftTranslationText = draft?.translation ?? transcript.translatedText
    }

    func saveSelectedTranscriptEdits() {
        guard let selectedTranscript = selectedSavedTranscript else { return }
        var publishedRecordID: String?
        var previousRecordMayRemain = false
        do {
            publishedRecordID = try transcriptRepository.saveEdits(
                for: selectedTranscript,
                sourceText: savedDraftSourceText,
                translatedText: savedDraftTranslationText
            )
            statusMessage = AppText.savedEdits
        } catch let error as TranscriptRepositoryError {
            if case let .savedButRetirementFailed(recordID, _) = error {
                publishedRecordID = recordID
                previousRecordMayRemain = true
                statusMessage = AppText.savedEdits
            } else {
                statusMessage = AppText.saveLibraryFailed(error.localizedDescription)
            }
        } catch {
            statusMessage = AppText.saveLibraryFailed(error.localizedDescription)
        }
        if publishedRecordID != nil {
            draftTextByTranscriptID.removeValue(forKey: selectedTranscript.id)
        }
        let reloaded = loadSavedTranscripts(selecting: publishedRecordID)
        if publishedRecordID != nil, !reloaded {
            statusMessage = AppText.savedEditsLibraryRefreshFailed
        } else if previousRecordMayRemain, savedTranscripts.contains(where: { $0.id == selectedTranscript.id }) {
            statusMessage = AppText.savedEditsPreviousCopyRemains
        }
    }

    func deleteSelectedTranscript() {
        guard let selectedTranscript = selectedSavedTranscript else { return }
        do {
            try transcriptRepository.delete(selectedTranscript)
            draftTextByTranscriptID.removeValue(forKey: selectedTranscript.id)
            statusMessage = AppText.deletedSavedTranscript
            selectedSavedTranscriptID = nil
            savedDraftSourceText = ""
            savedDraftTranslationText = ""
        } catch {
            statusMessage = AppText.saveLibraryFailed(error.localizedDescription)
        }
        _ = loadSavedTranscripts()
    }

    func deleteAllSavedTranscripts() {
        rememberSelectedDraftText()
        let result = transcriptRepository.deleteAllCurrent(savedTranscripts)
        for id in result.deletedIDs {
            draftTextByTranscriptID.removeValue(forKey: id)
        }
        selectedSavedTranscriptID = nil
        savedDraftSourceText = ""
        savedDraftTranslationText = ""
        guard loadSavedTranscripts() else { return }
        statusMessage = result.failedIDs.isEmpty
            ? AppText.deletedCurrentTranscripts
            : AppText.deleteSomeTranscriptsFailed(result.failedIDs.count)
    }

    private func saveOfflineVideoTranscript(
        _ result: OfflineTranslationRunResult,
        request: OfflineTranslationRunRequest,
        kind: TranscriptArtifactKind
    ) throws {
        _ = try transcriptRepository.publish(
            sourceText: result.sourceText,
            translatedText: result.translatedText,
            sourceLanguage: result.sourceLanguage,
            targetLanguage: request.target,
            provider: request.provider,
            modelName: request.modelName,
            videoFileName: request.videoURL.lastPathComponent,
            kind: kind,
            frameData: result.frameData,
            timedSegments: result.timedSegments
        )
        try reloadSavedTranscripts()
    }

    private func reloadSavedTranscripts() throws {
        savedTranscripts = try transcriptRepository.load()
    }

    private func sanitizedErrorDescription(_ error: Error) -> String {
        OfflineTranslationDiagnostics.sanitizedErrorDescription(error.localizedDescription)
    }

    private func restoreSelectedSettings() {
        isRestoringSelectedSettings = true
        defer { isRestoringSelectedSettings = false }

        let defaults = UserDefaults.standard
        if let sourceLanguageID = defaults.string(forKey: SettingsKey.sourceLanguageID),
           let language = LanguageOption.supported.first(where: { $0.id == sourceLanguageID }) {
            sourceLanguage = language
        }
        if defaults.object(forKey: SettingsKey.isSourceAutoDetectionEnabled) != nil {
            isSourceAutoDetectionEnabled = defaults.bool(forKey: SettingsKey.isSourceAutoDetectionEnabled)
        }
        allowsCloudAudioTranscription = defaults.bool(forKey: SettingsKey.allowsCloudAudioTranscription)
        allowsCloudVideoFrames = defaults.bool(forKey: SettingsKey.allowsCloudVideoFrames)
        allowsVisualSalesCopy = defaults.bool(forKey: SettingsKey.allowsVisualSalesCopy)
        if let providerID = defaults.string(forKey: SettingsKey.translationProviderID),
           let provider = TranslationProviderID(rawValue: providerID) {
            translationProvider = provider
        }
        let storedCustomEndpoint = defaults.string(forKey: SettingsKey.customTranslationBaseURL) ?? ""
        customTranslationBaseURL = Self.validatedCustomEndpoint(from: storedCustomEndpoint)?.url.absoluteString ?? ""
        translationModelName = storedTranslationModelName(for: translationProvider)
    }

    private func refreshAPIKeyAvailabilities() {
        refreshTranslationAPIKeyAvailability()

        let funASRRevision = funASRAPIKeyState.beginRefresh(reset: false)
        Task { @MainActor [weak self] in
            let availability = await Task.detached(priority: .utility) {
                TranslationAPIKeyStore.availability(service: FunASRConfiguration.keychainService)
            }.value
            guard let self else { return }
            self.funASRAPIKeyState.apply(availability, revision: funASRRevision)
        }
    }

    private func refreshTranslationAPIKeyAvailability() {
        let provider = translationProvider
        let endpoint = provider == .custom ? validatedCustomTranslationEndpoint : nil
        let identity = translationCredentialIdentity
        let translationRevision = translationAPIKeyState.beginRefresh(reset: true)
        guard provider != .custom || endpoint != nil else { return }
        Task { @MainActor [weak self] in
            let availability = await Task.detached(priority: .utility) {
                TranslationAPIKeyStore.availability(
                    for: provider,
                    customEndpoint: endpoint
                )
            }.value
            guard let self, self.translationCredentialIdentity == identity else { return }
            self.translationAPIKeyState.apply(availability, revision: translationRevision)
        }
    }

    private var validatedCustomTranslationEndpoint: ValidatedEndpoint? {
        Self.validatedCustomEndpoint(from: customTranslationBaseURL)
    }

    private static func translationCredentialIdentity(
        provider: TranslationProviderID,
        customEndpointText: String
    ) -> String {
        guard provider == .custom else {
            return "provider:\(provider.rawValue)"
        }
        guard let endpoint = validatedCustomEndpoint(from: customEndpointText) else {
            return "custom:invalid"
        }
        return "custom:\(endpoint.origin)"
    }

    private static func validatedCustomEndpoint(from text: String) -> ValidatedEndpoint? {
        let allowLocalHTTP = ProcessInfo.processInfo.environment["VIDLINGO_ALLOW_LOCAL_HTTP"] == "1"
        return try? EndpointValidator.validate(text, allowLoopbackHTTP: allowLocalHTTP)
    }

    private func persistSelectedSettings() {
        guard !isRestoringSelectedSettings else { return }
        let defaults = UserDefaults.standard
        defaults.set(sourceLanguage.id, forKey: SettingsKey.sourceLanguageID)
        defaults.set(isSourceAutoDetectionEnabled, forKey: SettingsKey.isSourceAutoDetectionEnabled)
        defaults.set(allowsCloudAudioTranscription, forKey: SettingsKey.allowsCloudAudioTranscription)
        defaults.set(allowsCloudVideoFrames, forKey: SettingsKey.allowsCloudVideoFrames)
        defaults.set(allowsVisualSalesCopy, forKey: SettingsKey.allowsVisualSalesCopy)
        defaults.set(translationProvider.rawValue, forKey: SettingsKey.translationProviderID)
        defaults.set(validatedCustomTranslationEndpoint?.url.absoluteString ?? "", forKey: SettingsKey.customTranslationBaseURL)
    }

    private func persistTranslationModelName() {
        guard !isRestoringSelectedSettings else { return }
        UserDefaults.standard.set(
            translationModelName,
            forKey: SettingsKey.translationModelName(provider: translationProvider)
        )
    }

    private func storedTranslationModelName(for provider: TranslationProviderID) -> String {
        let storedModel = UserDefaults.standard.string(forKey: SettingsKey.translationModelName(provider: provider))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return storedModel.isEmpty ? provider.defaultModel : storedModel
    }
}
