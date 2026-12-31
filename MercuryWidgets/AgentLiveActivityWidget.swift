import ActivityKit
import SwiftUI
import WidgetKit

/// A running turn on the Lock Screen and in the Dynamic Island. A tap opens
/// its chat.
struct AgentLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: AgentActivityAttributes.self) { context in
            AgentActivityLockScreen(status: .init(context), title: context.attributes.title)
                .padding(16)
                .widgetURL(AgentActivityLink.url(context.attributes.link))
        } dynamicIsland: { context in
            let status = AgentActivityStatus(context)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: status.systemImage)
                        .font(.title2)
                        .foregroundStyle(status.tint)
                        .accessibilityHidden(true)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    AgentActivityTimer(status: status).frame(maxWidth: 64)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.attributes.title ?? "Hermes").font(.headline).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    AgentActivityLabel(status: status)
                }
            } compactLeading: {
                Image(systemName: status.systemImage)
                    .foregroundStyle(status.tint)
                    .accessibilityLabel("Hermes: \(status.label)")
            } compactTrailing: {
                if status.startedAt != nil {
                    AgentActivityTimer(status: status).frame(maxWidth: 52)
                } else {
                    Text(status.shortLabel).font(.caption).foregroundStyle(status.tint)
                }
            } minimal: {
                Image(systemName: status.systemImage)
                    .foregroundStyle(status.tint)
                    .accessibilityLabel("Hermes: \(status.label)")
            }
            .keylineTint(status.tint)
            .widgetURL(AgentActivityLink.url(context.attributes.link))
        }
    }
}

/// What to draw. Once the activity is stale, that nobody has said anything
/// lately, instead of the last thing that was said.
struct AgentActivityStatus {
    var label: String
    var shortLabel: String
    var detail: String?
    var systemImage: String
    var tint: Color
    /// Nil when nothing should count up.
    var startedAt: Date?

    init(_ context: ActivityViewContext<AgentActivityAttributes>) {
        self.init(context.state, isStale: context.isStale)
    }

    init(_ content: AgentActivityContent, isStale: Bool) {
        let state = content.state
        guard !isStale || state.isFinal else {
            label = "Out of date"
            shortLabel = "Old"
            detail = "Open Mercury Chat to see how it's going."
            systemImage = "arrow.clockwise"
            tint = .secondary
            return
        }
        label = state.label
        shortLabel = state.label
        systemImage = state.systemImage
        tint =
            switch state {
            case .approval, .answer: .orange
            case .failed: .red
            case .finished: .green
            case .stopped: .secondary
            case .working: .accentColor
            }
        startedAt = state.isFinal ? nil : content.startedAt
    }
}

struct AgentActivityLockScreen: View {
    let status: AgentActivityStatus
    let title: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title ?? "Hermes").font(.headline).lineLimit(1)
                Spacer(minLength: 8)
                AgentActivityTimer(status: status)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: 72)
            }
            AgentActivityLabel(status: status)
        }
    }
}

struct AgentActivityLabel: View {
    let status: AgentActivityStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(status.label, systemImage: status.systemImage)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(status.tint)
                .lineLimit(1)
            if let detail = status.detail {
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct AgentActivityTimer: View {
    let status: AgentActivityStatus

    var body: some View {
        if let startedAt = status.startedAt {
            Text(startedAt, style: .timer)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
    }
}
