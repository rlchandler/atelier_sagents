defmodule Atelier.MiddlewarePlaceholdersTest do
  @moduledoc """
  A middleware option may be a context variable, filled at build time the way
  the prompt is, and a placeholder the definition does not declare blocks the
  publish rather than reaching the middleware unfilled.
  """

  use Atelier.Test.DataCase, async: false

  import Atelier.Test

  alias Atelier.Definition
  alias Atelier.Runtime.Sagents
  alias Atelier.Test.Seed

  setup do
    Seed.seed()
    System.put_env("ATELIER_TEST_GROK_KEY", "k")
    on_exit(fn -> System.delete_env("ATELIER_TEST_GROK_KEY") end)
    :ok
  end

  defp definition(config) do
    Definition.new!(%{
      agent_key: "placeholders",
      model: %{"provider" => "grok", "model" => "grok-3"},
      context_variables: [%{name: "agent_id", required: true}, %{name: "field", required: true}],
      middleware: [%{"name" => "OnboardingStructured", "config" => config}]
    })
  end

  defp entry(agent),
    do: Enum.find(agent.middleware, &(&1.module == Atelier.Test.Middleware.OnboardingStructured))

  test "a {{name}} option is filled from the build context" do
    definition = definition(%{"conversation_id" => "{{agent_id}}", "field" => "{{field}}"})

    {:ok, agent} =
      Sagents.build(definition,
        agent_id: "conv-9",
        context: %{"agent_id" => "conv-9", "field" => "geography"},
        replace_default_middleware: true
      )

    assert entry(agent).config == %{conversation_id: "conv-9", field: "geography"}
  end

  test "a plain option is left alone, and a missing value renders empty as the prompt does" do
    definition = definition(%{"conversation_id" => "fixed", "field" => "{{field}}"})

    {:ok, agent} =
      Sagents.build(definition, agent_id: "c", context: %{}, replace_default_middleware: true)

    assert entry(agent).config == %{conversation_id: "fixed", field: ""}
  end

  test "an undeclared placeholder is found, and blocks publishing" do
    assert Atelier.undeclared_middleware_variables(definition(%{"field" => "{{tenant}}"})) == [
             "tenant"
           ]

    assert Atelier.undeclared_middleware_variables(definition(%{"field" => "{{field}}"})) == []

    key = Seed.onboarding_key("idle")

    {_agent, request} =
      propose(key, author(), fn d ->
        %{
          d
          | middleware: [
              %{"name" => "OnboardingStructured", "config" => %{"field" => "{{tenant}}"}}
            ]
        }
      end)

    {:ok, request} = Atelier.approve(request, reviewer())
    assert {:undeclared_middleware_variables, ["tenant"]} in Atelier.blockers(request, reviewer())
  end
end
