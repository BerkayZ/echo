/// Tests/EchoTests/ModelsViewModelTests.swift
/// Unit tests for ModelsViewModel.
///
/// Test inventory:
///   MVM-1   default main model ID is Sonnet 4.6 (availableMainModels[0])
///   MVM-2   default reflection model ID is Haiku 4.5
///   MVM-3   loadPersistedConfig reads from settings.json when present
///   MVM-4   applyModelConfig persists main_model_id to settings.json
///   MVM-5   applyModelConfig persists reflection_model_id to settings.json
///   MVM-6   applyModelConfig persists bedrock_region to settings.json
///   MVM-7   applyModelConfig with nil rpcClient does not crash
///   MVM-8   verifyModel with nil rpcClient sets unavailable state
///   MVM-9   set_model_config RPC graceful degrade on -32601
///   MVM-10  availableMainModels contains at least 2 entries
///   MVM-11  Sonnet 4.6 entry has isBeta=true
///   MVM-12  embeddingsModel ID is stable string
///   MVM-13  Sonnet 4.6 uses SHORT format (no date-suffix, no v1:0)
///   MVM-14  Haiku 4.5 and Sonnet 4.5 use timestamped format (with date suffix + v1:0)
///
/// ARN-required tests:
///   MVM-19  mainARNIsValid false when ARN field is empty
///   MVM-20  mainARNIsValid false when ARN field is whitespace-only
///   MVM-21  mainARNIsValid true when ARN field has non-empty content
///   MVM-22  mainARNShapeWarning nil when value starts with arn:aws:bedrock:
///   MVM-23  mainARNShapeWarning non-nil for a bare model ID (soft hint, non-blocking)
///   MVM-24  mainARNShapeWarning nil when field is empty (no spurious warning)
///   MVM-25  mainARNRequiredError non-nil when empty; nil when filled
///   MVM-26  applyModelConfig with empty ARN writes main_model_id but NOT main_model_arn

import XCTest
@testable import Echo

@MainActor
final class ModelsViewModelTests: XCTestCase {

    // MARK: - Helpers

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeViewModel(tempDir: URL, rpcClient: RPCClient? = nil) -> ModelsViewModel {
        let settingsURL = tempDir.appendingPathComponent("settings.json")
        return ModelsViewModel(rpcClient: rpcClient, settingsURL: settingsURL)
    }

    // MARK: - MVM-1

    func test_MVM1_defaultMainModelIsSonnet46() async throws {
        let dir = try makeTempDir()
        let vm = makeViewModel(tempDir: dir)
        XCTAssertEqual(vm.selectedMainModelID, availableMainModels[0].id)
    }

    // MARK: - MVM-2

    func test_MVM2_defaultReflectionModelIsHaiku45() async throws {
        let dir = try makeTempDir()
        let vm = makeViewModel(tempDir: dir)
        XCTAssertEqual(vm.selectedReflectionModelID, availableReflectionModels[0].id)
    }

    // MARK: - MVM-3

    func test_MVM3_loadsPersistedConfig() async throws {
        let dir = try makeTempDir()
        let settingsURL = dir.appendingPathComponent("settings.json")
        let json: [String: Any] = [
            "main_model_id": "us.anthropic.claude-sonnet-4-5-20251101-v1:0",
            "reflection_model_id": "us.anthropic.claude-haiku-4-5-20251101-v1:0",
            "bedrock_region": "eu-west-1"
        ]
        try JSONSerialization.data(withJSONObject: json).write(to: settingsURL)

        let vm = ModelsViewModel(settingsURL: settingsURL)
        XCTAssertEqual(vm.selectedMainModelID, "us.anthropic.claude-sonnet-4-5-20251101-v1:0")
        XCTAssertEqual(vm.region, "eu-west-1")
    }

    // MARK: - MVM-4

    func test_MVM4_applyModelConfigPersistsMainModelID() async throws {
        let dir = try makeTempDir()
        let settingsURL = dir.appendingPathComponent("settings.json")
        let vm = ModelsViewModel(settingsURL: settingsURL)
        vm.selectedMainModelID = availableMainModels[1].id
        vm.applyModelConfig()

        let data = try Data(contentsOf: settingsURL)
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        XCTAssertEqual(json["main_model_id"] as? String, availableMainModels[1].id)
    }

    // MARK: - MVM-5

    func test_MVM5_applyModelConfigPersistsReflectionModelID() async throws {
        let dir = try makeTempDir()
        let settingsURL = dir.appendingPathComponent("settings.json")
        let vm = ModelsViewModel(settingsURL: settingsURL)
        vm.applyModelConfig()

        let data = try Data(contentsOf: settingsURL)
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        XCTAssertEqual(json["reflection_model_id"] as? String, availableReflectionModels[0].id)
    }

