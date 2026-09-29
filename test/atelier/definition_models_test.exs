defmodule Atelier.DefinitionModelsTest do
  @moduledoc """
  The definition decides the model: its spec, its fallbacks, its stream and
  temperature — and a caller that wants a model with no agent gets one from
  the same table.
  """

  use ExUnit.Case, async: false

  alias Atelier.Definition
  alias Atelier.Runtime.Sagents

  setup do
    System.put_env("ATELIER_TEST_GROK_KEY", "k")
    System.put_env("ATELIER_TEST_ANTHROPIC_KEY", "k")

    on_exit(fn ->
      System.delete_env("ATELIER_TEST_GROK_KEY")
      System.delete_env("ATELIER_TEST_ANTHROPIC_KEY")
    end)

    :ok
  end

  defp definition(overrides \\ %{}) do
    Definition.new!(
      Map.merge(
        %{
          agent_key: "models",
          model: %{"provider" => "grok", "model" => "grok-3", "stream" => true},
          fallback_models: [
            %{"provider" => "anthropic", "model" => "claude-sonnet-4-6"},
            %{"provider" => "nowhere", "model" => "x"}
          ]
        },
        overrides
      )
    )
  end

  test "an agent carries the definition's fallbacks, skipping one this node cannot build" do
    {:ok, agent} = Sagents.build(definition(), agent_id: "m-1", replace_default_middleware: true)

    assert [%LangChain.ChatModels.ChatAnthropic{model: "claude-sonnet-4-6"}] =
             agent.fallback_models
  end

  test "a caller's fallbacks win over the definition's" do
    {:ok, mine} = Sagents.chat_model(%{"provider" => "grok", "model" => "grok-4.3"})

    {:ok, agent} =
      Sagents.build(definition(),
        agent_id: "m-2",
        fallback_models: [mine],
        replace_default_middleware: true
      )

    assert [%{model: "grok-4.3"}] = agent.fallback_models
  end

  test "stream and temperature come from the spec, and model_opts still win" do
    {:ok, agent} = Sagents.build(definition(), agent_id: "m-3", replace_default_middleware: true)
    assert agent.model.stream == true

    {:ok, agent} =
      Sagents.build(definition(),
        agent_id: "m-4",
        model_opts: [stream: false, temperature: 0.1],
        replace_default_middleware: true
      )

    assert agent.model.stream == false
    assert agent.model.temperature == 0.1
  end

  test "chat_model/2 builds a model from a spec alone, with structured output when asked" do
    schema = %{"type" => "object", "properties" => %{"answer" => %{"type" => "string"}}}

    assert {:ok, model} =
             Atelier.chat_model(%{provider: "grok", model: "grok-3"},
               model_opts: [json_schema: schema, temperature: 0.0]
             )

    assert model.model == "grok-3"
    assert model.temperature == 0.0
    assert model.json_response == true

    assert {:error, {:no_provider, "nowhere"}} =
             Atelier.chat_model(%{"provider" => "nowhere", "model" => "x"})
  end
end
