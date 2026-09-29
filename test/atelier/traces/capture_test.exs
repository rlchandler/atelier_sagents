defmodule Atelier.CaptureTest do
  @moduledoc """
  The capture path, exercised directly: the middleware
  hooks and the LangChain callbacks, without a real agent run or a provider.

  The contract that matters is that a captured `llm_interaction` round-trips
  back into a runnable request — everything downstream depends on it.
  """

  use Atelier.Test.DataCase, async: false
  use Atelier.Test.ObservabilityCase

  alias Atelier.Correlation.Ambient
  alias Atelier.Runtime.Sagents.Observability, as: Middleware
  alias LangChain.Chains.LLMChain
  alias LangChain.ChatModels.ChatOpenAI
  alias LangChain.Function
  alias LangChain.Message
  alias Sagents.State

  setup do
    {:ok, config} =
      Middleware.init(
        agent_id: "agent-1",
        agent_key: "conversation",
        kind: "onboarding:app_name",
        conversation_id: Ecto.UUID.generate()
      )

    on_exit(&Ambient.clear/0)
    %{config: config}
  end

  defp flush_and_read(trace_id) do
    :ok = Atelier.Test.flush_traces()
    Atelier.trace_events(trace_id)
  end

  defp chain do
    model =
      ChatOpenAI.new!(%{
        model: "grok-4.3",
        api_key: "super-secret-key",
        temperature: 0.3,
        endpoint: "https://api.x.ai/v1/chat/completions"
      })

    tools = [
      Function.new!(%{
        name: "search_projects",
        description: "Search the user's projects",
        parameters_schema: %{"type" => "object", "properties" => %{}},
        function: fn _args, _ctx -> {:ok, "never called"} end
      })
    ]

    %LLMChain{
      llm: model,
      tools: tools,
      messages: [
        Message.new_system!("You are Fabri."),
        Message.new_user!("my app is called Check Check")
      ]
    }
  end

  describe "a chain step's trace" do
    test "records the chain run and step it came from" do
      composition_run_id = Ecto.UUID.generate()
      node_run_id = Ecto.UUID.generate()

      {:ok, config} =
        Middleware.init(
          agent_id: "agent-1",
          agent_key: "infra_build:terraform-generator",
          kind: "infra_build:Terraform Generator",
          composition_run_id: composition_run_id,
          node_run_id: node_run_id,
          iteration: 2,
          node_label: "Terraform Generator"
        )

      state = State.new!(%{agent_id: "agent-1", messages: [Message.new_user!("hi")]})
      {:ok, _} = Middleware.on_server_start(state, config)
      :ok = Atelier.Test.flush_traces()

      [trace] = Atelier.composition_run_traces(composition_run_id)
      assert trace.id == config.trace_id
      assert trace.node_run_id == node_run_id
      assert trace.iteration == 2
      assert trace.node_label == "Terraform Generator"
    end
  end

  describe "state hooks" do
    test "on_server_start records the trace metadata, agent key included", %{config: config} do
      state = State.new!(%{agent_id: "agent-1", messages: [Message.new_user!("hi")]})

      assert {:ok, _started} = Middleware.on_server_start(state, config)

      assert [event] = flush_and_read(config.trace_id)
      assert event.type == "trace_started"
      assert event.payload["trace"]["kind"] == "onboarding:app_name"
      assert event.payload["trace"]["agent_id"] == "agent-1"
      assert event.payload["trace"]["agent_key"] == "conversation"
      assert Atelier.trace(config.trace_id).agent_key == "conversation"
    end

    test "on the server path the model hooks don't re-emit trace_started", %{config: config} do
      state = State.new!(%{agent_id: "agent-1", messages: [Message.new_user!("hi")]})

      {:ok, _} = Middleware.on_server_start(state, config)
      {:ok, _} = Middleware.before_model(state, config)
      {:ok, _} = Middleware.after_model(state, config)

      assert Enum.map(flush_and_read(config.trace_id), & &1.type) == [
               "trace_started",
               "state_before",
               "state_after"
             ]
    end

    test "the agent's state is never modified", %{config: config} do
      state =
        State.new!(%{
          agent_id: "agent-1",
          messages: [Message.new_user!("hi")],
          metadata: %{"real_key" => "kept"}
        })

      assert {:ok, ^state} = Middleware.on_server_start(state, config)
      assert {:ok, ^state} = Middleware.before_model(state, config)
      assert {:ok, ^state} = Middleware.after_model(state, config)

      snapshot = config.trace_id |> flush_and_read() |> Enum.find(&(&1.type == "state_before"))
      assert snapshot.payload["metadata"] == %{"real_key" => "kept"}
    end

    test "before_model opens the trace in :execute mode, where on_server_start never fires" do
      {:ok, config} =
        Middleware.init(
          agent_id: "step-agent",
          kind: "infra_build:Cost Estimator",
          mode: :execute
        )

      state = State.new!(%{agent_id: "step-agent", messages: [Message.new_user!("hi")]})
      assert {:ok, ^state} = Middleware.before_model(state, config)

      events = flush_and_read(config.trace_id)
      assert Enum.map(events, & &1.type) == ["trace_started", "state_before"]
      assert hd(events).payload["trace"]["kind"] == "infra_build:Cost Estimator"
    end

    test "a second trace_started for the same trace is dropped by the collector", %{
      config: config
    } do
      state = State.new!(%{agent_id: "agent-1", messages: [Message.new_user!("hi")]})

      {:ok, _} = Middleware.on_server_start(state, config)
      {:ok, _} = Middleware.on_server_start(state, config)

      assert config.trace_id |> flush_and_read() |> Enum.map(& &1.type) == ["trace_started"]
    end
  end

  describe "the Oban job link" do
    test "a trace records the job it ran inside, from ambient context, all the way to the row" do
      # Set the way the Oban bridge sets it — the worker itself never knows.
      :ok = Ambient.put(oban_job_id: 4242)

      {:ok, config} = Middleware.init(agent_id: "step-agent", kind: "infra_build:Run Plan")
      state = State.new!(%{agent_id: "step-agent", messages: [Message.new_user!("hi")]})
      {:ok, _} = Middleware.on_server_start(state, config)

      started = config.trace_id |> flush_and_read() |> hd()
      assert started.payload["trace"]["oban_job_id"] == 4242
      assert Atelier.trace(config.trace_id).oban_job_id == 4242
    end

    test "a trace outside any job records no job, rather than the last one seen" do
      {:ok, config} = Middleware.init(agent_id: "agent-1", kind: "onboarding:app_name")
      state = State.new!(%{agent_id: "agent-1", messages: [Message.new_user!("hi")]})
      {:ok, _} = Middleware.on_server_start(state, config)

      _ = flush_and_read(config.trace_id)
      assert Atelier.trace(config.trace_id).oban_job_id == nil
    end
  end

  describe "llm_interaction capture" do
    setup %{config: config} do
      callbacks = Middleware.callbacks(config)
      response = Message.new_assistant!(%{content: "Nice to meet you!"})
      chain = %{chain() | messages: chain().messages ++ [response]}
      callbacks.on_message_processed.(chain, response)

      events = flush_and_read(config.trace_id)
      %{events: events, interaction: Enum.find(events, &(&1.type == "llm_interaction"))}
    end

    test "captures the complete request from the chain", %{interaction: interaction} do
      request = interaction.payload["request"]

      assert request["provider"] == "grok"
      assert request["model"] == "grok-4.3"
      assert request["params"]["temperature"] == 0.3
      assert request["system"] == "You are Fabri."
      assert [%{"role" => "user"}] = request["messages"]

      assert [%{"name" => "search_projects", "description" => "Search the user's projects"}] =
               request["tools"]
    end

    test "captures the response alongside it", %{interaction: interaction} do
      assert interaction.payload["response"]["content"] == "Nice to meet you!"
    end

    test "never captures the api key", %{interaction: interaction} do
      refute interaction.payload |> inspect() |> String.contains?("super-secret-key")
    end

    test "the captured request rebuilds into a runnable request", %{interaction: interaction} do
      {messages, tools} = Atelier.Test.rebuild_request(interaction.payload["request"])
      assert [%Message{role: :system}, %Message{role: :user}] = messages
      assert [%Function{name: "search_projects"}] = tools
    end

    test "also emits a lightweight llm_message for the timeline", %{events: events} do
      assert Enum.any?(events, &(&1.type == "llm_message"))
    end
  end

  describe "message filtering" do
    test "on_message_processed ignores non-assistant messages", %{config: config} do
      callbacks = Middleware.callbacks(config)
      callbacks.on_message_processed.(chain(), Message.new_user!("not from the model"))

      refute Enum.any?(
               flush_and_read(config.trace_id),
               &(&1.type in ["llm_interaction", "llm_message"])
             )
    end
  end

  describe "tool capture" do
    test "records tool calls with their arguments, and results", %{config: config} do
      callbacks = Middleware.callbacks(config)

      tool_call = %LangChain.Message.ToolCall{
        call_id: "call_1",
        name: "search_projects",
        arguments: %{"query" => "check check"}
      }

      tool_result = %LangChain.Message.ToolResult{
        tool_call_id: "call_1",
        name: "search_projects",
        content: "found 3 projects"
      }

      callbacks.on_tool_call_identified.(chain(), tool_call, nil)
      callbacks.on_tool_execution_completed.(chain(), tool_call, tool_result)

      events = flush_and_read(config.trace_id)
      assert call = Enum.find(events, &(&1.type == "tool_call"))
      assert call.payload["arguments"] == %{"query" => "check check"}
      assert result = Enum.find(events, &(&1.type == "tool_result"))
      assert result.payload["result"] == "found 3 projects"
    end

    test "records chain errors", %{config: config} do
      callbacks = Middleware.callbacks(config)
      callbacks.on_error.(chain(), "something broke")

      assert [event] = flush_and_read(config.trace_id)
      assert event.type == "error"
      assert event.payload["message"] =~ "something broke"
    end
  end

  describe "redaction" do
    test "a redacted request still rebuilds — marking, not truncating" do
      enable_observability([:redact, :capture])

      {:ok, config} = Middleware.init(agent_id: "a", kind: "default")
      callbacks = Middleware.callbacks(config)
      callbacks.on_message_processed.(chain(), Message.new_assistant!(%{content: "ok"}))

      interaction =
        config.trace_id |> flush_and_read() |> Enum.find(&(&1.type == "llm_interaction"))

      {messages, _tools} = Atelier.Test.rebuild_request(interaction.payload["request"])
      assert length(messages) == 2
    end
  end
end
