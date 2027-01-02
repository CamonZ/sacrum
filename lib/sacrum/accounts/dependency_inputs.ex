defmodule Sacrum.Accounts.DependencyInputs do
  @moduledoc "Owner declarations of what dependencies need and what tasks published."
  alias Sacrum.Repo.DependencyInputs

  defdelegate by_task(user_id, task_ids), to: DependencyInputs
  defdelegate required_revisions(user_id, project_ids), to: DependencyInputs
  defdelegate put_input(user_id, task_id, depends_on_id, attrs), to: DependencyInputs
  defdelegate publish(user_id, task_id, revisions), to: DependencyInputs
end
