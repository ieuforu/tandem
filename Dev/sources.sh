# Share source lists between the live host and isolated fixtures.
# Keep process-backed RPC out of tests that supply their own wire double.
CHAT_SOURCES=(Sources/{Features,ChatTypes,DeltaClock,Chat,Bridge,Attachment,Runtime,Streaming,Activity}.swift)
MAC_CHAT_SOURCES=("${CHAT_SOURCES[@]}" Sources/{Model,Usage}.swift)
CORE_SOURCES=("${MAC_CHAT_SOURCES[@]}" Sources/RPC.swift)
UI_SOURCES=(
  Sources/{ReplyWidget,WidgetWeb,WidgetStyle,GenUIBundle}.swift
  Sources/{ContextRecords,ContextReport,ContextPanel}.swift
  Sources/{Glass,Onboarding,Desk,Sidebar,Sessions,HistorySearch,ReplyMarkdown,Formula,Transcript,ReplyContent}.swift
  Sources/{Composer,Workspace,Selection,Typography,ActivityRows,TimelinePolicy,Timeline,TimelineRows}.swift
)
VIEW_SOURCES=("${UI_SOURCES[@]}" Sources/{Panels,ContextCompaction}.swift)
