defmodule Atelier.Runtime.Sagents do
  @moduledoc """
  Builds and runs a `Sagents.Agent` from a definition.

  This is the module that means a consumer implements nothing. Assembling an
  agent — model, tools, middleware, callbacks, the bounds — is fiddly and easy
  to get subtly wrong, and getting it wrong is invisible until a trace comes
  back empty or a tool never fires. Doing it once, here, is the point of the
  library.

  ## Its own package

  This adapter is `atelier_sagents`, and Sagents and LangChain are its
  dependencies rather than the control plane's. A host that runs another
  framework depends on that adapter instead; one that runs none depends on
  neither, and gets a builder that browses, versions and reviews definitions
  without running them.

  ## No AgentServer, no persistence

  `Sagents.Agent.execute/3` directly. No process registry, no supervision tree,
  nothing to leak between experiments — and, more importantly, **no
  `AgentPersistence`**, so an experiment cannot write into the conversation it
  is experimenting on.

  ## Callbacks are not optional

  The direct-execute path does not wire middleware callbacks into the chain, so
  without `Middleware.collect_callbacks/1` the observability middleware never
  sees a model request and the trace comes back with no interactions. It looks
  like nothing happened. This is the single easiest thing to omit here.
  """

  @behaviour Atelier.Runtime

  require Logger

  alias Atelier.Config
  alias Atelier.Definition
  alias Atelier.Providers
  alias Atelier.Request
  alias Atelier.Tools
  alias Atelier.Tools.Modules
  alias LangChain.Function
  alias LangChain.Message
  alias Sagents.Agent
  alias Sagents.Middleware
  alias Sagents.State

  # Fifty is Sagents' default and it is a production ceiling, not an experiment
  # one. Somebody tuning a prompt should find out in seconds that it loops.
  @default_max_turns 8

  @impl Atelier.Runtime
  def capabilities, do: %{modes: Atelier.Runtime.modes(), interrupts: true}

  @impl Atelier.Runtime
  def run(%Definition{} = definition, input, opts \\ []) do
    case Keyword.get(opts, :mode, :replay) do
      :replay -> replay(definition, input, opts)
      mode -> execute(definition, input, mode, opts)
    end
  end

  ## Replay -----------------------------------------------------------------

  # One request, one response, no agent, no chain.
  #
  # `ChatModel.call/3` and never `LLMChain.run/2` — that is the whole safety
  # property of this mode. A chain runner executes the tool functions; a direct
  # call returns a `%ToolCall{}` to look at. The tools handed over here carry
  # stub functions that are never reached, because a request that could carry
  # executable code would make the guarantee depend on nobody making a mistake.
  defp replay(definition, input, opts) do
    started = System.monotonic_time(:millisecond)

    with {:ok, request} <- Request.build(definition, input, opts),
         {:ok, model} <- definition_model(definition, opts) do
      messages = replay_messages(request)
      tools = replay_tools(request)

      case call(model, messages, tools) do
        {:ok, response} ->
          {:ok, one_turn(request, response, System.monotonic_time(:millisecond) - started)}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc false
  # The messages and tool definitions a captured request rebuilds into — what
  # a replay sends, minus the model. For a host's fidelity test: an unedited
  # capture has to rebuild into the request that was sent, or no comparison
  # built on a replay means anything.
  @impl Atelier.Runtime
  def rebuild_request(request) when is_map(request),
    do: {replay_messages(request), replay_tools(request)}

  @doc false
  # Where capture hooks into a Sagents turn: first in the stack, so it sees
  # state before anything mutates it. `Atelier.Observability` asks for this
  # rather than naming the module, which is what keeps the control plane free
  # of this package.
  @impl Atelier.Runtime
  def capture_middleware(opts), do: {Atelier.Runtime.Sagents.Observability, opts}

  defp call(model, messages, tools) do
    module = model.__struct__
    module.call(model, messages, tools)
  rescue
    error -> {:error, Exception.message(error)}
  catch
    :exit, reason -> {:error, "provider call exited: #{inspect(reason)}"}
  end

  defp replay_messages(request) do
    system =
      for text <- [request["system"]],
          is_binary(text) and text != "",
          do: Message.new_system!(text)

    system ++ messages_from(request["messages"] || [])
  end

  # Schemas with unreachable bodies: the model is told what it could call, and
  # nothing here can call it.
  defp replay_tools(request) do
    Enum.map(request["tools"] || [], fn tool ->
      Function.new!(%{
        name: tool["name"],
        description: tool["description"],
        parameters_schema: tool["parameters_schema"] || tool["input_schema"],
        function: fn _args, _context -> {:ok, ""} end
      })
    end)
  end

  # A replay is an execution with one interaction, so nothing downstream has to
  # ask which shape it is looking at.
  defp one_turn(request, response, latency) do
    message = extract_message(response)
    usage = usage_of(message)

    %{
      mode: :replay,
      interactions: [
        %{
          "request" => request,
          "response" => %{"content" => content_of(message)},
          "tool_calls" => Enum.map(tool_calls_of(message), &tool_call/1),
          "tool_results" => [],
          "token_usage" => usage,
          "latency_ms" => latency
        }
      ],
      final_message: %{"content" => content_of(message)},
      token_usage: usage,
      latency_ms: latency
    }
  end

  # A provider may answer with a message or a list of them.
  defp extract_message([message | _]), do: message
  defp extract_message(message), do: message

  defp tool_calls_of(%{tool_calls: calls}) when is_list(calls), do: calls
  defp tool_calls_of(_message), do: []

  defp usage_of(%{metadata: %{usage: usage}}) when is_map(usage),
    do: Map.take(usage, [:input, :output]) |> Map.new(fn {k, v} -> {to_string(k), v} end)

  defp usage_of(_message), do: %{}

  ## Execution --------------------------------------------------------------

  defp execute(definition, input, mode, opts) do
    started = System.monotonic_time(:millisecond)

    with {:ok, agent} <- build(definition, Keyword.put(opts, :mode, mode)),
         {:ok, state} <- seed(definition, input, opts) do
      # The middleware's own callbacks, plus any the caller handed over — a
      # chain host streaming deltas, for instance.
      callbacks =
        List.wrap(Keyword.get(opts, :callbacks, [])) ++
          Middleware.collect_callbacks(agent.middleware)

      agent
      |> Agent.execute(state,
        callbacks: callbacks,
        max_runs: Keyword.get(opts, :max_turns, @default_max_turns)
      )
      |> shape(mode, agent, started, opts)
    end
  rescue
    # A framework that raises is a result about the definition, not a crash of
    # the builder around it.
    error -> {:error, Exception.message(error)}
  catch
    :exit, reason -> {:error, "agent exited: #{inspect(reason)}"}
  end

  @doc """
  Build the agent, without running it.

  Options, and the ones after the first exist because a call site knows things
  a definition cannot:

    * `:agent_id` — who this is. An experiment gets a scratch one.
    * `:chat_model` — a model the caller already built. Wins over the
      definition's spec, for a call site that resolves models through its own
      config layers and must keep doing so.
    * `:model_opts` — options for the chat model, over the definition's own:
      `temperature`, `stream`, `json_schema`. They win over the definition's
      own, which is how one fixture runs against several models;
      `json_schema` for a structured-output agent, for instance.
    * `:fallback_models` — ordered, already built.
    * `:tools` — already-built functions, replacing the definition's. For a
      call site whose tools are constructed per request from live state rather
      than named in a catalog.
    * `:system_prompt` — replaces the definition's rendered prompt. For an
      agent whose prompt the host assembles at runtime; such an agent should
      also be saying so in the UI, because the builder does not own it.
    * `:tool_context` — handed to tool implementations as their second argument.
    * `:context` — values for the prompt's declared context variables. A
      required variable with no value renders empty and is logged at
      `:error`, naming the agent and the variable; the agent still builds.
    * `:mode` — `:integration` (the default here) binds each tool to its
      implementation; `:stubbed` answers from `:tool_stubs` instead. `run/3`
      sets this itself, so only a host building an agent to run in
      production meets the default, and production runs real tools.
    * `:extra_middleware` — appended to the definition's, already in
      `{module, config}` form. For middleware configured with runtime values —
      a conversation id, a lazily-resolved correlation — which a stored
      definition cannot express.
    * `:middleware` — *replaces* the definition's list. A per-run override.
    * `:agent_mode`, `:max_turns`, `:replace_default_middleware`
  """
  @impl Atelier.Runtime
  def build(%Definition{} = definition, opts \\ []) do
    with {:ok, model} <- resolve_model(definition, opts) do
      attrs =
        %{
          agent_id: Keyword.get(opts, :agent_id, scratch_id()),
          model: model,
          base_system_prompt:
            Keyword.get(opts, :system_prompt) || system_prompt(definition, opts),
          tools: given_tools(opts) || tools(definition, opts),
          tool_context: Keyword.get(opts, :tool_context, %{}),
          middleware: middleware(definition, opts, model)
        }
        |> put_optional(
          :fallback_models,
          Keyword.get(opts, :fallback_models) || fallback_models(definition, opts)
        )
        |> put_optional(:mode, Keyword.get(opts, :agent_mode))
        |> put_optional(:max_runs, Keyword.get(opts, :max_turns))

      case Keyword.get(opts, :replace_default_middleware) do
        nil -> Agent.new(attrs)
        replace -> Agent.new(attrs, replace_default_middleware: replace)
      end
    end
  end

  defp resolve_model(definition, opts) do
    case Keyword.get(opts, :chat_model) do
      nil -> definition_model(definition, opts)
      model -> {:ok, model}
    end
  end

  ## Assembly ---------------------------------------------------------------

  # The definition says which provider and model; `config :atelier, providers:`
  # says how to reach them. Both are already here, so this builds the model
  # rather than asking the host to — the provider-to-module mapping is
  # LangChain knowledge and this is the module that has LangChain.
  #
  # A host that needs to construct one differently passes `:chat_model` in
  # opts, or configures its own `:runtime` and puts one there before
  # delegating. There is no third mechanism, because two already cover it.

  @doc """
  The middleware Sagents ships, plus this library's capture middleware.

  `Atelier.Middleware.Modules` reads this; the names are what a definition
  says. See `c:Atelier.Runtime.middleware_catalog/0`.
  """
  @impl Atelier.Runtime
  @observability {"Observability", Atelier.Runtime.Sagents.Observability,
                  "Records every model request, response and tool call as a trace. " <>
                    "Added to every agent the runtime builds, whether or not it is named here.",
                  false, []}

  # name, module, description, mutates_state, options
  @sagents [
    {"ConversationTitle", Sagents.Middleware.ConversationTitle,
     "Names the conversation from its first message. Spawns a second model call to do it, " <>
       "so it costs money beyond the turn itself.", true, []},
    {"Summarization", Sagents.Middleware.Summarization,
     "Rewrites the message history when it grows too long to send.", true, []},
    {"TodoList", Sagents.Middleware.TodoList,
     "Gives the agent a working task list, and a tool to manage it.", true, []},
    {"HumanInTheLoop", Sagents.Middleware.HumanInTheLoop,
     "Pauses before a named tool runs, so somebody can approve, edit or reject it.", false,
     [
       %{
         "name" => "interrupt_on",
         "type" => "map",
         "required" => true,
         "description" => "Which tools to pause on, and which decisions are allowed."
       }
     ]},
    {"SubAgent", Sagents.Middleware.SubAgent,
     "Gives the agent a `task` tool that runs another agent.", true, []},
    {"FileSystem", Sagents.Middleware.FileSystem,
     "A virtual filesystem, with tools to read and write it.", true, []},
    {"AskUserQuestion", Sagents.Middleware.AskUserQuestion,
     "Lets the agent ask the person a structured question mid-turn.", false, []},
    {"PatchToolCalls", Sagents.Middleware.PatchToolCalls,
     "Repairs malformed tool calls before they are executed.", false, []},
    {"DebugLog", Sagents.Middleware.DebugLog,
     "Logs each step of the agent loop, for development.", false, []}
  ]

  def middleware_catalog, do: [@observability | @sagents]

  @doc false
  # Public only so a host can assert what its provider table builds without
  # standing up an agent — every middleware a real definition names would
  # have to be satisfiable for that, which is a different test.
  def chat_model_for(definition, opts), do: definition_model(definition, opts)

  @doc """
  A chat model from a spec, and no agent.

  For a caller that wants one provider call and nothing else — a structured
  extraction, a one-off classification — and would otherwise keep a model
  constructor of its own beside the library's. `spec` is what a definition's
  `model` holds: `%{"provider" => "grok", "model" => "grok-3"}`, with
  optional `"temperature"` and `"stream"`. `:model_opts` are as for
  `build/2`: `temperature`, `stream`, `json_schema`.

      {:ok, model} = Atelier.chat_model(%{"provider" => "grok", "model" => "grok-3"},
        model_opts: [json_schema: schema, temperature: 0.0])
  """
  @impl Atelier.Runtime
  @spec chat_model(map(), keyword()) :: {:ok, struct()} | {:error, term()}
  def chat_model(spec, opts \\ []) when is_map(spec) do
    spec = Map.new(spec, fn {k, v} -> {to_string(k), v} end)
    build_model(spec, %Definition{agent_key: "chat_model"}, Keyword.get(opts, :model_opts, []))
  end

  # The definition's own fallbacks, built the way its model is. One that
  # cannot be built here — a provider this node has no key for — is left
  # out rather than failing the agent: a backup that is not available is
  # not a reason the primary cannot run.
  defp fallback_models(definition, opts) do
    model_opts = Keyword.get(opts, :model_opts, [])

    case definition.fallback_models |> List.wrap() do
      [] ->
        nil

      specs ->
        specs
        |> Enum.map(&Map.new(&1, fn {k, v} -> {to_string(k), v} end))
        |> Enum.flat_map(fn spec ->
          case build_model(spec, definition, model_opts) do
            {:ok, model} -> [model]
            {:error, _reason} -> []
          end
        end)
        |> case do
          [] -> nil
          models -> models
        end
    end
  end

  defp definition_model(definition, opts) do
    spec =
      case Keyword.get(opts, :model) do
        nil -> definition.model
        override -> override
      end

    build_model(spec || %{}, definition, Keyword.get(opts, :model_opts, []))
  end

  defp build_model(spec, definition, model_opts) do
    provider = Map.get(spec, "provider")
    model = Map.get(spec, "model")

    case {Providers.config(provider), model} do
      {nil, _} when is_binary(provider) -> {:error, {:no_provider, provider}}
      {nil, _} -> {:error, :no_provider}
      {_settings, nil} -> {:error, :no_model}
      {settings, model} -> construct(settings, model, spec, definition, model_opts)
    end
  end

  defp construct(settings, model, spec, definition, model_opts) do
    case Keyword.fetch(settings, :module) do
      {:ok, module} ->
        attrs = model_attrs(settings, model, spec, definition, model_opts)
        apply_new(module, attrs)

      :error ->
        {:error, :no_provider_module}
    end
  end

  # Everything the definition already knows, plus what only config can say.
  # `model_opts` wins over the definition, which is how one fixture runs
  # against several models without the definition being edited.
  defp model_attrs(settings, model, spec, definition, model_opts) do
    settings
    |> Keyword.drop([:module, :api_key])
    |> Map.new()
    |> Map.put(:model, model)
    |> put_present(:api_key, Providers.api_key(settings))
    |> put_present(:temperature, model_opts[:temperature] || Map.get(spec, "temperature"))
    |> put_present(:stream, first_present(model_opts[:stream], Map.get(spec, "stream")))
    |> put_structured(model_opts[:json_schema] || definition.output_schema)
  end

  # A definition that declares an output schema is a definition asking for
  # structured output, and it is already stored. Making the caller pass it
  # again through `model_opts` is how a step that works in the builder comes
  # back as prose in production.
  defp put_structured(attrs, nil), do: attrs

  defp put_structured(attrs, schema),
    do: attrs |> Map.put(:json_response, true) |> Map.put(:json_schema, schema)

  # `||` would lose an explicit `false`, and "do not stream" is a real answer.
  defp first_present(nil, fallback), do: fallback
  defp first_present(value, _fallback), do: value

  defp put_present(attrs, _key, nil), do: attrs
  defp put_present(attrs, _key, ""), do: attrs
  defp put_present(attrs, key, value), do: Map.put(attrs, key, value)

  # `new/1` where a chat model offers it, `new!/1` where it does not. A
  # provider module that raises on bad attrs should not take the run with it:
  # "this model could not be built" is a result, not an exception.
  defp apply_new(module, attrs) do
    cond do
      Code.ensure_loaded?(module) and function_exported?(module, :new, 1) ->
        module.new(attrs)

      Code.ensure_loaded?(module) and function_exported?(module, :new!, 1) ->
        {:ok, module.new!(attrs)}

      true ->
        {:error, {:unusable_provider_module, module}}
    end
  rescue
    error -> {:error, Exception.message(error)}
  end

  # The definition's prompt with its context variables filled — the same
  # substitution production does, through the same code, so an experiment and a
  # deploy cannot render the prompt differently.
  #
  # A required variable nothing filled renders empty and is logged, rather
  # than raising or substituting a different prompt. Raising takes a
  # conversation down over a configuration gap; substituting ships something
  # nobody published and reads, from outside, as the edit not having taken.
  # A visible hole plus a loud log is the failure that gets diagnosed.
  defp system_prompt(definition, opts) do
    context = Keyword.get(opts, :context, %{})

    case Request.render_system_leniently(definition, context) do
      {prompt, []} ->
        prompt

      {prompt, missing} ->
        Logger.error(
          "[atelier] #{definition.agent_key}: no value for " <>
            "#{Enum.join(missing, ", ")} — rendered blank"
        )

        prompt
    end
  end

  # Schemas from the catalog, behaviour from the host. A named tool with no
  # contract or no implementation is dropped rather than sent as a hole:
  # publishing already refuses that definition, and a run may be more forgiving
  # than a publish.
  #
  # `:integration` unless told otherwise: `run/3` always says which mode it
  # wants, so the default is met only by a host building an agent for
  # production, and production runs real tools. It used to default to
  # `:stubbed`, which handed a host that forgot to say otherwise an agent whose
  # every tool answered "no stub" — an error that reads as the tool's own.
  defp tools(definition, opts) do
    stubs = Keyword.get(opts, :tool_stubs, %{})
    mode = Keyword.get(opts, :mode, :integration)

    definition.tools
    |> List.wrap()
    |> Enum.map(&{&1, Tools.get(&1)})
    |> Enum.reject(fn {_name, contract} -> is_nil(contract) end)
    |> Enum.map(fn {name, contract} -> function(name, contract, mode, stubs) end)
  end

  # A caller may pass tools directly — the assistant does, for a surface's
  # actions. Those arrive as `Atelier.Tools.Spec`, which names no framework,
  # so converting them into this one's function type is our job. Anything
  # else passed through is assumed to be already in that type.
  defp given_tools(opts) do
    case Keyword.get(opts, :tools) do
      nil -> nil
      tools -> Enum.map(tools, &from_spec/1)
    end
  end

  defp from_spec(%Atelier.Tools.Spec{} = spec) do
    Function.new!(%{
      name: spec.name,
      description: spec.description,
      parameters_schema: spec.schema,
      function: spec.run
    })
  end

  defp from_spec(other), do: other

  # An implementation that exports `build/1` shapes its own function; the
  # rest get one wrapped around `run/2`, with the contract's required
  # arguments checked before the code sees them.
  defp function(name, contract, :integration, _stubs) do
    module = Tools.implementation(name)

    if Config.exports?(module, :build, 1) do
      module.build(%{
        "name" => name,
        "description" => contract.description,
        "input_schema" => contract.input_schema
      })
    else
      Function.new!(%{
        name: name,
        description: contract.description || "",
        parameters_schema: contract.input_schema,
        function: fn args, context ->
          case Modules.check_args(args, contract.input_schema) do
            :ok -> Tools.invoke(name, args, context)
            {:error, message} -> {:error, message}
          end
        end
      })
    end
  end

  defp function(name, contract, mode, stubs) do
    Function.new!(%{
      name: name,
      description: contract.description || "",
      parameters_schema: contract.input_schema,
      function: fn args, context -> invoke(name, args, context, mode, stubs) end
    })
  end

  # The whole safety story in one function: `:stubbed` never runs the real
  # thing, and answers from the case's stubs or says plainly that there was
  # none.

  defp invoke(name, _args, _context, _mode, stubs) do
    case Map.get(stubs, name) || Map.get(stubs, to_string(name)) do
      nil ->
        {:error,
         "no stub for #{name}. This run does not execute tools; add a stub to the case " <>
           "to say what it returns."}

      %{"result" => result} ->
        {:ok, result}

      %{"error" => message} ->
        {:error, message}

      result ->
        {:ok, result}
    end
  end

  defp middleware(definition, opts, model) do
    overrides = Keyword.get(opts, :middleware)

    entries = overrides || definition.middleware || []

    context = Keyword.get(opts, :context, %{})

    from_definition =
      entries
      |> Enum.filter(&enabled?/1)
      |> Enum.map(&entry(&1, definition, context))
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&with_model(&1, model))
      |> Enum.map(&identify(&1, definition, opts))

    # Appended rather than merged: a call site's middleware carries runtime
    # values a stored definition cannot hold, so there is nothing to merge it
    # with — and order matters, so it goes where the caller put it.
    (from_definition ++ Keyword.get(opts, :extra_middleware, []))
    |> capture_first()
    |> ensure_capture(definition, opts)
    |> stamp_node(opts)
  end

  # Capture sees state before anything else mutates it, wherever the caller
  # put it. A host that supplies its own capture entry through
  # `extra_middleware` — because its correlation is resolved lazily — used to
  # get it appended after the definition's stack, which recorded the state
  # after Summarization had rewritten it.
  defp capture_first(entries) do
    {capture, rest} =
      Enum.split_with(entries, &match?({Atelier.Runtime.Sagents.Observability, _}, &1))

    capture ++ rest
  end

  # The node correlation is the engine's to guarantee, not a caller's to
  # remember. A host that supplies its own capture middleware through
  # `extra_middleware` — as the infra-build composition does — builds it
  # without these fields, and a pre-supplied capture entry skips both
  # `identify` and `ensure_capture`. So the engine's `composition_run_id`,
  # `node_run_id`, `iteration` and `node_label` are threaded all the way here
  # (`Engine.Node` sets them; `Runs.run` mints the `node_run_id`) and then
  # silently dropped, leaving every node trace unlinked from its run.
  #
  # Stamp them onto every capture entry from the run's own opts, last, so the
  # value the engine passed wins over whatever a host did or forgot — the link
  # cannot be omitted or set wrong at a construction site. Only the fields the
  # opts actually carry are applied, so a standalone agent run (no node opts)
  # is untouched.
  @node_fields [:composition_run_id, :node_run_id, :iteration, :node_label]

  defp stamp_node(entries, opts) do
    case Keyword.take(opts, @node_fields) do
      [] ->
        entries

      node_fields ->
        Enum.map(entries, fn
          {Atelier.Runtime.Sagents.Observability, config} ->
            {Atelier.Runtime.Sagents.Observability, Keyword.merge(config, node_fields)}

          other ->
            other
        end)
    end
  end

  # The trace is the library's to guarantee, not a caller's to remember.
  # Every agent this builds is captured when the switch is on, whether or not
  # whoever built it thought to ask — a new call site that forgets used to
  # produce an agent that ran with no record of what it did, and nothing
  # about it looked wrong.
  #
  # First in the list, so it sees state before anything else mutates it, and
  # skipped when a caller supplied its own: a call site that knows which
  # conversation this is can say so, and that entry is richer than one built
  # from the options alone.
  defp ensure_capture(entries, definition, opts) do
    if Enum.any?(entries, &match?({Atelier.Runtime.Sagents.Observability, _}, &1)) do
      entries
    else
      capture_opts = Keyword.take(opts, [:kind | Atelier.Correlation.names()])

      capture =
        capture_opts
        |> Atelier.Observability.middleware()
        |> Enum.map(&identify(&1, definition, opts))

      capture ++ entries
    end
  end

  # The capture middleware a definition names knows nothing about which
  # definition that is; the runtime does, and the trace is what needs it.
  # Skipped entirely when capture is off, so a run costs what it costs
  # without the feature.
  defp identify({Atelier.Runtime.Sagents.Observability, config}, definition, opts) do
    {Atelier.Runtime.Sagents.Observability,
     Keyword.merge(config,
       agent_id: Keyword.get(opts, :agent_id),
       agent_key: definition.agent_key,
       agent_version_id: Keyword.get(opts, :version_id),
       kind: Keyword.get(opts, :kind, "atelier:#{Keyword.get(opts, :mode, :integration)}"),
       mode: :execute,
       # A node's trace names its run and node, so a composition run can
       # be followed trace by trace.
       composition_run_id: Keyword.get(opts, :composition_run_id),
       node_run_id: Keyword.get(opts, :node_run_id),
       iteration: Keyword.get(opts, :iteration),
       node_label: Keyword.get(opts, :node_label)
     )}
  end

  defp identify(entry, _definition, _opts), do: entry

  defp enabled?(%{"enabled" => false}), do: false
  defp enabled?(_entry), do: true

  # A definition names middleware; the host says which module that is. An entry
  # naming something unregistered is dropped here and refused at the gate.
  defp entry(%{"name" => name} = spec, definition, context) do
    case Atelier.Middleware.implementation(name) do
      nil -> nil
      module -> {module, config_for(spec, definition, context)}
    end
  end

  # Definitions written before middleware had contracts name a module directly.
  defp entry(%{"module" => module} = spec, definition, context) when is_binary(module) do
    case safe_module(module) do
      nil -> nil
      resolved -> {resolved, config_for(spec, definition, context)}
    end
  end

  defp entry(_spec, _definition, _context), do: nil

  # The agent's model, for middleware that makes its own provider calls.
  # The framework injects it as `:model`; `Sagents.Middleware.ConversationTitle`
  # reads `:chat_model`. Both names, unless the definition set one, so a
  # definition naming either runs it without the call site handing the model
  # over a second time.
  defp with_model({module, config}, model) when is_list(config),
    do: {module, Keyword.put_new(config, :chat_model, model)}

  defp with_model(entry, _model), do: entry

  # A stored option may be `"{{name}}"`: a value the call site supplies, filled
  # from the same context the prompt renders from. This is how a definition
  # carries middleware that needs a conversation id without the call site
  # rebuilding its stack by hand.
  defp config_for(spec, definition, context) do
    spec
    |> Map.get("config", %{})
    |> Enum.map(fn {k, v} -> {safe_key(k), fill(v, definition, context)} end)
  end

  defp fill(value, definition, context) when is_binary(value),
    do: Request.fill(definition, context, value)

  defp fill(value, _definition, _context), do: value

  defp safe_key(key) when is_atom(key), do: key

  defp safe_key(key) when is_binary(key) do
    String.to_existing_atom(key)
  rescue
    ArgumentError -> :unknown_option
  end

  defp safe_module(name) do
    module = Module.concat([name])
    if Code.ensure_loaded?(module), do: module, else: nil
  end

  ## State ------------------------------------------------------------------

  defp seed(_definition, input, opts) do
    messages = input |> fetch("messages") |> List.wrap() |> messages_from()

    attrs =
      %{messages: messages}
      # A fixture's state, or the caller's. Seeded here rather than in the
      # generic core because deserialising it is the framework's business.
      |> put_optional(:todos, Keyword.get(opts, :todos) || fetch(input, "todos"))
      |> put_optional(:metadata, Keyword.get(opts, :metadata) || fetch(input, "metadata"))

    {:ok, State.new!(attrs)}
  rescue
    error -> {:error, "could not build the starting state: #{Exception.message(error)}"}
  end

  # A fixture written by hand carries `role` and `content` and nothing else;
  # one captured from a trace carries messages as the framework serialised
  # them — content as a list of parts, tool calls, status — and only the
  # framework's own deserialiser reads those back faithfully. Try it first,
  # and keep the plain mapping for the plain shape.
  defp messages_from([]), do: []

  defp messages_from(raw) when is_list(raw) do
    case Atelier.Runtime.Sagents.Serializer.deserialize_messages(raw) do
      restored when length(restored) == length(raw) -> restored
      _ -> Enum.map(raw, &message/1)
    end
  end

  defp message(%{"role" => "assistant"} = m),
    do: Message.new_assistant!(%{content: m["content"]})

  defp message(%{"role" => "system"} = m), do: Message.new_system!(m["content"])
  defp message(%{"role" => _} = m), do: Message.new_user!(m["content"] || "")
  defp message(content) when is_binary(content), do: Message.new_user!(content)

  ## Result -----------------------------------------------------------------

  defp shape({:ok, state}, mode, agent, started, opts),
    do: {:ok, execution(state, mode, agent, started, opts)}

  defp shape({:ok, state, _extra}, mode, agent, started, opts),
    do: {:ok, execution(state, mode, agent, started, opts)}

  defp shape({:interrupt, state, data}, mode, agent, started, opts),
    do: {:interrupt, execution(state, mode, agent, started, opts), data}

  defp shape({:error, reason}, _mode, _agent, _started, _opts), do: {:error, reason}
  defp shape(other, _mode, _agent, _started, _opts), do: {:error, {:unexpected_result, other}}

  # Everything crossing back is a plain map. A `%Message{}` reaching the rest of
  # the library would make a second adapter a rewrite rather than a module.
  defp execution(%State{} = state, mode, agent, started, opts) do
    interactions = interactions(state)

    %{
      mode: mode,
      interactions: interactions,
      final_message: List.last(interactions)["response"],
      latency_ms: System.monotonic_time(:millisecond) - started,
      state: %{
        "todos" => state.todos || [],
        "metadata" => state.metadata || %{}
      },
      middleware: Enum.map(agent.middleware, &middleware_name/1),
      stubbed_tools:
        if(mode == :stubbed, do: Map.keys(Keyword.get(opts, :tool_stubs, %{})), else: [])
    }
  end

  # One interaction per assistant turn, carrying whatever tool traffic followed
  # it. The messages are the record Sagents keeps; this reshapes rather than
  # re-deriving, so the transcript cannot disagree with what actually ran.
  defp interactions(%State{messages: messages}) do
    messages
    |> List.wrap()
    |> Enum.filter(&(&1.role in [:assistant, :tool]))
    |> Enum.chunk_by(& &1.role)
    |> Enum.reduce([], &fold_turn/2)
    |> Enum.reverse()
  end

  defp fold_turn([%{role: :assistant} | _] = turn, acc) do
    Enum.reduce(turn, acc, fn message, inner ->
      [
        %{
          "request" => %{},
          "response" => %{"content" => content_of(message)},
          "tool_calls" => Enum.map(message.tool_calls || [], &tool_call/1),
          "tool_results" => []
        }
        | inner
      ]
    end)
  end

  defp fold_turn([%{role: :tool} | _] = turn, [latest | rest]) do
    results = Enum.flat_map(turn, &Enum.map(&1.tool_results || [], fn r -> tool_result(r) end))

    [Map.update!(latest, "tool_results", &(&1 ++ results)) | rest]
  end

  defp fold_turn(_turn, acc), do: acc

  defp tool_call(call),
    do: %{"name" => call.name, "arguments" => call.arguments, "call_id" => call.call_id}

  defp tool_result(result),
    do: %{
      "name" => result.name,
      "content" => text_of(result.content),
      "is_error" => result.is_error
    }

  defp content_of(%{content: content}), do: text_of(content)
  defp content_of(_message), do: ""

  @doc false
  # A message's or a tool result's content as text. LangChain carries content
  # as a string or as a list of ContentParts — a tool that fails answers with
  # the latter — and `to_string/1` on a list of structs raises, which took an
  # infra-build run down with "cannot convert the given list to a string"
  # rather than recording the tool's error.
  #
  # One implementation, in the serializer, so that what a run reports as the
  # answer and what its trace records are the same sentence.
  defdelegate text_of(content), to: Atelier.Runtime.Sagents.Serializer

  defp middleware_name({module, _config}), do: inspect(module)
  defp middleware_name(module) when is_atom(module), do: inspect(module)
  defp middleware_name(%{module: module}), do: inspect(module)
  defp middleware_name(other), do: inspect(other)

  ## Helpers ----------------------------------------------------------------

  defp put_optional(map, _key, nil), do: map
  defp put_optional(map, key, value), do: Map.put(map, key, value)

  defp fetch(map, key) when is_map(map), do: Map.get(map, key) || Map.get(map, safe_key(key))
  defp fetch(_map, _key), do: nil

  # An experiment never runs under a production identity: a scratch id is what
  # keeps PubSub broadcasts, tool context and any persistence a host might add
  # away from a real conversation.
  defp scratch_id, do: "agent-builder-run-" <> Base.encode16(:crypto.strong_rand_bytes(8))
end
