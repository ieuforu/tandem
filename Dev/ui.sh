#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
source Dev/sources.sh
flags=(-DLIVE)
# Older cores own a per-chat clock. Until the next launch, share the new
# driver among UI clients without referring to symbols missing from that core.
if [[ ! -f "$1/shared-frame-clock" ]]; then flags+=(Sources/DeltaClock.swift); fi
if [[ ! -f "$1/launch-notification" ]]; then flags+=(-DLEGACY_LAUNCH_NOTIFICATION); fi
if [[ ! -f "$1/context-details" ]]; then flags+=(-DLEGACY_CONTEXT_DETAILS); fi
if [[ -f "$1/native-draft-comparison" ]]; then flags+=(-DNATIVE_DRAFT_COMPARISON); fi
if [[ ! -f "$1/shared-arrival" ]]; then flags+=(-DLEGACY_SHARED_ARRIVAL); fi
if [[ ! -f "$1/fast-mode" ]]; then flags+=(-DLEGACY_FAST_MODE); fi
if [[ ! -f "$1/file-edits" ]]; then flags+=(-DLEGACY_FILE_EDITS); fi
if [[ ! -f "$1/activity-metadata" ]]; then flags+=(-DLEGACY_ACTIVITY_METADATA); fi
if [[ ! -f "$1/project-message-queue" ]]; then flags+=(-DLEGACY_MESSAGE_QUEUE); fi
if [[ ! -f "$1/reply-time" ]]; then flags+=(-DLEGACY_REPLY_TIME); fi
if [[ ! -f "$1/context-compaction" ]]; then flags+=(-DLEGACY_COMPACTION); fi
if [[ -f "$1/context-compaction" || -f "$1/account-month" ]]; then flags+=(Sources/ContextCompaction.swift); fi
if [[ ! -f "$1/shared-cwd" ]]; then flags+=(-DLEGACY_CWD); fi
if [[ -f "$1/shared-codex" && ! -f "$1/shared-cwd" ]]; then flags+=(-DLIVE_SHARED_CWD); fi
if [[ ! -f "$1/session-writer" ]]; then flags+=(-DLEGACY_SESSION_WRITER); fi
if [[ ! -f "$1/workspace-recovery" ]]; then flags+=(-DLEGACY_WORKSPACE_RECOVERY); fi
if [[ ! -f "$1/chat-find" ]]; then flags+=(-DLEGACY_CHAT_FIND); fi
if [[ ! -f "$1/inspector-menu" ]]; then flags+=(-DLEGACY_INSPECTOR); fi
if [[ ! -f "$1/finder-folders" ]]; then flags+=(-DLEGACY_FOLDER_OPEN); fi
if [[ ! -f "$1/project-tabs" ]]; then flags+=(-DLEGACY_PROJECT_TABS); fi
if [[ ! -f "$1/numbered-tabs" ]]; then flags+=(-DLEGACY_NUMBERED_TABS); fi
if [[ ! -f "$1/numbered-sidebar" ]]; then flags+=(-DLEGACY_NUMBERED_SIDEBAR); fi
if [[ ! -f "$1/cli-discovery" ]]; then flags+=(-DLEGACY_CLI_DISCOVERY); fi
if [[ ! -f "$1/project-check" ]]; then flags+=(-DLEGACY_PROJECT_CHECK); fi
if [[ ! -f "$1/image-import-notice" ]]; then flags+=(-DLEGACY_IMAGE_IMPORT_NOTICE); fi
if [[ ! -f "$1/image-import-queue" ]]; then flags+=(-DLEGACY_IMAGE_IMPORT_QUEUE); fi
if [[ ! -f "$1/navigation" ]]; then flags+=(-DLEGACY_NAVIGATION); fi
if [[ ! -f "$1/supplement" ]]; then flags+=(-DLEGACY_SUPPLEMENT); fi
if [[ ! -f "$1/supplement-images" ]]; then flags+=(-DLEGACY_SUPPLEMENT_IMAGES); fi
if [[ ! -f "$1/workspace-suspension" ]]; then flags+=(-DLEGACY_SUSPENSION); fi
if [[ ! -f "$1/workspace-commands" ]]; then flags+=(-DLEGACY_WORKSPACE); fi
if [[ ! -f "$1/reading-line" ]]; then flags+=(-DLEGACY_READING_LINE); fi
if [[ ! -f "$1/bookmarks" ]]; then flags+=(-DLEGACY_BOOKMARKS); fi
if [[ ! -f "$1/scoped-search" ]]; then flags+=(-DLEGACY_SEARCH); fi
if [[ ! -f "$1/included-ids" ]]; then flags+=(-DLEGACY_INCLUDED_IDS); fi
if [[ ! -f "$1/command-output" ]]; then flags+=(-DLEGACY_COMMAND_OUTPUT); fi
if [[ ! -f "$1/transcript" ]]; then flags+=(-DLEGACY_TRANSCRIPT); fi
if [[ ! -f "$1/prepend" ]]; then flags+=(-DLEGACY_PREPEND); fi
if [[ ! -f "$1/tail-page" ]]; then flags+=(-DLEGACY_TAIL_PAGE); fi
if [[ ! -f "$1/tool-page" ]]; then flags+=(-DLEGACY_TOOL_PAGE); fi
if [[ ! -f "$1/history-window" ]]; then flags+=(-DLEGACY_HISTORY_WINDOW); fi
if [[ ! -f "$1/active-page" ]]; then flags+=(-DLEGACY_ACTIVE_PAGE); fi
if [[ ! -f "$1/pipeline" ]]; then flags+=(-DLEGACY_FRAME -DLEGACY_TOOLS); fi
if [[ ! -f "$1/stream" ]]; then flags+=(-DLEGACY_STREAM); fi
if [[ ! -f "$1/reply-batches" ]]; then flags+=(-DLEGACY_REPLY_BATCH); fi
if [[ ! -f "$1/tool-replies" ]]; then flags+=(-DLEGACY_TOOL_REPLY); fi
if [[ ! -f "$1/reply-revisions" ]]; then flags+=(-DLEGACY_REPLY_REVISIONS); fi
if [[ ! -f "$1/earlier-output" ]]; then flags+=(-DLEGACY_EARLIER_OUTPUT); fi
if [[ ! -f "$1/live-insert" ]]; then flags+=(-DLEGACY_LIVE_INSERT); fi
if [[ ! -f "$1/prompt-receipt" ]]; then flags+=(-DLEGACY_PROMPT); fi
# Already-running hosts may predate byte-exact source matching.
if [[ ! -f "$1/source-text" ]]; then flags+=(Sources/Streaming.swift); fi
if [[ -f "$1/stream" && ! -f "$1/fence-boundary" ]]; then flags+=(-DLEGACY_FENCE_BOUNDARY); fi
if [[ ! -f "$1/activity" ]]; then flags+=(-DLEGACY_ACTIVITY Sources/Activity.swift); fi
if [[ -f "$1/activity" && ! -f "$1/external-tools" ]]; then flags+=(-DLEGACY_EXTERNAL_TOOLS); fi
if [[ -f "$1/activity" && ! -f "$1/web-search" ]]; then flags+=(-DLEGACY_WEB_SEARCH); fi
if [[ ! -f "$1/turn-diff" ]]; then flags+=(-DLEGACY_TURN_DIFF); fi
if [[ ! -f "$1/turn-plan" ]]; then flags+=(-DLEGACY_TURN_PLAN); fi
if [[ ! -f "$1/history-restore" ]]; then flags+=(-DLEGACY_HISTORY_RESTORE); fi
if [[ ! -f "$1/suggestions" ]]; then flags+=(-DLEGACY_SUGGESTIONS); fi
if [[ ! -f "$1/question-progress" ]]; then flags+=(-DLEGACY_QUESTION_PROGRESS); fi
if [[ ! -f "$1/questions" ]]; then flags+=(-DLEGACY_QUESTIONS); fi
if [[ -f "$1/activity" && ! -f "$1/collaboration" ]]; then flags+=(-DLEGACY_COLLABORATION); fi
if [[ -f "$1/activity" && ! -f "$1/review" ]]; then flags+=(-DLEGACY_REVIEW); fi
if [[ ! -f "$1/runtime" ]]; then flags+=(-DLEGACY_RUNTIME); fi
if [[ ! -f "$1/account-month" ]]; then flags+=(-DLEGACY_MONTH); fi
if [[ ! -f "$1/usage" ]]; then flags+=(-DLEGACY_USAGE); fi
if [[ ! -f "$1/paged" ]]; then flags+=(-DLEGACY_CORE); fi
# Reuse the settings window of hosts that predate the context compaction setting.
if [[ ! -f "$1/context-compaction" && -f "$1/account-month" ]]; then
  if [[ ! -f "$1/shared-codex" ]]; then flags+=(-DLEGACY_SHARED_CODEX); fi
  flags+=(-DLEGACY_SETTINGS Sources/{Settings,DisplaySampling,Updates}.swift)
fi
swift Dev/Version.swift "$1/Revision$2.swift"
swiftc -swift-version 6 "${flags[@]}" -emit-library -module-name "UI$2" -I "$1" -L "$1" -lTandemCore "$PWD/Sources/Panels.swift" "${UI_SOURCES[@]}" Dev/Factory.swift "$1/Revision$2.swift" -o "$1/UI$2.dylib"
