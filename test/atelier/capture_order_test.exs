defmodule Atelier.CaptureOrderTest do
  @moduledoc "The capture middleware runs first, wherever the caller put it."

  use ExUnit.Case, async: false

  alias Atelier.Definition
  alias Atelier.Runtime.Sagents, as: Runtime

  setup do
    System.put_env("ATELIER_TEST_GROK_KEY", "k")
    on_exit(fn -> System.delete_env("ATELIER_TEST_GROK_KEY") end)
    Atelier.set_observability(:capture, true)
    on_exit(&Atelier.reset_observability/0)
    :ok
  end

  test "a host's own capture entry, handed over as extra middleware, moves to the front" do
    definition =
      Definition.new!(%{
        agent_key: "ordered",
        model: %{"provider" => "grok", "model" => "grok-3"},
        middleware: [%{"name" => "Summarization"}]
      })

    {:ok, agent} =
      Runtime.build(definition,
        agent_id: "o-1",
        extra_middleware: Atelier.observability_middleware(kind: "ordered"),
        replace_default_middleware: true
      )

    assert [Atelier.Runtime.Sagents.Observability, Elixir.Sagents.Middleware.Summarization] =
             Enum.map(agent.middleware, & &1.module)
  end
end
