import SwiftUI

/// One reading column for every pane. Headers and control labels share
/// a leading edge, and related rows are separated only by a fine rule.
struct SettingsForm<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                ForEach(sections: content) { section in
                    VStack(alignment: .leading, spacing: 0) {
                        if !section.header.isEmpty {
                            HStack { section.header }
                                .font(.system(size: 16, weight: .semibold, design: .rounded))
                                .accessibilityAddTraits(.isHeader)
                                .padding(.bottom, 4)
                        }
                        ForEach(section.content) { row in
                            if row.id != section.content.first?.id {
                                Divider().opacity(0.55)
                            }
                            row
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 11)
                        }
                        if !section.footer.isEmpty {
                            HStack { section.footer }
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.top, 3)
                        }
                    }
                }
            }
            .font(.system(size: 13.5))
            .toggleStyle(.switch)
            .labeledContentStyle(SettingsControlStyle())
            .pickerStyle(.menu)
            .padding(.horizontal, 36)
            .padding(.top, 16)
            .padding(.bottom, 32)
        }
    }
}

/// Keep the native controls aligned, even when a description wraps.
private struct SettingsControlStyle: LabeledContentStyle {
    @Environment(\.colorScheme) private var scheme

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 22) {
            VStack(alignment: .leading, spacing: 4) {
                Group(subviews: configuration.label) { labels in
                    ForEach(labels) { label in
                        if label.id == labels.first?.id {
                            label.font(.system(size: 13.5, weight: .medium))
                        } else {
                            label.font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            configuration.content
                .tint(scheme == .dark ? Color(red: 0.59, green: 0.63, blue: 1) : .indigo)
                .controlSize(.small)
                .fixedSize()
        }
    }
}
