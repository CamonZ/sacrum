defmodule SacrumWeb.Graphql.TaskParentTest do
  use SacrumWeb.ConnCase, async: true

  alias Sacrum.Accounts.{Projects, Tasks}

  test "updateTask reports circular parents and rolls back the edit", %{conn: conn} do
    user = create_user()
    {:ok, project} = Projects.insert(user.id, %{name: "Task hierarchy"})
    {:ok, root} = Tasks.insert(project, %{title: "Root"})
    {:ok, child} = Tasks.insert(project, %{title: "Child", parent_id: root.id})

    result =
      conn
      |> authenticate(user)
      |> post("/graphql", %{
        "query" => """
        mutation {
          updateTask(id: "#{root.id}", parentId: "#{child.id}", title: "Changed") { id }
        }
        """
      })
      |> json_response(200)

    assert result["data"]["updateTask"] == nil
    assert [%{"message" => message}] = result["errors"]
    assert message =~ "would create a circular parent"
    assert {:ok, %{title: "Root", parent_id: nil}} = Tasks.find(user.id, root.id)
  end
end
