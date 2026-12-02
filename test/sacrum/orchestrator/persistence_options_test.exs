defmodule Sacrum.Orchestrator.PersistenceOptionsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Sacrum.Orchestrator.PersistenceOptions

  property "only an optional artifact with one nonblank name of up to 255 characters is accepted" do
    check all(
            name <-
              one_of([
                string(:printable),
                member_of([
                  "",
                  "  ",
                  String.duplicate("é", 255),
                  String.duplicate("é", 256),
                  nil,
                  1,
                  []
                ])
              ])
          ) do
      artifact = %{"logical_name" => name}
      options = %{"artifact" => artifact}
      valid = is_binary(name) and String.trim(name) != "" and String.length(name) <= 255
      assert PersistenceOptions.validate(options) == :ok == valid

      assert PersistenceOptions.artifact_logical_name(options) ==
               if(is_binary(name), do: name, else: nil)

      for malformed <- [
            Map.put(options, "extra", 1),
            %{"artifact" => Map.put(artifact, "extra", 1)},
            %{"artifact" => %{}},
            %{"artifact" => %URI{}}
          ] do
        assert {:error, "expected only artifact.logical_name with a string value"} =
                 PersistenceOptions.validate(malformed)
      end
    end
  end

  test "empty options are optional and structs are opaque" do
    for empty <- [nil, %{}], do: assert(:ok == PersistenceOptions.validate(empty))

    for other <- [%URI{}, [], false],
        do: assert({:error, "must be a map or null"} == PersistenceOptions.validate(other))
  end
end