    // MARK: - MVM-6

    func test_MVM6_applyModelConfigPersistsRegion() async throws {
        let dir = try makeTempDir()
        let settingsURL = dir.appendingPathComponent("settings.json")
        let vm = ModelsViewModel(settingsURL: settingsURL)
        vm.region = "ap-northeast-1"
        vm.applyModelConfig()

        let data = try Data(contentsOf: settingsURL)
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        XCTAssertEqual(json["bedrock_region"] as? String, "ap-northeast-1")
    }

    // MARK: - MVM-7

    /// applyModelConfig with a nil RPC client and an empty main ARN must
    /// not crash and must set the required-field error (not nil).
    func test_MVM7_applyModelConfigWithNoRPCClientDoesNotCrash() async throws {
        let dir = try makeTempDir()
        let vm = makeViewModel(tempDir: dir, rpcClient: nil)
        vm.applyModelConfig() // Should not crash
        // Empty ARN -> required-error is set (not nil). No crash.
        XCTAssertNotNil(vm.setConfigError,
            "applyModelConfig with empty mainModelARN must set the required-field error")

        // With a valid ARN and no RPC client, no error should be set.
        vm.mainModelARN = "arn:aws:bedrock:us-east-1:123:inference-profile/us.anthropic.claude-sonnet-4-6"
        vm.setConfigError = nil
        vm.applyModelConfig()
        XCTAssertNil(vm.setConfigError,
            "applyModelConfig with valid ARN and nil rpcClient should not set an error")
    }

    // MARK: - MVM-8

    func test_MVM8_verifyModelWithNoRPCClientSetsUnavailable() async throws {
        let dir = try makeTempDir()
        let vm = makeViewModel(tempDir: dir, rpcClient: nil)
        vm.verifyModel(id: "some-model-id")

        // Should be immediately set to unavailable (no client).
        if case .unavailable = vm.verificationResults["some-model-id"] {
            // pass
        } else {
            XCTFail("Expected .unavailable but got \(String(describing: vm.verificationResults["some-model-id"]))")
        }
    }

    // MARK: - MVM-9

    func test_MVM9_setModelConfigRPCGracefulDegradeOn32601() async throws {
        // A disconnected RPCClient will throw - VM should handle gracefully.
        let dir = try makeTempDir()
        let client = RPCClient() // disconnected
        let vm = makeViewModel(tempDir: dir, rpcClient: client)
        vm.applyModelConfig()

        // Allow the async Task to settle.
        try await Task.sleep(nanoseconds: 100_000_000)
        // Local config was persisted regardless.
        let settingsURL = dir.appendingPathComponent("settings.json")
        let data = try Data(contentsOf: settingsURL)
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        XCTAssertNotNil(json["main_model_id"])
    }

    // MARK: - MVM-10

    func test_MVM10_availableMainModelsHasAtLeastTwoEntries() {
        XCTAssertGreaterThanOrEqual(availableMainModels.count, 2)
    }

    // MARK: - MVM-11

    func test_MVM11_sonnet46HasIsBetaTrue() {
        let sonnet46 = availableMainModels.first { $0.id.contains("sonnet-4-6") }
        XCTAssertNotNil(sonnet46, "Sonnet 4.6 must be in availableMainModels")
        XCTAssertTrue(sonnet46?.isBeta ?? false, "Sonnet 4.6 must have isBeta=true")
    }

    // MARK: - MVM-12

    func test_MVM12_embeddingsModelIDIsStable() {
        XCTAssertEqual(embeddingsModel.id, "amazon.titan-embed-text-v2:0")
    }

    // MARK: - MVM-13

