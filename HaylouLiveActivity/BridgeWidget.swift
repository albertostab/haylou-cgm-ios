import ActivityKit
import WidgetKit
import SwiftUI

@main struct BridgeWidgets: WidgetBundle {
    var body: some Widget { BridgeLiveWidget() }
}

struct BridgeLiveWidget: Widget {
    private func status(_ context: ActivityViewContext<BridgeActivityAttributes>) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "applewatch").foregroundStyle(.teal)
            Text("RT2").bold()
            Spacer()
            if let date = context.state.requestedAt {
                Text(context.isStale ? "Invio precedente" : "Invio richiesto")
                Text(date, style: .time).monospacedDigit()
            } else {
                Text("In attesa di invio")
            }
        }.font(.subheadline)
    }

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: BridgeActivityAttributes.self) { context in
            status(context).padding(.horizontal, 16).padding(.vertical, 12)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.bottom) { status(context) }
            } compactLeading: {
                Image(systemName: "applewatch").foregroundStyle(.teal)
            } compactTrailing: {
                EmptyView()
            } minimal: {
                Image(systemName: "applewatch").foregroundStyle(.teal)
            }
        }
    }
}
