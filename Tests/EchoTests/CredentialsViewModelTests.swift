/// Tests/EchoTests/CredentialsViewModelTests.swift
/// Unit tests for CredentialsViewModel validation and persistence logic.
///
/// Original coverage:
///   testDefaultRegionIsValid              - all four required fields filled -> isValid true
///   testEmptyAccessKeyInvalidates         - empty accessKeyID -> isValid false
///   testWhitespaceOnlyAccessKeyInvalidates - whitespace-only accessKeyID -> isValid false
///   testEmptySecretKeyInvalidates         - empty secretAccessKey -> isValid false
///   testUnknownRegionInvalidates          - unknown region code -> isValid false
///   testAllKnownRegionsAreValid           - every bedrockRegions entry is accepted
///   testCanSaveFalseWhileSaving           - isSaving=true blocks canSave
///   testSessionTokenOptional              - sessionToken is optional
///
/// ARN-required tests:
///   CVM-A   isValid false when mainModelARN is empty (other three fields filled)
///   CVM-B   isValid false when mainModelARN is whitespace-only
///   CVM-C   isValid true with all four required fields filled
///   CVM-D   mainARNShapeWarning nil for value starting with arn:aws:bedrock:
///   CVM-E   mainARNShapeWarning non-nil for bare model ID (soft hint, non-blocking)
///   CVM-F   mainARNShapeWarning nil when ARN field is empty (no spurious warning)
///   CVM-G   persistMainModelARN (via save) writes main_model_arn + bedrock_region,
///           merges into existing settings.json without destroying other keys

import XCTest
@testable import Echo

@MainActor
final class CredentialsViewModelTests: XCTestCase {

    private var vm: CredentialsViewModel!

    // MARK: - Helpers

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    override func setUp() {
        vm = CredentialsViewModel()
        // Default valid state - all four required fields (mainModelARN included).
        vm.accessKeyID     = "AKIATEST1234567890AB"
        vm.secretAccessKey = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
        vm.region          = "us-east-1"
        vm.sessionToken    = ""
        vm.mainModelARN    = "arn:aws:bedrock:us-east-1:123456789012:inference-profile/us.anthropic.claude-sonnet-4-6"
    }

    override func tearDown() {
        vm = nil
    }

    // MARK: - Existing validation tests - now include mainModelARN in valid baseline

    func testDefaultRegionIsValid() {
        XCTAssertTrue(vm.isValid, "Default filled-in state (including mainModelARN) should be valid")
        XCTAssertTrue(vm.canSave)
    }

    func testEmptyAccessKeyInvalidates() {
        vm.accessKeyID = ""
        XCTAssertFalse(vm.isValid, "Empty accessKeyID should invalidate")
        XCTAssertFalse(vm.canSave)
    }

    func testWhitespaceOnlyAccessKeyInvalidates() {
        vm.accessKeyID = "   "
        XCTAssertFalse(vm.isValid, "Whitespace-only accessKeyID should invalidate")
    }

    func testEmptySecretKeyInvalidates() {
        vm.secretAccessKey = ""
        XCTAssertFalse(vm.isValid, "Empty secretAccessKey should invalidate")
    }

    func testUnknownRegionInvalidates() {
        vm.region = "xx-nowhere-99"
        XCTAssertFalse(vm.isValid, "Unknown region should invalidate")
    }

    func testAllKnownRegionsAreValid() {
        for region in bedrockRegions {
            vm.region = region.code
            XCTAssertTrue(vm.isValid,
                          "Known region '\(region.code)' should be valid")
        }
    }

    func testCanSaveFalseWhileSaving() {
        XCTAssertTrue(vm.canSave)
        vm.isSaving = true
        XCTAssertFalse(vm.canSave, "canSave should be false while isSaving is true")
    }

    func testSessionTokenOptional() {
        vm.sessionToken = ""
        XCTAssertTrue(vm.isValid, "Empty sessionToken is valid (it is optional)")
        vm.sessionToken = "SomeToken"
        XCTAssertTrue(vm.isValid, "Non-empty sessionToken should still be valid")
    }

    // MARK: - CVM-A

    /// mainModelARN is required - isValid must be false
    /// when only the ARN field is empty and all other three fields are filled.
    func test_CVMA_isValidFalseWhenOnlyARNEmpty() {
        vm.mainModelARN = ""
        XCTAssertFalse(vm.isValid,
            "isValid must be false when mainModelARN is empty (onboarding requirement)")
        XCTAssertFalse(vm.canSave,
            "canSave must also be false when isValid is false")
    }

    // MARK: - CVM-B

