# Preserve the upper transcript when a worker starts a child

Filter worker-created tasks out of the existing automatic selection search using coordinatorTaskID. Keep manual selection and top-level starts, including template runs, unchanged. Leave the lower pane and scheduling alone.

## Verification

Run the isolated Swift selection probe before and after the change. A child entering starting or running must preserve the current selection, including no selection. A top-level task in the same update must remain eligible. Check that a selected child stays selected on normal updates and that template runs still select. Check the app build and project and package tests.
