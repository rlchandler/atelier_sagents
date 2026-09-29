defmodule Atelier.Sagents.ChatModelTest do
  @moduledoc """
  A definition becomes a model, from the provider table alone.

  What a provider *means* — which module, which endpoint, which key — is this
  framework's, so this is the adapter's test. The control plane holds the
  provider table and never builds one.
  """

  use Atelier.Test.DataCase, async: false

  alias Atelier.Test.Seed

  setup do
    Seed.seed()
    System.put_env("ATELIER_TEST_GROK_KEY", "k")
    on_exit(fn -> System.delete_env("ATELIER_TEST_GROK_KEY") end)
    :ok
  end

  test "the library builds one from the provider table, asking this app nothing" do
    # The job the deleted `AtelierAdapters.LLM` used to do. The definition
    # says grok; `config :atelier, providers:` says that means ChatOpenAI at
    # x.ai; no application code is involved.
    {:ok, model} =
      Atelier.Runtime.Sagents.chat_model_for(
        Atelier.published_definition("infra_build:run-plan"),
        []
      )

    assert model.__struct__ == LangChain.ChatModels.ChatOpenAI
    assert model.model == "grok-4.3"
    assert model.endpoint == "https://api.x.ai/v1/chat/completions"
  end

  test "an output schema on the definition becomes structured output" do
    # This used to need the caller to pass `json_schema` through model_opts,
    # so a step that worked in the builder could come back as prose in
    # production. The definition already said it; now the model does too.
    definition = Atelier.published_definition("onboarding:user_base_analysis")
    assert definition.output_schema["name"] == "onboarding_step"

    {:ok, model} = Atelier.Runtime.Sagents.chat_model_for(definition, [])

    assert model.json_response
    assert model.json_schema == definition.output_schema
  end

  test "a provider this node has no entry for is an error, not a crash" do
    definition = Atelier.published_definition(Seed.conversation_key())
    unreachable = %{definition | model: %{"provider" => "cohere", "model" => "command"}}

    assert {:error, {:no_provider, "cohere"}} =
             Atelier.Runtime.Sagents.chat_model_for(unreachable, [])
  end
end
