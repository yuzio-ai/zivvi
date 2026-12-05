---
name: task-management
description: Use Zivvi's task tools when the user asks to create, plan, advance, inspect, or hand off tracked work.
---

Keep ordinary conversation lightweight. Create or advance tracked work only on clear user intent and within the scope the host grants. A small task usually fits one conversation. For a larger task, offer phases and one main conversation per phase when helpful. Reuse conversations and allow parallel phases, additional links, or none.

Read task_context to obtain the authorized target and its committed revision. Read task_get for its plan, activity, acceptance and history. During creation, choose phases only when useful and link this conversation only with a clear purpose. On handoff, read the committed plan, unresolved blockers, decisions and available references. Summarize the next step and identify the evidence for claims.

Use a separate operation ID for each intended change. Keep the target, ID, revision, arguments and reason for recovery. Report a change only after a committed receipt. If the response is lost or unknown, query task_outcome for the original target and ID. If no result is recorded and the user still intends the change, retry exactly the original request. If rate limited, wait for the reported retry interval and keep the original operation and arguments. On conflict, reread the task and reassess the intent before a new operation. If tools, authorization or a definitive result remain unavailable, say what is unconfirmed.

Record self-reported activity with task_report_execution. Use task_observe_execution for an existing local turn when its identity is known. Link history with its purpose and record decisions or blockers as needed. Pause and resume tracking when requested. Completing a phase and completing its task require separate commands. Respect required acceptance and ask the user to assess evidence or reopen work in the task dashboard when human authority is needed. Plan phases at creation. Editing or reordering an existing plan is currently unavailable through these tools or the dashboard. Describe unavailable actions accurately. External tests, files and Git revisions need their own evidence.
