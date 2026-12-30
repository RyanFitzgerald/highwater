import XCTest

@testable import Highwater

final class TableOrderTests: XCTestCase {
  func testToggleAndMissingValues() {
    var order = TableOrder(column: .memory)
    let values: [Int64?] = [nil, 12, -2, 3, 0, nil]
    XCTAssertEqual(order.sorted(values) { $0 }, [12, 3, 0, -2, nil, nil])
    order.select(.memory)
    XCTAssertEqual(order.sorted(values) { $0 }, [-2, 0, 3, 12, nil, nil])
    order.select(.cpu)
    XCTAssertFalse(order.ascending)
    order.select(.name)
    XCTAssertTrue(order.ascending)
    let items = ["first", "second", "third"]
    XCTAssertEqual(order.sorted(items) { _ in 0 }, items)
  }
}
