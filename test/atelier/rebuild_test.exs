defmodule Atelier.Sagents.RebuildTest do
  @moduledoc """
  A captured request, back in the framework's own shapes.

  This is the fidelity guarantee replay rests on: an unedited capture has to
  rebuild into the request that was sent, or no comparison built on a replay
  means anything. It is here rather than with the control plane because what it
  rebuilds *into* is this framework's, and a trace is neutral JSON.
  """

  use ExUnit.Case, async: true

  test "messages and tools come back, with functions nothing can reach" do
    request = %{
      "provider" => "grok",
      "model" => "grok-3",
      "messages" => [%{"role" => "user", "content" => "hi"}],
      "tools" => [
        %{"name" => "run_opentofu", "description" => "applies", "parameters_schema" => %{}}
      ]
    }

    {messages, tools} = Atelier.Test.rebuild_request(request)

    assert [%LangChain.Message{role: :user}] = messages
    assert [%LangChain.Function{name: "run_opentofu"} = tool] = tools

    # A stub, so a replay cannot execute anything even by accident.
    assert is_function(tool.function, 2)
    assert {:ok, ""} = tool.function.(%{}, %{})
  end
end
