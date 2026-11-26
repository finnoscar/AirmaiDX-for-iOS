import SwiftUI

enum RuntimeTheme {
    static let background = LinearGradient(
        colors: [Color(red: 0.025, green: 0.07, blue: 0.16), Color(red: 0.035, green: 0.16, blue: 0.30)],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
}

struct RuntimePanel<Content: View>: View {
    let title: LocalizedStringKey
    let symbol: String
    let content: Content

    init(_ title: LocalizedStringKey, symbol: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.symbol = symbol
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(title, systemImage: symbol).font(.headline)
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

