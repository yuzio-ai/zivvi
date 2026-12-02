import AgentRuntimeCore
import Foundation
@testable import OrchestrationCore
import XCTest
@testable import Zivvi

final class ACPConfigurationIdentityTests: XCTestCase {
    private let composed = RuntimeModel(provider: "fixture", modelID: "mod\u{00E9}", name: "Model")
    private let decomposed = RuntimeModel(provider: "fixture", modelID: "mode\u{0301}", name: "Model")

    func testModelCataloguesPreserveExactSelectionAcrossFavoriteAndHiddenStates() {
        var preferences = WorkspaceModelPreferences()
        preferences.defaultModel = decomposed
        preferences.favorites = [decomposed]
        preferences.hiddenModelIDs = [composed.id] // Legacy snapshot.
        let settings = ModelSettingsCatalogue(models: [composed, decomposed], preferences: preferences)
        XCTAssertEqual(settings.all, [composed, decomposed])
        XCTAssertEqual(settings.rows(in: .all), [decomposed])
        XCTAssertFalse(settings.rowStatus(for: composed.identity, verified: true).favorite)
        XCTAssertFalse(settings.rowStatus(for: composed.identity, verified: true).isDefault)
        XCTAssertTrue(settings.rowStatus(for: decomposed.identity, verified: true).favorite)
        XCTAssertTrue(settings.rowStatus(for: decomposed.identity, verified: true).isDefault)

        let picker = ModelPickerCatalogue(models: [composed, decomposed], preferences: preferences,
                                          retaining: [composed.identity])
        var position = ModelPickerBrowsingPosition()
        position.update(catalogue: picker, sameCatalogue: false, query: "", selectedModelID: decomposed.identity)
        XCTAssertEqual(position.topModelID, decomposed.identity)
        XCTAssertEqual(picker.rows(scope: .favorites, query: ""), [decomposed, composed])
    }

    func testHiddenByteDistinctModelsRoundTripAndCanBeRestoredIndependently() throws {
        var preferences = WorkspaceModelPreferences()
        preferences.hiddenModelIDs = [composed.id] // Legacy snapshot.
        preferences.setVisible(false, model: decomposed)
        let persisted = try JSONEncoder().encode(preferences)
        var reopened = try JSONDecoder().decode(WorkspaceModelPreferences.self, from: persisted)
        XCTAssertEqual(reopened.hiddenModelIdentities, [composed.identity, decomposed.identity])
        XCTAssertEqual(Set(reopened.savedModelReferences.map(\.identity)), [composed.identity, decomposed.identity])
        reopened.setVisible(true, model: composed)
        XCTAssertEqual(reopened.hiddenModelIdentities, [decomposed.identity])
        XCTAssertEqual(reopened.pickerModels(from: [composed, decomposed], keeping: [], showAll: true), [composed])
    }

    func testLegacyUnicodeHiddenKeyCannotCollideWithNewASCIIKey() {
        let kelvin = RuntimeModel(provider: "fixture", modelID: "\u{212A}", name: "Kelvin")
        let ascii = RuntimeModel(provider: "fixture", modelID: "K", name: "ASCII")
        XCTAssertEqual(kelvin.id, ascii.id)
        var preferences = WorkspaceModelPreferences()
        preferences.hiddenModelIDs = [kelvin.id]
        preferences.setVisible(false, model: ascii)
        XCTAssertEqual(preferences.hiddenModelIdentities, [kelvin.identity, ascii.identity])
        preferences.setVisible(true, model: kelvin)
        XCTAssertEqual(preferences.hiddenModelIdentities, [ascii.identity])
    }

    func testReasoningChoicesKeepEmptyAndCanonicallyEquivalentValuesSeparate() {
        let levels = [composed.modelID, decomposed.modelID, "", "", composed.modelID]
        let choices = ModelReasoningChoice.advertised(levels)
        XCTAssertEqual(choices.count, 3)
        XCTAssertEqual(choices.compactMap { $0.value.map { Data($0.utf8) } }, levels.prefix(3).map { Data($0.utf8) })
        XCTAssertEqual(Set(choices + [ModelReasoningChoice(nil)]).count, 4)
        XCTAssertNotEqual(ModelReasoningChoice(nil), ModelReasoningChoice(""))
    }

    func testModelAndModeIdentityCannotCollideAtComponentBoundariesOrThroughNormalization() {
        let providerWithSlash = RuntimeModel(provider: "provider/sub", modelID: "id", name: "Model")
        let modelWithSlash = RuntimeModel(provider: "provider", modelID: "sub/id", name: "Model")
        XCTAssertEqual(providerWithSlash.id, modelWithSlash.id)
        XCTAssertNotEqual(providerWithSlash.identity, modelWithSlash.identity)
        XCTAssertNotEqual(composed, decomposed)
        let firstMode = RuntimeModeOption(id: composed.modelID, name: "Mode")
        let secondMode = RuntimeModeOption(id: decomposed.modelID, name: "Mode")
        XCTAssertEqual(Set([firstMode, secondMode]).count, 2)
    }
}
