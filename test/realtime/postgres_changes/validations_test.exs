defmodule Realtime.PostgresChanges.ValidationsTest do
  use ExUnit.Case, async: true

  alias Realtime.PostgresChanges.Validations

  test "the same question under the same scope is asked once" do
    scope = make_ref()
    test = self()
    ask = fn -> send(test, :asked) && {:ok, :valid} end

    assert {:ok, :valid} = Validations.fetch(scope, :key, ask)
    assert {:ok, :valid} = Validations.fetch(scope, :key, ask)

    assert_received :asked
    refute_received :asked
  end

  test "another scope or another key asks again" do
    scope = make_ref()
    test = self()
    ask = fn -> send(test, :asked) && {:ok, :valid} end

    Validations.fetch(scope, :key, ask)
    Validations.fetch(scope, :other, ask)
    Validations.fetch(make_ref(), :key, ask)

    assert_received :asked
    assert_received :asked
    assert_received :asked
  end

  test "errors are not kept" do
    scope = make_ref()
    test = self()

    assert {:error, :timeout} = Validations.fetch(scope, :key, fn -> {:error, :timeout} end)
    assert {:ok, :valid} = Validations.fetch(scope, :key, fn -> send(test, :asked) && {:ok, :valid} end)
    assert_received :asked
  end
end
