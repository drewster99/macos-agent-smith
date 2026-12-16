"""Exercise the app-only selection method without initializing a live Agent Smith session."""

from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
source = (root / "AgentSmith/AgentSmith/ViewModels/AppViewModel.swift").read_text()
start = source.index("    private func autoSelectNewlyStartedTask(")
end = source.index("\n    }", start) + len("\n    }")

# Keep the production decision intact. Only the fields consumed by the view model are needed.
fixture = """
import Foundation
struct AgentTask {
    enum Status { case pending, starting, running, paused }
    let id: UUID
    let status: Status
    var coordinatorTaskID: UUID?
    var parentTaskID: UUID?
}
final class Selection {
    var selectedTaskID: UUID?
    var tasks: [AgentTask] = [] {
        didSet { autoSelectNewlyStartedTask(previous: oldValue) }
    }
""" + source[start:end] + """
}
let coordinator = UUID(), child = UUID(), other = UUID()
let running = AgentTask(id: coordinator, status: .running)
let startingChild = AgentTask(id: child, status: .starting, coordinatorTaskID: coordinator)
let runningChild = AgentTask(id: child, status: .running, coordinatorTaskID: coordinator)
let selection = Selection()
var failures = 0

// Protect the user's selection if a child starts, including when a batch skips starting.
// A search that selects before checking the coordinator also loses eligible top-level starts.
func check(_ label: String, _ previous: [AgentTask], _ selected: UUID?,
           _ next: [AgentTask], _ expected: UUID?) {
    selection.tasks = previous
    selection.selectedTaskID = selected
    selection.tasks = next
    if selection.selectedTaskID != expected {
        print("FAILED", label)
        failures += 1
    }
}
check("child starts", [running], coordinator, [running, startingChild], coordinator)
check("direct to running", [running], other, [runningChild, running], other)
check("empty selection", [], nil, [runningChild], nil)
check("resume child", [AgentTask(id: child, status: .paused, coordinatorTaskID: coordinator)],
      other, [runningChild], other)
check("manual child selection", [startingChild], child, [runningChild], child)
check("sibling starts", [runningChild], child,
      [runningChild, AgentTask(id: other, status: .starting, coordinatorTaskID: coordinator)], child)
check("mixed batch", [], nil, [startingChild, running], coordinator)
check("template run", [], other, [AgentTask(id: child, status: .starting, parentTaskID: coordinator)], child)
check("ordinary update", [running], other, [running], other)
check("top-level start", [], other, [running], coordinator)
exit(failures == 0 ? 0 : 1)
"""
with tempfile.TemporaryDirectory() as directory:
    path = Path(directory)
    swift = path / "main.swift"
    swift.write_text(fixture)
    executable = path / "selection"
    subprocess.run(["xcrun", "swiftc", "-module-cache-path", str(path / "cache"),
                    str(swift), "-o", str(executable)], check=True)
    raise SystemExit(subprocess.run([str(executable)]).returncode)
