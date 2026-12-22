//
//  AIAgentExecutionPolicy.swift
//  AppAgent
//

import Foundation

/// Seconds before the first useful output. Transport activity alone never counts as output.
public struct ModelRequestTimeouts: Sendable, Equatable {
    public let connection: TimeInterval
    public let firstContent: TimeInterval
    public let firstContentLimit: TimeInterval

    public init(connection: TimeInterval = 15, firstContent: TimeInterval = 45, firstContentLimit: TimeInterval = 90) {
        self.connection = connection.isFinite && connection > 0 ? connection : 15
        self.firstContent = firstContent.isFinite && firstContent > 0 ? firstContent : 45
        let limit = firstContentLimit.isFinite && firstContentLimit > 0 ? firstContentLimit : 90
        self.firstContentLimit = max(self.firstContent, limit)
    }
}

/// Execution and safety settings captured by a session at creation time.
///
/// `AIAgentProfile` remains mutable so hosts can change defaults for future
/// sessions. A session receives a value copy of this policy and keeps using it
/// for its entire lifetime.
public struct AIAgentExecutionPolicy: Sendable, Codable {
    public static let defaultMaxIterations = 70
    public static let defaultToolTimeout: TimeInterval = 60
    public static let defaultStreamIdleTimeout: TimeInterval = 25
    public static let defaultToolOutputMaxBytes = 8192
    public static let defaultAutoPersist = true
    public static let defaultToolMutationPolicy: Tool.MutationPolicy = .allowed

    public static let `default` = AIAgentExecutionPolicy()

    /// Shared budget for model requests, tool follow-ups, retries, and fallbacks.
    public var maxIterations: Int

    /// Maximum execution time, excluding SDK waits for scene activation or foreground.
    /// Tools waiting on the user
    /// (`ToolProtocol.waitsForUser`) are exempt.
    public var toolTimeout: TimeInterval

    /// Use the default for unrepresentable host settings. Zero requests an immediate timeout.
    var toolTimeoutNanoseconds: UInt64 {
        let scaled = toolTimeout * 1_000_000_000
        guard toolTimeout >= 0, let deadline = UInt64(exactly: scaled.rounded(.down)) else {
            return UInt64(Self.defaultToolTimeout * 1_000_000_000)
        }
        return deadline
    }

    /// 流式响应里相邻两个事件之间允许的最大间隔（秒）。超过就判这条流卡死、按可重试错误处理。
    ///
    /// 这是「切后台回来界面不动」的兜底闸门：进程被冻结期间连接基本已经死了，而 URLSession
    /// 既不吐数据也不报错，只靠 `requestTimeout`（默认 300s）兜底的话用户要干等 5 分钟。
    /// 判据用墙钟，挂起时长计入空闲，所以回前台后一个 tick 内就会判出来（见 `StreamIdleGuard`）。
    /// `<= 0` 关闭看门狗。默认 25s。连接和首内容等待由 profile.modelRequestTimeouts 决定。收到内容后的上限按实测首事件延迟调整。
    public var streamIdleTimeout: TimeInterval

    /// Agent-wide UTF-8 byte cap for one tool result.
    public var toolOutputMaxBytes: Int

    /// Whether completed runs are automatically persisted.
    public var autoPersist: Bool

    /// Runtime mutation boundary enforced before a tool executes.
    public var toolMutationPolicy: Tool.MutationPolicy

    /// Pilot: send references for historical screenshots and keep explicit image requests inline.
    public var defersHistoricalScreenshots: Bool

    /// Replace previous turns' successful skill reference loads with reload hints in model requests only.
    public var defersHistoricalSkillReferences = false

    public init(
        maxIterations: Int = AIAgentExecutionPolicy.defaultMaxIterations,
        toolTimeout: TimeInterval = AIAgentExecutionPolicy.defaultToolTimeout,
        streamIdleTimeout: TimeInterval = AIAgentExecutionPolicy.defaultStreamIdleTimeout,
        toolOutputMaxBytes: Int = AIAgentExecutionPolicy.defaultToolOutputMaxBytes,
        autoPersist: Bool = AIAgentExecutionPolicy.defaultAutoPersist,
        toolMutationPolicy: Tool.MutationPolicy = AIAgentExecutionPolicy.defaultToolMutationPolicy,
        defersHistoricalScreenshots: Bool = false
    ) {
        self.maxIterations = maxIterations
        self.toolTimeout = toolTimeout
        self.streamIdleTimeout = streamIdleTimeout
        self.toolOutputMaxBytes = toolOutputMaxBytes
        self.autoPersist = autoPersist
        self.toolMutationPolicy = toolMutationPolicy
        self.defersHistoricalScreenshots = defersHistoricalScreenshots
    }

    /// 后加的字段可以缺失。权限字段一旦写入，必须是有效值。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) throws -> T {
            try container.decodeIfPresent(T.self, forKey: key) ?? fallback
        }
        maxIterations = try value(.maxIterations, Self.defaultMaxIterations)
        toolTimeout = try value(.toolTimeout, Self.defaultToolTimeout)
        streamIdleTimeout = try value(.streamIdleTimeout, Self.defaultStreamIdleTimeout)
        toolOutputMaxBytes = try value(.toolOutputMaxBytes, Self.defaultToolOutputMaxBytes)
        autoPersist = try value(.autoPersist, Self.defaultAutoPersist)
        toolMutationPolicy = container.contains(.toolMutationPolicy)
            ? try container.decode(Tool.MutationPolicy.self, forKey: .toolMutationPolicy)
            : Self.defaultToolMutationPolicy
        defersHistoricalScreenshots = try value(.defersHistoricalScreenshots, false)
        defersHistoricalSkillReferences = try value(.defersHistoricalSkillReferences, false)
    }
}
