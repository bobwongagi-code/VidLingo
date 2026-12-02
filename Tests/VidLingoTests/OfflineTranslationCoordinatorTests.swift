import AVFoundation
import XCTest
import Foundation
import VidLingoCore
@testable import VidLingo

final class OfflineTranslationCoordinatorTests: XCTestCase {
    func testRunRejectsCloudAudioWithoutExplicitConsent() async throws {
        let request = OfflineTranslationRunRequest(
            videoURL: URL(fileURLWithPath: "/tmp/not-used.mp4"),
            fallbackSource: .english,
            target: LanguageOption(id: "zh-CN", title: "Chinese Simplified", locale: Locale(identifier: "zh-CN")),
            initialProductContext: "",
            provider: .rootify,
            modelName: "gpt-5.6-luna",
            customBaseURL: "",
            shouldAutoDetectLanguage: true,
            shouldInferProductContext: true,
            allowsCloudAudioTranscription: false,
            allowsCloudVideoFrames: false,
            allowsVisualSalesCopy: false
        )
        let token = ProcessCancellationToken(timeout: 30)

        do {
            _ = try await OfflineTranslationCoordinator().run(
                request: request,
                token: token,
                reportProgress: { _ in }
            )
            XCTFail("Expected explicit cloud audio consent to be required")
        } catch let error as OfflineVideoTranslationError {
            XCTAssertEqual(error.errorDescription, AppText.cloudAudioConsentRequired)
        }
    }

    func testPreflightUsesPresentationOffsetWithoutCountingAACPriming() async throws {
        let normalVideoURL = try makeSyntheticVideo(.normalAudio)
        let delayedVideoURL = try makeSyntheticVideo(.delayedAudio)
        let token = ProcessCancellationToken(timeout: 30)

        let normalPreview = await OfflineTranslationCoordinator.previewMetadata(for: normalVideoURL)
        XCTAssertEqual(normalPreview.hasAudio, true)
        XCTAssertEqual(normalPreview.durationText, "0:05")
        let normalPreflight = try await OfflineTranslationCoordinator.preflightVideo(normalVideoURL, token: token)
        XCTAssertEqual(normalPreflight.audioStartOffsetSeconds ?? -1, 0, accuracy: 0.001)

        let delayedPreview = await OfflineTranslationCoordinator.previewMetadata(for: delayedVideoURL)
        XCTAssertEqual(delayedPreview.hasAudio, true)
        let delayedPreflight = try await OfflineTranslationCoordinator.preflightVideo(delayedVideoURL, token: token)
        XCTAssertEqual(delayedPreflight.audioStartOffsetSeconds ?? -1, 1.978, accuracy: 0.03)

        let sourceSegments = [TimedTranscriptSegment(
            id: 1,
            startMilliseconds: 200,
            endMilliseconds: 400,
            sourceText: "测试"
        )]
        let alignedSegments = OfflineTranslationCoordinator.alignTimedSegmentsToVideo(
            sourceSegments,
            audioStartOffsetSeconds: delayedPreflight.audioStartOffsetSeconds,
            videoDurationSeconds: delayedPreflight.durationSeconds
        )
        let offsetMilliseconds = Int(((delayedPreflight.audioStartOffsetSeconds ?? 0) * 1_000).rounded())
        XCTAssertEqual(alignedSegments.map(\.startMilliseconds), [200 + offsetMilliseconds])
        XCTAssertEqual(alignedSegments.map(\.endMilliseconds), [400 + offsetMilliseconds])

        let unchangedSegments = OfflineTranslationCoordinator.alignTimedSegmentsToVideo(
            sourceSegments,
            audioStartOffsetSeconds: normalPreflight.audioStartOffsetSeconds,
            videoDurationSeconds: normalPreflight.durationSeconds
        )
        XCTAssertEqual(unchangedSegments, sourceSegments)
    }