    /// Whitespace-only ARN must not pass the non-empty check.
    func test_CVMB_isValidFalseWhenARNIsWhitespaceOnly() {
        vm.mainModelARN = "   \t\n  "
        XCTAssertFalse(vm.isValid,
            "isValid must be false when mainModelARN is whitespace-only")
    }

    // MARK: - CVM-C

    /// isValid is true when all four required fields are non-empty.
    func test_CVMC_isValidTrueWithAllFourFieldsFilled() {
        // setUp provides a fully-valid baseline - just assert.
        XCTAssertTrue(vm.isValid,
            "isValid must be true when all four required fields are non-empty")
    }

    // MARK: - CVM-D

    /// mainARNShapeWarning must be nil for a value that starts with
    /// `arn:aws:bedrock:` - no soft hint needed for the expected ARN shape.
    func test_CVMD_shapeWarningNilForWellFormedBedrockARN() {
        vm.mainModelARN = "arn:aws:bedrock:us-east-1:111122223333:inference-profile/us.anthropic.claude-sonnet-4-6"
        XCTAssertNil(vm.mainARNShapeWarning,
            "mainARNShapeWarning must be nil for a value starting with arn:aws:bedrock:")
    }

    // MARK: - CVM-E

    /// mainARNShapeWarning must be non-nil for a bare model ID so the user
    /// gets a soft hint. This must NOT block save - custom IDs are valid.
    func test_CVME_shapeWarningNonNilForBareModelID() {
        vm.mainModelARN = "us.anthropic.claude-sonnet-4-6"
        XCTAssertNotNil(vm.mainARNShapeWarning,
            "mainARNShapeWarning must be non-nil for a bare model ID (soft hint, non-blocking)")
        // Critically: isValid must still be true - the hint is non-blocking.
        XCTAssertTrue(vm.isValid,
            "isValid must remain true with a bare custom model ID — soft hint must not block save")
    }

    // MARK: - CVM-F

    /// mainARNShapeWarning must be nil when the field is empty - the hard
    /// required-error path applies instead; no overlapping soft warning.
    func test_CVMF_shapeWarningNilWhenFieldEmpty() {
        vm.mainModelARN = ""
        XCTAssertNil(vm.mainARNShapeWarning,
            "mainARNShapeWarning must be nil when the ARN field is empty (no spurious shape hint)")
    }

    // MARK: - CVM-G

    /// persistMainModelARN (exercised via save()) must write `main_model_arn`
    /// and `bedrock_region` to settings.json and must merge without destroying
    /// keys written by other components.
    ///
    /// Strategy: pre-seed settings.json with an unrelated key, call save() with
    /// a test Keychain service + temp settingsURL, then read back the file and
    /// verify the merge is clean.
    func test_CVMG_saveWritesARNAndRegionMergingExistingKeys() async throws {
        let dir = try makeTempDir()
        let settingsURL = dir.appendingPathComponent("settings.json")

        // Pre-seed settings.json with a key from another component.
        let seed: [String: Any] = ["some_other_key": "existing_value"]
        let seedData = try JSONSerialization.data(withJSONObject: seed, options: [.prettyPrinted])
        try seedData.write(to: settingsURL)

        // Use a test-isolated Keychain service name to avoid touching production entries.
        let testStore = KeychainStore(serviceName: "app.echo.Echo.bedrock.cvm-g-test")

        // Clean any leftover entry from a previous crashed run.
        try? await testStore.clearBedrockCredentials()

        let expectation = XCTestExpectation(description: "onSave callback")

        vm.region = "eu-west-1"
        vm.mainModelARN = "arn:aws:bedrock:eu-west-1:999988887777:inference-profile/us.anthropic.claude-sonnet-4-6"

        vm.save(store: testStore, settingsURL: settingsURL) {
            expectation.fulfill()
        }

        await fulfillment(of: [expectation], timeout: 5.0)

        // Clean up Keychain test entry.
        try? await testStore.clearBedrockCredentials()

        // Read back settings.json and verify merge behavior.
        let data = try Data(contentsOf: settingsURL)
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any],
            "settings.json must be valid JSON after save()"
        )

        // main_model_arn must be written.
        XCTAssertEqual(
            json["main_model_arn"] as? String,
            "arn:aws:bedrock:eu-west-1:999988887777:inference-profile/us.anthropic.claude-sonnet-4-6",
            "main_model_arn must be written by persistMainModelARN"
        )

        // bedrock_region must be written alongside the ARN.
        XCTAssertEqual(
            json["bedrock_region"] as? String,
            "eu-west-1",
            "bedrock_region must be written by persistMainModelARN"
        )

        // Merge check: the pre-existing key must survive the write.
        XCTAssertEqual(
            json["some_other_key"] as? String,
            "existing_value",
            "persistMainModelARN must merge into existing settings.json without destroying other keys"
        )
    }
}
