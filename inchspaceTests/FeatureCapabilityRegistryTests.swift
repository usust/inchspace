import XCTest
@testable import inchspace

@MainActor
final class FeatureCapabilityRegistryTests: XCTestCase {
    func testEveryDestinationHasAnExplicitCapability() {
        XCTAssertEqual(FeatureCapabilityRegistry.all.count, SidebarDestination.allCases.count)
        XCTAssertEqual(Set(FeatureCapabilityRegistry.all.keys), Set(SidebarDestination.allCases))
    }

    func testRawContentAndHighRiskBoundariesRemainLocal() {
        for destination in SidebarDestination.allCases {
            XCTAssertTrue(FeatureCapabilityRegistry.capability(for: destination).rawContentStaysLocal, "\(destination)")
        }
        XCTAssertEqual(FeatureCapabilityRegistry.capability(for: .bitwarden).highestLevel, .localSelection)
        XCTAssertEqual(FeatureCapabilityRegistry.capability(for: .environmentVariables).state, .summary)
        XCTAssertEqual(FeatureCapabilityRegistry.capability(for: .radixCalculator).highestLevel, .localOnly)
        XCTAssertEqual(FeatureCapabilityRegistry.capability(for: .desktopPet).configuration, .configuration)
    }

    func testExistingToolsDoNotExceedDeclaredDestinationCapabilities() {
        for tool in AIChatTool.allCases {
            XCTAssertTrue(FeatureCapabilityRegistry.allows(tool), "\(tool)")
        }
        let chat = AIChatSession(AIChatConversation())
        XCTAssertEqual(chat.availableTools, AIChatTool.allCases.filter(FeatureCapabilityRegistry.allows))
        chat.assistantEnabled = false
        XCTAssertTrue(chat.availableTools.isEmpty)
    }
}