    func testPreflightChoosesEnabledAudioTrackAndRetainsItsStreamIndex() async throws {
        let videoURL = try makeSyntheticVideo(.defaultSecondAudio)
        let preflight = try await OfflineTranslationCoordinator.preflightVideo(
            videoURL, token: ProcessCancellationToken(timeout: 30)
        )
        XCTAssertEqual(preflight.audioTrackIndex, 1)
        XCTAssertEqual(preflight.audioStartOffsetSeconds ?? -1, 1.978, accuracy: 0.03)
        let audioURL = try await OfflineVideoAudioExtractor.extractSpeechAudio(
            from: videoURL, videoDuration: preflight.durationSeconds,
            audioTrackIndex: try XCTUnwrap(preflight.audioTrackIndex),
            token: ProcessCancellationToken(timeout: 30)
        )
        defer { OfflineVideoAudioExtractor.removeTemporaryAudio(audioURL) }
        let duration = try await AVURLAsset(url: audioURL).load(.duration)
        let seconds = CMTimeGetSeconds(duration)
        XCTAssertGreaterThan(seconds, 2.9)
        XCTAssertLessThan(seconds, 3.5)
    }

    func testNoAudioVideoUsesExistingNoSpeechFallbackAndPreviewConfirmsAbsence() async throws {
        let videoURL = try makeSyntheticVideo(.noAudio)
        let preview = await OfflineTranslationCoordinator.previewMetadata(for: videoURL)
        XCTAssertEqual(preview.hasAudio, false)
        XCTAssertEqual(preview.durationText, "0:05")

        let token = ProcessCancellationToken(timeout: 30)
        let preflight = try await OfflineTranslationCoordinator.preflightVideo(videoURL, token: token)
        XCTAssertNil(preflight.audioTrackIndex)
        let request = makeRequest(
            videoURL: videoURL,
            allowsCloudAudioTranscription: false,
            allowsCloudVideoFrames: true,
            allowsVisualSalesCopy: true
        )
        let result = try await OfflineTranslationCoordinator().run(
            request: request,
            token: token,
            reportProgress: { _ in }
        )
        XCTAssertEqual(result.sourceText, AppText.noEffectiveSpeech)
        XCTAssertEqual(result.translatedText, AppText.noEffectiveSpeechDescription)
        XCTAssertNil(result.artifactKind)
        XCTAssertTrue(result.frameData.isEmpty)
    }

    func testAudioWithoutConsentIsRejectedAfterTrackPreflight() async throws {
        let videoURL = try makeSyntheticVideo(.normalAudio)
        let request = makeRequest(
            videoURL: videoURL,
            allowsCloudAudioTranscription: false,
            allowsCloudVideoFrames: true,
            allowsVisualSalesCopy: true
        )

        do {
            _ = try await OfflineTranslationCoordinator().run(
                request: request,
                token: ProcessCancellationToken(timeout: 30),
                reportProgress: { _ in }
            )
            XCTFail("Expected an audio track to require explicit audio consent")
        } catch let error as OfflineVideoTranslationError {
            XCTAssertEqual(error.errorDescription, AppText.cloudAudioConsentRequired)
        }
    }

    func testNoAudioPreflightUsesVideoLimitRatherThanFunASRLimit() async throws {
        let videoURL = try makeSyntheticVideo(.noAudio, durationSeconds: 300.5)
        let preflight = try await OfflineTranslationCoordinator.preflightVideo(
            videoURL,
            token: ProcessCancellationToken(timeout: 30)
        )

        XCTAssertNil(preflight.audioTrackIndex)
        XCTAssertEqual(preflight.durationSeconds, 300.5, accuracy: 0.1)
    }

