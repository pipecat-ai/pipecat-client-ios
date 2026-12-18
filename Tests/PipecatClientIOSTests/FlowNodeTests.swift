import XCTest
@testable import PipecatClientIOS

@MainActor
final class FlowNodeTests: ClientTestCase {
    func testTheClientKeepsTheLatestNode() async throws {
        XCTAssertNil(client.flowNode)
        try await receive("flow-node-entered", data: .object(["node": "greet"]))
        try await receive(
            "flow-node-entered",
            data: .object([
                "node": "verify.check_birthday", "previous_node": "greet", "function": "wants_to_book",
                "parent": "verify",
            ])
        )
        XCTAssertEqual(
            client.flowNode,
            FlowNodeEnteredData(
                node: "verify.check_birthday",
                previousNode: "greet",
                function: "wants_to_book",
                parent: "verify"
            )
        )
        XCTAssertEqual(delegate.calls.filter { $0.name == "onFlowNodeEntered" }.count, 2)
    }

    func testDisconnectingForgetsTheNode() async throws {
        try await receive("flow-node-entered", data: .object(["node": "greet"]))
        try await client.disconnect()
        XCTAssertNil(client.flowNode)
    }
}
