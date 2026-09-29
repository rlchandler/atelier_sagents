defmodule Atelier.MiddlewareModelTest do
  @moduledoc """
  Middleware a definition names that needs the agent's model gets it from
  the runtime, under either name the framework's middleware read.
  """

  use ExUnit.Case, async: false

  alias Atelier.Definition
  alias Atelier.Runtime.Sagents, as: Runtime

  setup do
    System.put_env("ATELIER_TEST_GROK_KEY", "k")
    on_exit(fn -> System.delete_env("ATELIER_TEST_GROK_KEY") end)
    :ok
  end

  test "ConversationTitle and Summarization run from the definition alone" do
    definition =
      Definition.new!(%{
        agent_key: "titled",
        model: %{"provider" => "grok", "model" => "grok-3"},
        middleware: [%{"name" => "ConversationTitle"}, %{"name" => "Summarization"}]
      })

    {:ok, agent} = Runtime.build(definition, agent_id: "t-1", replace_default_middleware: true)

    title = Enum.find(agent.middleware, &(&1.module == Sagents.Middleware.ConversationTitle))
    summary = Enum.find(agent.middleware, &(&1.module == Sagents.Middleware.Summarization))

    assert title.config.chat_model.model == "grok-3"
    assert summary.config.model.model == "grok-3"
  end
end
