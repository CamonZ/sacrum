[
  # Ecto.Multi opaque MapSet false positives (known dialyzer/Ecto issue)
  {"lib/sacrum/orchestrator/task_orchestrator.ex", :call_without_opaque},
  {"lib/sacrum/repo/task_workflows.ex", :call_without_opaque},
  {"lib/sacrum/orchestrator/routing/inter_workflow.ex", :call_without_opaque},
  {"lib/sacrum/orchestrator/retry.ex", :call_without_opaque},
  {"lib/sacrum/orchestrator/execution_dispatcher.ex", :call_without_opaque},
  {"lib/sacrum/repo/projects.ex", :call_without_opaque},
  {"lib/sacrum/repo/session_logs.ex", :call_without_opaque},
  {"lib/sacrum/repo/daemons.ex", :call_without_opaque},
  {"lib/sacrum/repo/workflow_bundles.ex", :call_without_opaque},
  # MapSet opaque type passed through recursive calls
  {"lib/sacrum/repo/task_dependencies.ex", :call_without_opaque},
  {"lib/sacrum/repo/task_dependencies.ex", :call_with_opaque},
  # Phoenix.LiveView.JS opaque type piped through show/hide into JS.set_attribute
  {"lib/sacrum_web/components/layouts.ex", :call_with_opaque}
]
