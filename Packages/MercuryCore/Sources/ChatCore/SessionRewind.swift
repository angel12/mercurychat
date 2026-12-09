import MercuryKit

/// The session authority announces a committed `rewind` (a checkpoint
/// restore's chat rewind, or `/undo`) to every viewer as `session.updated`
/// with `operation: "rewind"` and `rewound_count`. Viewers that didn't make
/// the change must refetch, or they keep showing the removed turn.
public enum SessionRewind {
    public static let eventType = "session.updated"

    /// Rows the rewind removed, or nil when `event` isn't a rewind that
    /// removed any. A rewind receipt without a count still removed a turn.
    public static func removedRows(in event: GatewayEvent) -> Int? {
        guard event.type == eventType, event.payload["operation"]?.stringValue == "rewind" else { return nil }
        let count = event.payload["rewound_count"]?.intValue ?? 1
        return count > 0 ? count : nil
    }
}
