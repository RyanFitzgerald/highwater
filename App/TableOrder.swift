import InvestigationKit
import SwiftUI

enum TableColumn {
  case name, workers, memory, cpu, disk, change, pid, owner, received, sent, coverage, traffic, age
}

typealias TableOrder = RowOrder<TableColumn>

extension RowOrder where Field == TableColumn {
  mutating func select(_ next: TableColumn) {
    select(next, ascendingFirst: [.name, .pid, .owner, .coverage].contains(next))
  }
}

struct SortHeader: View {
  let title: String
  let column: TableColumn
  @Binding var order: TableOrder
  let width: CGFloat?
  init(
    _ title: String, _ column: TableColumn, _ order: Binding<TableOrder>,
    _ width: CGFloat? = nil
  ) {
    self.title = title
    self.column = column
    _order = order
    self.width = width
  }

  var body: some View {
    let selected = order.column == column
    Button {
      order.select(column)
    } label: {
      HStack(spacing: 3) {
        if selected && width != nil { arrow }
        Text(title).lineLimit(1)
        if selected && width == nil { arrow }
      }
      .foregroundStyle(selected ? Color.activeText : Color.muted)
      .frame(width: width, alignment: .trailing)
      .frame(maxWidth: width == nil ? .infinity : nil, minHeight: 26, alignment: .leading)
      .contentShape(Rectangle())
    }.buttonStyle(.plain).help("Sort by " + title)
      .accessibilityLabel(title).accessibilityValue(
        selected ? (order.ascending ? "Ascending" : "Descending") : "Unsorted")
  }
  private var arrow: some View {
    Image(systemName: order.ascending ? "arrow.up" : "arrow.down")
      .font(.system(size: 10, weight: .bold)).accessibilityHidden(true)
  }
}
