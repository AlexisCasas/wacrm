# FLOW-03 — Editing a flow breaks customers waiting inside a subflow (open, not fixed)

A run inside a called flow pins the graph of every flow in the stack. If one of them is edited while the customer is waiting, the next reply ends the run with `subflow_stack_invalid` and the customer gets nothing.

Seen during the FLOW-01 audit; it did not cause FLOW-01. Real flow versioning would address this and the FLOW-01 `flow_version_changed` limit together.