    func testInvalidOrOverflowingAudioTimestampsDisableTimeline() {
        let overflowingSegment = TimedTranscriptSegment(
            id: 1,
            startMilliseconds: Int.max - 10,
            endMilliseconds: Int.max,
            sourceText: "异常时间戳"
        )
        XCTAssertTrue(OfflineTranslationCoordinator.alignTimedSegmentsToVideo(
            [overflowingSegment],
            audioStartOffsetSeconds: 1.978,
            videoDurationSeconds: 5
        ).isEmpty)

        let segment = TimedTranscriptSegment(id: 2, startMilliseconds: 3_000, endMilliseconds: 3_025, sourceText: "尾部")
        let clamped = OfflineTranslationCoordinator.alignTimedSegmentsToVideo(
            [segment],
            audioStartOffsetSeconds: 1.978,
            videoDurationSeconds: 5
        )
        XCTAssertEqual(clamped.first?.startMilliseconds, 4_978)
        XCTAssertEqual(clamped.first?.endMilliseconds, 5_000)

        XCTAssertTrue(OfflineTranslationCoordinator.alignTimedSegmentsToVideo(
            [segment],
            audioStartOffsetSeconds: Double.greatestFiniteMagnitude,
            videoDurationSeconds: 5
        ).isEmpty)
    }

    func testCombinedProductRouteUsesTheExtractedFramesOnceOnSuccess() async throws {
        let frames = [Data([1]), Data([2]), Data([3])]
        var extractionCount = 0
        var combinedFrames: [Data]?
        var fallbackCount = 0
        let result = try await OfflineTranslationCoordinator.translateCombinedOutputOrFallback(
            token: ProcessCancellationToken(timeout: 30),
            extractFrames: { extractionCount += 1; return frames },
            translateCombined: { combinedFrames = $0; return ("包袋 / 双肩包", TimedTranscriptTranslation(text: "第一句译文", segments: [])) },
            fallback: { _ in fallbackCount += 1; return ("", TimedTranscriptTranslation(text: "", segments: [])) }
        )

        XCTAssertEqual(extractionCount, 1)
        XCTAssertEqual(combinedFrames, frames)
        XCTAssertEqual(fallbackCount, 0)
        XCTAssertEqual(result.0, "包袋 / 双肩包")
        XCTAssertEqual(result.1.text, "第一句译文")
    }

    func testInvalidCombinedOutputFallsBackAndReusesTheSameFrames() async throws {
        let frames = [Data([11]), Data([22]), Data([33])]
        var extractionCount = 0
        var combinedFrames: [Data]?
        var fallbackFrames: [Data]?
        let result = try await OfflineTranslationCoordinator.translateCombinedOutputOrFallback(
            token: ProcessCancellationToken(timeout: 30),
            extractFrames: { extractionCount += 1; return frames },
            translateCombined: { combinedFrames = $0; throw TimedTranslationParsingError.invalidOutput },
            fallback: { fallbackFrames = $0; return ("鞋类", TimedTranscriptTranslation(text: "常规流程译文", segments: [])) }
        )

        XCTAssertEqual(result.0, "鞋类")
        XCTAssertEqual(result.1.text, "常规流程译文")
        XCTAssertEqual(extractionCount, 1)
        XCTAssertEqual(combinedFrames, frames)
        XCTAssertEqual(fallbackFrames, frames)
    }

    func testEmptyExtractedFramesAreReusedByTheFallback() async throws {
        var extractionCount = 0
        var combinedFrames: [Data]?
        var fallbackFrames: [Data]?
        let result = try await OfflineTranslationCoordinator.translateCombinedOutputOrFallback(
            token: ProcessCancellationToken(timeout: 30),
            extractFrames: { extractionCount += 1; return [] },
            translateCombined: { combinedFrames = $0; throw TimedTranslationParsingError.invalidOutput },
            fallback: { fallbackFrames = $0; return ("鞋类", TimedTranscriptTranslation(text: "常规流程译文", segments: [])) }
        )

        XCTAssertEqual(result.0, "鞋类")
        XCTAssertEqual(extractionCount, 1)
        XCTAssertEqual(combinedFrames, [])
        XCTAssertEqual(fallbackFrames, [])
    }

