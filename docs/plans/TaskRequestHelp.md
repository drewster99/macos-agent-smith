# Per-task help requests

Use the existing Tools editor and persisted task overrides. Approve request_help by default through worker policy so Off wins on each refresh. Keep global controls unchanged. Tell Brown how to handle blockers when the tool is absent. Recheck the override when parking to cover calls already in flight. Preserve pending requests.

## Validation

- Exercise empty and full scoping verdicts with Auto, Off and On. Verify other lifecycle tools retain their behavior.
- Disable help on one running task. Verify a stale call cannot park it, a second task can request help, and clearing the override restores the first task. Verify disabling after a request preserves the question.
- Build AgentSmith, run project and package tests, and check the task detail editor for running and pending tasks.
