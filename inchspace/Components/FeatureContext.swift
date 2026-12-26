import Foundation

/// Builds the initial, module-only prompt used by "Ask AI from this page".
///
/// Page stores are deliberately not serialized. The model starts with a stable destination and
/// must discover safe facts through registered tools; object references are resolved locally.
nonisolated enum FeatureContextPrompt {
    static func initial(for destination: SidebarDestination) -> String {
        let capability = FeatureCapabilityRegistry.capability(for: destination)
        return "我正在「\(destination.title)」页面工作。请先依据本轮实际提供的工具说明你能安全读取哪些状态、"
            + "下一步可以做什么；不要假定未提供的工具可用。此模块的受控上限为状态 L\(capability.state.rawValue)、"
            + "操作 L\(capability.action?.rawValue ?? 0)、配置 L\(capability.configuration?.rawValue ?? 0)，"
            + "原始内容始终留在本机。需要更多信息时使用已注册工具，不要猜测当前页面的本地数据。"
    }
}