    func testCombinedOutputProviderFallbackUsesTheStandardTranslationRoute() async throws {
        let frames = [Data([7]), Data([8])]
        var extractionCount = 0
        var fallbackFrames: [Data]?
        let result = try await OfflineTranslationCoordinator.translateCombinedOutputOrFallback(
            token: ProcessCancellationToken(timeout: 30),
            extractFrames: { extractionCount += 1; return frames },
            translateCombined: { _ in throw LLMTranslationError.emptyOutput("Rootify") },
            fallback: { fallbackFrames = $0; return ("鞋类", TimedTranscriptTranslation(text: "常规流程译文", segments: [])) }
        )

        XCTAssertEqual(result.1.text, "常规流程译文")
        XCTAssertEqual(extractionCount, 1)
        XCTAssertEqual(fallbackFrames, frames)
    }

    func testNonrecoverableCombinedOutputErrorDoesNotEnterFallback() async {
        var extractionCount = 0
        var combinedCount = 0
        var fallbackCount = 0

        do {
            _ = try await OfflineTranslationCoordinator.translateCombinedOutputOrFallback(
                token: ProcessCancellationToken(timeout: 30),
                extractFrames: { extractionCount += 1; return [Data([1])] },
                translateCombined: { _ in combinedCount += 1; throw LLMTranslationError.requestFailed(provider: "Rootify", statusCode: 401, message: nil) },
                fallback: { _ in fallbackCount += 1; return ("", TimedTranscriptTranslation(text: "", segments: [])) }
            )
            XCTFail("Expected the provider error to propagate")
        } catch let error as LLMTranslationError {
            if case .requestFailed(_, 401, _) = error {
                // Expected: authentication failures never trigger another model request.
            } else {
                XCTFail("Unexpected provider error: \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(extractionCount, 1)
        XCTAssertEqual(combinedCount, 1)
        XCTAssertEqual(fallbackCount, 0)
    }

    func testCancellationDuringNonrecoverableCombinedOutputReportsCancellation() async {
        let token = ProcessCancellationToken(timeout: 30)
        var fallbackCount = 0

        do {
            _ = try await OfflineTranslationCoordinator.translateCombinedOutputOrFallback(
                token: token,
                extractFrames: { [Data([1])] },
                translateCombined: { _ in
                    token.cancel()
                    throw LLMTranslationError.incompleteResponse("Rootify")
                },
                fallback: { _ in
                    fallbackCount += 1
                    return ("", TimedTranscriptTranslation(text: "", segments: []))
                }
            )
            XCTFail("Expected cancellation to take precedence over the combined response error")
        } catch let error as ProcessSupervisorError {
            XCTAssertEqual(error, .cancelled)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(fallbackCount, 0)
    }

    func testCancellationDuringRecoverableCombinedOutputStopsFallback() async {
        let token = ProcessCancellationToken(timeout: 30)
        var extractionCount = 0
        var combinedCount = 0
        var fallbackCount = 0

        do {
            _ = try await OfflineTranslationCoordinator.translateCombinedOutputOrFallback(
                token: token,
                extractFrames: { extractionCount += 1; return [Data([1])] },
                translateCombined: { _ in combinedCount += 1; token.cancel(); throw TimedTranslationParsingError.invalidOutput },
                fallback: { _ in fallbackCount += 1; return ("", TimedTranscriptTranslation(text: "", segments: [])) }
            )
            XCTFail("Expected cancellation to stop the fallback")
        } catch let error as ProcessSupervisorError {
            XCTAssertEqual(error, .cancelled)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(extractionCount, 1)
        XCTAssertEqual(combinedCount, 1)
        XCTAssertEqual(fallbackCount, 0)
    }

    func testFallbackFailurePropagatesWithoutRetryingEitherRoute() async {
        var extractionCount = 0
        var combinedCount = 0
        var fallbackCount = 0

        do {
            _ = try await OfflineTranslationCoordinator.translateCombinedOutputOrFallback(
                token: ProcessCancellationToken(timeout: 30),
                extractFrames: { extractionCount += 1; return [Data([1])] },
                translateCombined: { _ in combinedCount += 1; throw TimedTranslationParsingError.invalidOutput },
                fallback: { _ in
                    fallbackCount += 1
                    throw LLMTranslationError.requestFailed(provider: "Rootify", statusCode: 500, message: nil)
                }
            )
            XCTFail("Expected the fallback error to propagate")
        } catch let error as LLMTranslationError {
            if case .requestFailed(_, 500, _) = error {
                // Expected: a failed separate translation is not retried.
            } else {
                XCTFail("Unexpected provider error: \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(extractionCount, 1)
        XCTAssertEqual(combinedCount, 1)
        XCTAssertEqual(fallbackCount, 1)
    }

    private func makeRequest(
        videoURL: URL,
        allowsCloudAudioTranscription: Bool,
        allowsCloudVideoFrames: Bool,
        allowsVisualSalesCopy: Bool
    ) -> OfflineTranslationRunRequest {
        OfflineTranslationRunRequest(
            videoURL: videoURL,
            fallbackSource: .english,
            target: LanguageOption(id: "zh-CN", title: "Chinese Simplified", locale: Locale(identifier: "zh-CN")),
            initialProductContext: "",
            provider: .deepSeek,
            modelName: "deepseek-v4-flash",
            customBaseURL: "",
            shouldAutoDetectLanguage: true,
            shouldInferProductContext: true,
            allowsCloudAudioTranscription: allowsCloudAudioTranscription,
            allowsCloudVideoFrames: allowsCloudVideoFrames,
            allowsVisualSalesCopy: allowsVisualSalesCopy
        )
    }

    private func makeSyntheticVideo(
        _ kind: SyntheticVideoKind,
        durationSeconds: Double = 5
    ) throws -> URL {
        guard let ffmpegURL = ExecutableFinder.findExecutable(named: ["ffmpeg"]) else {
            throw XCTSkip("ffmpeg is required to create local media fixtures")
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VidLingo-MediaTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }

        let outputURL = directory.appendingPathComponent("fixture.mp4")
        var arguments = [
            "-hide_banner", "-loglevel", "error", "-y",
            "-f", "lavfi", "-i", "color=c=black:s=160x90:r=30:d=\(durationSeconds)"
        ]
        switch kind {
        case .noAudio:
            arguments += ["-map", "0:v:0", "-an"]
        case .normalAudio:
            arguments += [
                "-f", "lavfi", "-i", "sine=frequency=880:sample_rate=48000:duration=\(durationSeconds)",
                "-map", "0:v:0", "-map", "1:a:0"
            ]
        case .delayedAudio:
            arguments += [
                "-itsoffset", "2",
                "-f", "lavfi", "-i", "sine=frequency=880:sample_rate=48000:duration=3",
                "-map", "0:v:0", "-map", "1:a:0"
            ]
        case .defaultSecondAudio:
            arguments += [
                "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=5",
                "-itsoffset", "2",
                "-f", "lavfi", "-i", "sine=frequency=880:sample_rate=48000:duration=3",
                "-map", "0:v:0", "-map", "1:a:0", "-map", "2:a:0",
                "-disposition:a:0", "0", "-disposition:a:1", "default"
            ]
        }
        arguments += ["-c:v", "mpeg4", "-pix_fmt", "yuv420p", "-t", "\(durationSeconds)"]
        if kind != .noAudio {
            arguments += ["-c:a", "aac", "-b:a", "96k"]
        }
        arguments.append(outputURL.path(percentEncoded: false))

        let process = Process()
        process.executableURL = ffmpegURL
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "OfflineTranslationCoordinatorTests", code: Int(process.terminationStatus))
        }
        return outputURL
    }

    private enum SyntheticVideoKind: Equatable {
        case noAudio
        case normalAudio
        case delayedAudio
        case defaultSecondAudio
    }
}
