import SwiftUI

struct Segments<Value: Hashable>: View {
  let options: [(Value, String)]
  let selection: Value
  let onSelect: (Value) -> Void

  init(options: [(Value, String)], selection: Value, onSelect: @escaping (Value) -> Void) {
    self.options = options
    self.selection = selection
    self.onSelect = onSelect
  }

  init(options: [(Value, String)], selection: Binding<Value>) {
    self.init(options: options, selection: selection.wrappedValue) { selection.wrappedValue = $0 }
  }

  var body: some View {
    HStack(spacing: 1) {
      ForEach(options, id: \.0) { option, title in
        let selected = option == selection
        Button {
          onSelect(option)
        } label: {
          Text(title).font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(selected ? Color.ink : Color.muted)
            .padding(.horizontal, 14).frame(minWidth: 68, minHeight: 24)
            .background(selected ? Color.control : .clear, in: RoundedRectangle(cornerRadius: 6))
            .overlay(
              RoundedRectangle(cornerRadius: 6).strokeBorder(
                selected ? Color.muted.opacity(0.22) : .clear)
            )
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
      }
    }.padding(3).background(Color.segment, in: RoundedRectangle(cornerRadius: 9)).fixedSize()
  }
}

struct SearchBox: View {
  let prompt: String
  @Binding var text: String
  @FocusState private var focused: Bool
  var body: some View {
    HStack(spacing: 7) {
      Image(systemName: "magnifyingglass").foregroundStyle(Color.muted)
      TextField(prompt, text: $text).textFieldStyle(.plain).focused($focused)
        .onExitCommand {
          text = ""
          focused = false
        }
      if !text.isEmpty {
        Button {
          text = ""
        } label: {
          Image(systemName: "xmark.circle.fill").foregroundStyle(Color.muted)
        }
        .buttonStyle(.plain).accessibilityLabel("Clear search")
      }
    }.padding(.horizontal, 10).frame(height: 30)
      .background(Color.sheet, in: RoundedRectangle(cornerRadius: 8))
      .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(focused ? Color.current : Color.rule))
  }
}

struct InspectRowStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    Row(content: configuration.label, pressed: configuration.isPressed)
  }
  private struct Row: View {
    let content: ButtonStyleConfiguration.Label
    let pressed: Bool
    @State private var hovered = false
    var body: some View {
      content.contentShape(Rectangle())
        .background(Color.current.opacity(pressed ? 0.16 : hovered ? 0.08 : 0))
        .onHover { hovered = $0 }
    }
  }
}

struct DetailRowStyle: LabeledContentStyle {
  func makeBody(configuration: Configuration) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 12) {
      configuration.label.foregroundStyle(Color.muted)
      Spacer(minLength: 0)
      configuration.content.multilineTextAlignment(.trailing).textSelection(.enabled)
    }
  }
}
