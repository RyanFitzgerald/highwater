/// Reversible table sorting for the inspector and investigation panels.
public struct RowOrder<Field: Equatable>: Equatable {
  public private(set) var column: Field
  public private(set) var ascending: Bool

  public init(column: Field, ascending: Bool = false) {
    self.column = column
    self.ascending = ascending
  }

  public mutating func select(_ next: Field, ascendingFirst: Bool) {
    ascending = column == next ? !ascending : ascendingFirst
    column = next
  }

  // Compute each key once. Equal values keep their source order. Unknowns always go last.
  public func sorted<Row, Value: Comparable>(_ rows: [Row], by key: (Row) -> Value?) -> [Row] {
    rows.map { ($0, key($0)) }.sorted { a, b in
      guard let left = a.1 else { return false }
      guard let right = b.1 else { return true }
      return ascending ? left < right : left > right
    }.map { $0.0 }
  }
}
