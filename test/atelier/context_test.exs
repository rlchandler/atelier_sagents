defmodule Atelier.Sagents.ContextTest do
  @moduledoc """
  Context variables as the *runtime* renders them, which is the path every
  production build goes through.

  The builder has always filled `{{name}}` from a fixture when running an
  experiment. The runtime once did not: it passed `definition.system_prompt`
  verbatim, so a variable that rendered correctly in an experiment reached the
  model as four literal characters and a word. These are the tests that were
  missing, and they live here because the agent this builds is this framework's.

  The builder's half is `Atelier.ContextTest`, in `atelier`.
  """

  use Atelier.Test.DataCase, async: false

  import ExUnit.CaptureLog

  alias Atelier.Definition

  defp definition(prompt, variables) do
    %Definition{
      agent_key: "test_agent",
      system_prompt: prompt,
      model: %{"provider" => "grok", "model" => "grok-3"},
      context_variables: Atelier.context_variable_list(variables)
    }
  end

  setup do
    System.put_env("ATELIER_TEST_GROK_KEY", "k")
    on_exit(fn -> System.delete_env("ATELIER_TEST_GROK_KEY") end)
    :ok
  end

  defp built_prompt(definition, context) do
    {:ok, agent} = Atelier.build_agent(definition, agent_id: "ctx-test", context: context)

    agent.base_system_prompt
  end

  test "fills what it has" do
    definition = definition("Advising {{tenant}}.", [%{name: "tenant", required: true}])

    assert built_prompt(definition, %{"tenant" => "Acme"}) == "Advising Acme."
  end

  test "renders a missing required value blank rather than raising" do
    definition = definition("Advising {{tenant}}.", [%{name: "tenant", required: true}])

    assert capture_log(fn ->
             assert built_prompt(definition, %{}) == "Advising ."
           end) =~ "no value for tenant"
  end

  test "the log names the agent, so the gap is findable without a stacktrace" do
    definition =
      definition("{{a}} {{b}}", [%{name: "a", required: true}, %{name: "b", required: true}])

    log = capture_log(fn -> built_prompt(definition, %{}) end)

    assert log =~ "test_agent"
    assert log =~ "a, b"
  end

  test "says nothing when there is nothing to say" do
    definition = definition("No variables here.", [])

    assert capture_log(fn ->
             assert built_prompt(definition, %{}) == "No variables here."
           end) == ""
  end
end
