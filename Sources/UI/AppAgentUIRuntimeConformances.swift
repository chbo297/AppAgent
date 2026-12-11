// UI 层类型的 AppAgentRuntimeOwned 归属标记，与 Core 类型的标记分开存放：
// Core（Sources/Core/HostCapability/AppAgentRuntimeConformances.swift）不引用任何 UI 类型。
// Explicit identities also work when the SDK is compiled into the host module.

#if canImport(UIKit)
import UIKit

extension AppAgentWindow: AppAgentRuntimeOwned {}
extension AgentUI: AppAgentRuntimeOwned {}
extension AgentWorkspaceUI: AppAgentRuntimeOwned {}
extension AppAgentViewController: AppAgentRuntimeOwned {}
extension AppAgentInputBar: AppAgentRuntimeOwned {}
extension AppAgentMenuButton: AppAgentRuntimeOwned {}
extension AppAgentTextView: AppAgentRuntimeOwned {}
extension AppAgentKeyboardObserver: AppAgentRuntimeOwned {}
extension AppAgentVoiceRecognitionManager: AppAgentRuntimeOwned {}
extension AppAgentDebugViewController: AppAgentRuntimeOwned {}
extension AppAgentFailureDemoViewController: AppAgentRuntimeOwned {}
extension AppAgentRegionDebugViewController: AppAgentRuntimeOwned {}
extension AppAgentRegionDebugOverlay: AppAgentRuntimeOwned {}
extension AppAgentRegionDebugWindow: AppAgentRuntimeOwned {}
extension AppAgentRegionOutlineView: AppAgentRuntimeOwned {}
extension AppAgentRegionDebugPanelView: AppAgentRuntimeOwned {}
extension AppAgentSettingsViewController: AppAgentRuntimeOwned {}
extension AppAgentChatPanelCoordinator: AppAgentRuntimeOwned {}
extension AppAgentChatPanelContainerView: AppAgentRuntimeOwned {}
extension AppAgentChatPanelView: AppAgentRuntimeOwned {}
extension AppAgentChatPanelNavigationBar: AppAgentRuntimeOwned {}
extension AppAgentChatMessageListView: AppAgentRuntimeOwned {}
extension AppAgentChatScrollTrace: AppAgentRuntimeOwned {}
extension AppAgentActivityView: AppAgentRuntimeOwned {}
extension AppAgentRunStageStripView: AppAgentRuntimeOwned {}
extension AppAgentDecisionCardView: AppAgentRuntimeOwned {}
extension AppAgentDecisionCardController: AppAgentRuntimeOwned {}
extension ChatMessageCell: AppAgentRuntimeOwned {}
extension ChatMessageHeightCache: AppAgentRuntimeOwned {}
extension AppAgentSessionSidebarView: AppAgentRuntimeOwned {}
extension AppAgentSessionListView: AppAgentRuntimeOwned {}
extension AppAgentVoiceInputCoordinator: AppAgentRuntimeOwned {}
extension AppAgentVoiceInputOverlayView: AppAgentRuntimeOwned {}
extension AppAgentVoiceEditModeSession: AppAgentRuntimeOwned {}
extension AppAgentVoiceBubbleView: AppAgentRuntimeOwned {}
extension AppAgentVoiceBottomPanelView: AppAgentRuntimeOwned {}
extension AppAgentVoiceWaveformView: AppAgentRuntimeOwned {}
extension AppAgentVoiceActionZoneView: AppAgentRuntimeOwned {}

#endif
