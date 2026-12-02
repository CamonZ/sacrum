defmodule Sacrum.Orchestrator.OutputValidatorTest do
  use ExUnit.Case, async: true

  use ExUnitProperties

  alias Sacrum.Orchestrator.OutputValidator

  property "raw JSON round trips and wrappers preserve Jason's decoding diagnostic" do
    scalar =
      one_of([integer(), float(), string(:printable), member_of([true, false, nil, "```json"])])

    json =
      tree(scalar, fn child ->
        one_of([
          list_of(child, max_length: 3),
          map_of(string(:alphanumeric), child, max_length: 3)
        ])
      end)

    check all(value <- json) do
      raw = Jason.encode!(value)
      assert {:ok, ^value} = OutputValidator.decode_and_validate(raw, nil)

      for wrapped <- [
            "```json\n" <> raw <> "\n```",
            "Result: " <> raw,
            raw <> " (result)",
            "{invalid"
          ] do
        assert {:error, %Jason.DecodeError{} = error} = Jason.decode(wrapped)
        assert {:error, ^error} = OutputValidator.decode_and_validate(wrapped, nil)
      end
    end
  end

  test "decode enforces the schema and retains structured violation paths" do
    schema = %{"type" => "array", "items" => %{"type" => "integer"}}
    assert {:ok, [1]} = OutputValidator.decode_and_validate("[1]", schema)

    assert {:error, {:validation_failed, [%{path: "/0", message: message} = violation]}} =
             OutputValidator.decode_and_validate("[false]", schema)

    assert OutputValidator.format_error(violation) == "#/0: " <> message

    assert {:error, {:invalid_schema, %ExJsonSchema.Schema.InvalidSchemaError{}}} =
             OutputValidator.decode_and_validate("1", %{"type" => "unknown"})
  end

  describe "validate_output/2" do
    test "returns ok when schema is nil" do
      assert :ok = OutputValidator.validate_output(%{"any" => "data"}, nil)
    end

    test "validates output against valid JSON Schema" do
      schema = %{
        "type" => "object",
        "properties" => %{
          "name" => %{"type" => "string"},
          "age" => %{"type" => "integer"}
        },
        "required" => ["name"]
      }

      valid_output = %{"name" => "John", "age" => 30}
      assert :ok = OutputValidator.validate_output(valid_output, schema)
    end

    test "rejects output that doesn't match schema" do
      schema = %{
        "type" => "object",
        "properties" => %{
          "name" => %{"type" => "string"}
        },
        "required" => ["name"]
      }

      invalid_output = %{"age" => 30}

      assert {:error, {:validation_failed, errors}} =
               OutputValidator.validate_output(invalid_output, schema)

      assert is_list(errors)
      assert length(errors) > 0
    end

    test "rejects invalid schema type" do
      invalid_output = %{"test" => "data"}

      assert {:error, {:invalid_schema_type, _}} =
               OutputValidator.validate_output(invalid_output, "not a map")
    end

    test "validates nested objects" do
      schema = %{
        "type" => "object",
        "properties" => %{
          "user" => %{
            "type" => "object",
            "properties" => %{
              "name" => %{"type" => "string"}
            },
            "required" => ["name"]
          }
        },
        "required" => ["user"]
      }

      valid_nested = %{"user" => %{"name" => "Alice"}}
      assert :ok = OutputValidator.validate_output(valid_nested, schema)

      invalid_nested = %{"user" => %{"age" => 25}}

      assert {:error, {:validation_failed, _}} =
               OutputValidator.validate_output(invalid_nested, schema)
    end

    test "validates arrays" do
      schema = %{
        "type" => "object",
        "properties" => %{
          "items" => %{
            "type" => "array",
            "items" => %{"type" => "string"}
          }
        }
      }

      valid_array = %{"items" => ["a", "b", "c"]}
      assert :ok = OutputValidator.validate_output(valid_array, schema)

      invalid_array = %{"items" => ["a", 2, "c"]}

      assert {:error, {:validation_failed, _}} =
               OutputValidator.validate_output(invalid_array, schema)
    end
  end
end