    /// S5 regression guard: Sonnet 4.6 must use the SHORT Bedrock cross-region
    /// inference profile ID (no date suffix, no ":0" version tag).
    /// The timestamped format causes ValidationException on every Converse call.
    /// Authoritative reference: bedrock.py:93 / MODELS.md.
    func test_MVM13_sonnet46UsesShortIDFormat() {
        guard let sonnet46 = availableMainModels.first(where: { $0.id.contains("sonnet-4-6") }) else {
            XCTFail("Sonnet 4.6 entry missing from availableMainModels")
            return
        }
        XCTAssertEqual(
            sonnet46.id,
            "us.anthropic.claude-sonnet-4-6",
            "Sonnet 4.6 must use the short cross-region profile ID (no date suffix, no v1:0)"
        )
        // Ensure no date pattern (8 digits) is present.
        XCTAssertFalse(
            sonnet46.id.range(of: #"\d{8}"#, options: .regularExpression) != nil,
            "Sonnet 4.6 ID must not contain a date suffix"
        )
        // Ensure no ":0" version suffix.
        XCTAssertFalse(
            sonnet46.id.hasSuffix(":0"),
            "Sonnet 4.6 ID must not end with ':0' version tag"
        )
    }

    // MARK: - MVM-15..MVM-18 (ARN override)

    /// MVM-15: when mainModelARN is empty the effective ID equals the picker.
    func test_MVM15_effectiveMainModelIDDefaultsToPicker() async throws {
        let dir = try makeTempDir()
        let vm = makeViewModel(tempDir: dir)
        XCTAssertEqual(vm.effectiveMainModelID, vm.selectedMainModelID)
    }

    /// MVM-16: a non-empty ARN override replaces the picker selection.
    func test_MVM16_arnOverrideReplacesEffectiveID() async throws {
        let dir = try makeTempDir()
        let vm = makeViewModel(tempDir: dir)
        let arn = "arn:aws:bedrock:us-east-1:111111111111:inference-profile/us.anthropic.claude-sonnet-4-6"
        vm.mainModelARN = arn
        XCTAssertEqual(vm.effectiveMainModelID, arn)
    }

    /// MVM-17: whitespace-only ARN does NOT activate the override.
    func test_MVM17_whitespaceArnIsTreatedAsEmpty() async throws {
        let dir = try makeTempDir()
        let vm = makeViewModel(tempDir: dir)
        vm.mainModelARN = "   \n  "
        XCTAssertEqual(vm.effectiveMainModelID, vm.selectedMainModelID)
    }

    /// MVM-18: applyModelConfig persists main_model_arn when set and
    /// removes it when cleared.
    func test_MVM18_arnOverridePersists() async throws {
        let dir = try makeTempDir()
        let settingsURL = dir.appendingPathComponent("settings.json")
        let vm = makeViewModel(tempDir: dir)
        vm.mainModelARN = "arn:aws:bedrock:us-east-1:42:inference-profile/foo"
        vm.applyModelConfig()

        let data = try Data(contentsOf: settingsURL)
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        XCTAssertEqual(
            json["main_model_arn"] as? String,
            "arn:aws:bedrock:us-east-1:42:inference-profile/foo"
        )

        vm.mainModelARN = ""
        vm.applyModelConfig()
        let cleared = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try Data(contentsOf: settingsURL)) as? [String: Any]
        )
        XCTAssertNil(cleared["main_model_arn"], "main_model_arn must be removed on clear")
    }

    // MARK: - MVM-14

    /// Haiku 4.5 and Sonnet 4.5 (fallback) use the timestamped format.
    /// This test guards against accidentally applying the short format to them.
    func test_MVM14_haiku45AndSonnet45UseTimestampedFormat() {
        let haiku45 = availableReflectionModels.first { $0.id.contains("haiku-4-5") }
        XCTAssertNotNil(haiku45, "Haiku 4.5 must be in availableReflectionModels")
        XCTAssertEqual(
            haiku45?.id,
            "us.anthropic.claude-haiku-4-5-20251101-v1:0",
            "Haiku 4.5 must keep its timestamped format"
        )

        let sonnet45 = availableMainModels.first { $0.id.contains("sonnet-4-5") }
        XCTAssertNotNil(sonnet45, "Sonnet 4.5 must be in availableMainModels as fallback")
        XCTAssertEqual(
            sonnet45?.id,
            "us.anthropic.claude-sonnet-4-5-20251101-v1:0",
            "Sonnet 4.5 must keep its timestamped format"
        )
    }

    // MARK: - MVM-19

    /// mainARNIsValid must be false when the ARN field is empty.
    func test_MVM19_mainARNIsValidFalseWhenEmpty() async throws {
        let dir = try makeTempDir()
        let vm = makeViewModel(tempDir: dir)
        vm.mainModelARN = ""
        XCTAssertFalse(vm.mainARNIsValid,
            "mainARNIsValid must be false when ARN field is empty")
    }

    // MARK: - MVM-20

    /// Whitespace-only values must not satisfy the non-empty requirement.
    func test_MVM20_mainARNIsValidFalseOnWhitespaceOnly() async throws {
        let dir = try makeTempDir()
        let vm = makeViewModel(tempDir: dir)
        vm.mainModelARN = "   \t\n  "
        XCTAssertFalse(vm.mainARNIsValid,
            "mainARNIsValid must be false for whitespace-only input")
    }

    // MARK: - MVM-21

    /// Any non-empty (after trim) value satisfies the validity check.
    func test_MVM21_mainARNIsValidTrueOnNonEmpty() async throws {
        let dir = try makeTempDir()
        let vm = makeViewModel(tempDir: dir)

        // A well-formed Bedrock inference-profile ARN.
        vm.mainModelARN = "arn:aws:bedrock:us-east-1:123456789012:inference-profile/us.anthropic.claude-sonnet-4-6"
        XCTAssertTrue(vm.mainARNIsValid, "Properly-formed ARN must be valid")

        // A bare custom model ID - also valid.
        vm.mainModelARN = "us.anthropic.claude-sonnet-4-6"
        XCTAssertTrue(vm.mainARNIsValid, "Custom model ID (no arn: prefix) must also be valid")
    }

    // MARK: - MVM-22

    /// mainARNShapeWarning must be nil when the value starts with
    /// `arn:aws:bedrock:` - the expected Bedrock ARN shape.
    func test_MVM22_mainARNShapeWarningNilForWellFormedBedRockARN() async throws {
        let dir = try makeTempDir()
        let vm = makeViewModel(tempDir: dir)
        vm.mainModelARN = "arn:aws:bedrock:us-east-1:111122223333:inference-profile/us.anthropic.claude-sonnet-4-6"
        XCTAssertNil(vm.mainARNShapeWarning,
            "mainARNShapeWarning must be nil for a value starting with arn:aws:bedrock:")
    }

    // MARK: - MVM-23

    /// mainARNShapeWarning must be non-nil for a bare model ID so the user
    /// gets a soft hint - but this is non-blocking (custom IDs are still valid).
    func test_MVM23_mainARNShapeWarningNonNilForBareModelID() async throws {
        let dir = try makeTempDir()
        let vm = makeViewModel(tempDir: dir)
        vm.mainModelARN = "us.anthropic.claude-sonnet-4-6"
        XCTAssertNotNil(vm.mainARNShapeWarning,
            "mainARNShapeWarning must be non-nil for a bare model ID without arn:aws:bedrock: prefix (soft hint)")
    }

    // MARK: - MVM-24

    /// mainARNShapeWarning must be nil when the field is empty - no
    /// spurious warning should appear before the user has typed anything.
    func test_MVM24_mainARNShapeWarningNilWhenFieldEmpty() async throws {
        let dir = try makeTempDir()
        let vm = makeViewModel(tempDir: dir)
        vm.mainModelARN = ""
        XCTAssertNil(vm.mainARNShapeWarning,
            "mainARNShapeWarning must be nil when the ARN field is empty (no spurious shape warning)")
    }

    // MARK: - MVM-25

    /// mainARNRequiredError must be non-nil when the field is empty
    /// (blocking the user from applying) and nil when it is filled.
    func test_MVM25_mainARNRequiredErrorNonNilWhenEmptyNilWhenFilled() async throws {
        let dir = try makeTempDir()
        let vm = makeViewModel(tempDir: dir)

        vm.mainModelARN = ""
        XCTAssertNotNil(vm.mainARNRequiredError,
            "mainARNRequiredError must be non-nil when ARN field is empty (hard block)")

        vm.mainModelARN = "   "
        XCTAssertNotNil(vm.mainARNRequiredError,
            "mainARNRequiredError must be non-nil for whitespace-only input")

        vm.mainModelARN = "arn:aws:bedrock:us-east-1:123:inference-profile/us.anthropic.claude-sonnet-4-6"
        XCTAssertNil(vm.mainARNRequiredError,
            "mainARNRequiredError must be nil once the field contains a non-empty value")
    }

    // MARK: - MVM-26

    /// applyModelConfig with an empty mainModelARN must NOT write
    /// `main_model_arn` to settings.json, but must still write `main_model_id`
    /// so the picker selection is preserved for when the user later fills in the ARN.
    func test_MVM26_applyModelConfigWithEmptyARNOmitsARNKeyButWritesModelID() async throws {
        let dir = try makeTempDir()
        let settingsURL = dir.appendingPathComponent("settings.json")
        let vm = ModelsViewModel(settingsURL: settingsURL)

        // Ensure ARN is empty - the gate condition.
        vm.mainModelARN = ""
        vm.applyModelConfig()

        let data = try Data(contentsOf: settingsURL)
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any],
            "settings.json must exist after applyModelConfig even when ARN is empty"
        )

        // main_model_arn must be absent (not persisted when empty).
        XCTAssertNil(json["main_model_arn"],
            "main_model_arn must NOT be written to settings.json when mainModelARN is empty")

        // main_model_id must still be written so the picker selection survives.
        XCTAssertNotNil(json["main_model_id"],
            "main_model_id must still be written to settings.json even when mainModelARN is empty")
        XCTAssertFalse((json["main_model_id"] as? String ?? "").isEmpty,
            "main_model_id must be a non-empty string")
    }
}
