defmodule Atelier.Runtime.Sagents.Observability do
  @moduledoc """
  Captures everything a Sagents agent does and records it through
  `Atelier.Traces.Capture`.

  Placed **first** in every stack, so `before_model` sees pre-mutation state
  and `after_model` (which runs in reverse order) sees the final state.
  Injected by `Atelier.observability_middleware/1`, which returns `[]` when
  capture is off — so with the switch off this module is never even
  constructed — and by the runtime for every definition that names it.

  ## The `llm_interaction` event — the unit of replay

  Every LangChain callback receives the `chain` as its first argument, and
  `%LLMChain{}` carries everything a provider request is built from: the
  exact message list sent, the full tool definitions with their JSON schemas,
  and the chat model with its params. Capture is on `on_message_processed`,
  which fires for the assembled assistant message in both streaming and
  non-streaming runs; pairing the request with the response yields a
  self-contained, re-runnable request/response pair. That is what a fixture
  is made from.

  Capture never blocks the agent: every hook records and returns. A failure
  in here must never break a turn, so the hooks are defensive to the point of
  paranoia — observability that can crash the thing it observes is worse than
  none.

  ## Options

  Correlation — every declared field — plus `:agent_id`, `:kind`,
  `:agent_key`, `:agent_version_id`, and `:mode`: `:server` (an AgentServer,
  which calls `on_server_start`) or `:execute` (one-shot `Sagents.Agent.execute/3`,
  which never does, so the trace metadata comes from `before_model`).
  """

  @behaviour Sagents.Middleware

  alias Atelier.Correlation
  alias Atelier.Correlation.Ambient
  alias Atelier.Traces.Capture
  alias Atelier.Traces.Redactor
  alias Atelier.Runtime.LangChain.Serializer
  alias Sagents.State

  require Logger

  @impl true
  def init(opts) do
    opts = Keyword.merge(Ambient.get(), opts)

    correlation =
      Map.new(Correlation.names(), fn name -> {name, Keyword.get(opts, name)} end)

    {:ok,
     Map.merge(correlation, %{
       trace_id: Ecto.UUID.generate(),
       agent_id: Keyword.get(opts, :agent_id) || "unknown",
       agent_key: Keyword.get(opts, :agent_key),
       agent_version_id: Keyword.get(opts, :agent_version_id),
       kind: to_string(Keyword.get(opts, :kind, "default")),
       mode: Keyword.get(opts, :mode, :server),
       composition_run_id: Keyword.get(opts, :composition_run_id),
       node_run_id: Keyword.get(opts, :node_run_id),
       stream_id: Keyword.get(opts, :stream_id),
       iteration: Keyword.get(opts, :iteration),
       node_label: Keyword.get(opts, :node_label)
     })}
  end

  ## State hooks ------------------------------------------------------------

  @impl true
  def on_server_start(%State{} = state, config) do
    emit_trace_started(state, config)
    {:ok, state}
  end

  @impl true
  def before_model(%State{} = state, config) do
    # On the `:execute` path `on_server_start` never fires, so the trace
    # metadata has to come from here. The paths are disjoint and
    # `Sagents.Agent.execute/3` applies before_model exactly once per call.
    if config.mode == :execute, do: emit_trace_started(state, config)

    emit(config, "state_before", snapshot(state))
    {:ok, state}
  end

  @impl true
  def after_model(%State{} = state, config) do
    # `final?` lets the Collector mark the trace completed without the agent
    # having to tell it; the last after_model of a turn is the end of the trace.
    emit(config, "state_after", Map.put(snapshot(state), "final?", true))
    {:ok, state}
  end

  ## LangChain callbacks — the only way to see tool I/O and model requests ---

  @impl true
  def callbacks(config) do
    %{
      on_message_processed: fn chain, message ->
        if assistant?(message) do
          emit(config, "llm_message", %{
            "message" => safe(&Serializer.serialize_message/1, message)
          })

          emit(config, "llm_interaction", interaction(chain, message))
        end
      end,
      on_tool_call_identified: fn _chain, tool_call, _function ->
        emit(config, "tool_call", %{
          "name" => Map.get(tool_call, :name),
          "call_id" => Map.get(tool_call, :call_id),
          "arguments" => redact(Map.get(tool_call, :arguments))
        })
      end,
      on_tool_execution_completed: fn _chain, tool_call, tool_result ->
        emit(config, "tool_result", %{
          "name" => Map.get(tool_call, :name),
          "call_id" => Map.get(tool_call, :call_id),
          "result" => redact(truncate(Serializer.text_of(tool_result))),
          "is_error" => Map.get(tool_result, :is_error, false)
        })
      end,
      on_tool_execution_failed: fn _chain, tool_call, error ->
        emit(config, "tool_error", %{
          "name" => Map.get(tool_call, :name),
          "call_id" => Map.get(tool_call, :call_id),
          "error" => truncate(inspect(error))
        })
      end,
      on_llm_token_usage: fn _chain, usage ->
        emit(config, "token_usage", Serializer.serialize_usage(usage))
      end,
      on_llm_error: fn chain, error ->
        # A failing call knows who it was calling: a trace that records that a
        # provider refused should still be able to say which.
        emit(
          config,
          "error",
          Map.merge(model_meta(chain), %{
            "source" => "llm",
            "message" => truncate(describe_error(error))
          })
        )
      end,
      on_error: fn _chain, error ->
        emit(config, "error", %{"source" => "chain", "message" => truncate(inspect(error))})
      end
      # Streaming deltas are intentionally not captured — one event per token
      # would drown every other signal in the timeline.
    }
  end

  ## Delegated work ---------------------------------------------------------

  @doc """
  Whether this agent is a sub-agent running work delegated by another.

  `Sagents.Middleware.SubAgent` builds a delegate by inheriting the parent's
  middleware specs and re-initialising them against a state whose `agent_id`
  is the sub-agent's. So the config carries the parent's `agent_id` while the
  state carries the child's, and the mismatch is the delegation — structural,
  not inferred.

  Read-only, deliberately: capture never writes to agent state, because state
  is persisted and a trace id written there would be reloaded on a later run.
  """
  @spec delegated?(State.t(), map()) :: boolean()
  def delegated?(%State{agent_id: state_agent_id}, config) do
    is_binary(state_agent_id) and is_binary(config.agent_id) and
      state_agent_id != config.agent_id
  end

  def delegated?(_state, _config), do: false

  ## Internal ---------------------------------------------------------------

  defp assistant?(%{role: :assistant}), do: true
  defp assistant?(_message), do: false

  defp model_meta(chain) do
    case Map.get(chain, :llm) do
      nil ->
        %{}

      model ->
        %{
          "provider" => model |> Serializer.provider_of() |> to_string(),
          "model" => Map.get(model, :model)
        }
    end
  end

  # The replay-grade record: the complete request paired with its response.
  defp interaction(chain, message) do
    model = Map.get(chain, :llm)
    {system, messages} = chain |> request_messages(message) |> split_system()

    %{
      "request" =>
        %{
          "system" => redact(system),
          "messages" => redact(safe(&Serializer.serialize_messages/1, messages, [])),
          "tools" => safe(&Serializer.serialize_tools/1, Map.get(chain, :tools) || [], [])
        }
        |> Map.merge(Serializer.serialize_model(model)),
      "response" => redact(safe(&Serializer.serialize_response/1, message, %{}))
    }
  end

  # `on_message_processed` fires with the response already appended, so the
  # request is everything before it.
  defp request_messages(chain, response) do
    messages = Map.get(chain, :messages) || []
    if List.last(messages) == response, do: Enum.drop(messages, -1), else: messages
  end

  # The system message is stored separately: it is the field a draft edits.
  defp split_system(messages) do
    case messages do
      [%{role: :system} = system | rest] -> {Serializer.text_of(system), rest}
      all -> {nil, all}
    end
  end

  defp emit_trace_started(%State{} = state, config) do
    delegated? = delegated?(state, config)

    meta =
      config
      |> Map.take(Correlation.names())
      |> Map.merge(%{
        # A delegate inherits its parent's middleware, so `config.agent_id` is
        # the parent's; naming the delegate after it would make every
        # sub-agent trace masquerade as its parent.
        agent_id: if(delegated?, do: state.agent_id, else: config.agent_id || state.agent_id),
        agent_key: config.agent_key,
        agent_version_id: config.agent_version_id,
        kind: config.kind,
        delegated: delegated?,
        composition_run_id: config[:composition_run_id],
        node_run_id: config[:node_run_id],
        stream: config[:stream_id],
        iteration: config[:iteration],
        node_label: config[:node_label]
      })

    emit(config, "trace_started", %{
      "trace" => Capture.trace_meta(meta),
      "state" => snapshot(state)
    })
  end

  defp snapshot(%State{} = state) do
    %{
      "messages" => redact(safe(&Serializer.serialize_messages/1, state.messages, [])),
      "todos" => state.todos,
      "metadata" => redact(stringify(state.metadata))
    }
  end

  defp emit(config, type, payload), do: Capture.emit(config.trace_id, type, payload)

  defp redact(term), do: Redactor.redact(term)

  # Timeline events are length-capped; `llm_interaction.request` never is,
  # because a truncated request is not replayable.
  @max_text 20_000
  defp truncate(text) when is_binary(text) and byte_size(text) > @max_text,
    do: binary_part(text, 0, @max_text) <> "… (truncated)"

  defp truncate(text), do: text

  defp safe(fun, arg, fallback \\ nil) do
    fun.(arg)
  rescue
    error ->
      Logger.warning("[atelier] trace serialization failed: #{Exception.message(error)}")
      fallback
  end

  @doc false
  # Public for its tests. What a failed model call says, for its trace: the
  # error's message, and what the provider answered. `original` is a decoded
  # body (a plain map) when the provider answered, or an exception struct,
  # such as `Req.TransportError`, when it never did; a struct has no Access.
  def describe_error(reason) when is_binary(reason), do: reason

  def describe_error(%{message: message} = error) when is_binary(message) do
    case Map.get(error, :original) do
      detail when is_binary(detail) ->
        message <> " — " <> detail

      %{__exception__: true} = exception ->
        message <> " — " <> Exception.message(exception)

      %{__struct__: _} = struct ->
        message <> " — " <> inspect(struct)

      %{} = original ->
        message <> " — " <> inspect(original["error"] || original["message"] || original)

      _ ->
        message
    end
  end

  def describe_error(reason), do: inspect(reason)

  defp stringify(map) when is_map(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)
  defp stringify(other), do: other
end
