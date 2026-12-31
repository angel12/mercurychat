#if os(iOS)
    import ActivityKit
    import Foundation

    /// A running turn's Live Activity. Attributes stay on the device: no push
    /// carries them, so the title may be here and nowhere else.
    struct AgentActivityAttributes: ActivityAttributes {
        typealias ContentState = AgentActivityContent
        /// For `AgentActivityLink`.
        var link: UUID
        /// The chat's title, if the user wants it on the Lock Screen.
        var title: String?
    }
#endif
