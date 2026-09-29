defmodule Atelier.AdapterParityTest do
  @moduledoc """
  The same composition, run end to end under both adapters.

  This is phase 4's done-condition, and the only test in the repository that
  needs two frameworks at once. It lives here because `atelier_sagents` depends
  on `atelier_langchain` — Sagents is a layer on it — so this is the package that
  has both.

  What it compares is what the library reads: the run's status, the path the
  engine took, what each node was handed and answered, and the trace events each
  node produced. What it does not compare is anything framework-shaped, because
  the two frameworks are entitled to differ there — Sagents has middleware and
  this one does not, and that difference shows up as a middleware list and
  nowhere else.

  ## What a green result here does and does not prove

  It proves the engine, the run record, the trace format and the four screens
  that read them do not depend on which framework ran. It does **not** prove the
  trace format is framework-neutral in general: both adapters carry LangChain
  messages, so a shape that only LangChain produces would pass here. The check
  that covers that is a reading of the format against a provider-direct adapter,
  which is a paper exercise rather than a test — see `Atelier.Traces.Payload`.
  """

  use Atelier.Test.DataCase, async: false
  use Atelier.Test.ObservabilityCase

  alias Atelier.Compositions
  alias Atelier.Engine
  alias Atelier.Runtime.LangChain.TestModel
  alias Atelier.Test.Seed

  @adapters [
    {:sagents, Atelier.Runtime.Sagents},
    {:langchain, Atelier.Runtime.LangChain}
  ]

  setup do
    Seed.seed()
    System.put_env("ATELIER_TEST_GROK_KEY", "parity")
    on_exit(fn -> System.delete_env("ATELIER_TEST_GROK_KEY") end)
    :ok
  end

  # Two nodes in a line, so the comparison covers a hand-off: the second node
  # reads what the first wrote, and an adapter that answered differently would
  # show up as a different question being asked.
  defp composition!(key) do
    {:ok, composition, version} =
      Compositions.create(
        key,
        "chain",
        [
          %{"label" => "Outline", "agent_key" => Seed.conversation_key()},
          %{"label" => "Write", "agent_key" => Seed.conversation_key()}
        ],
        status: "published",
        supplied: ["messages"]
      )

    {:ok, _} = Compositions.activate(composition, version)
    version
  end

  defp under(runtime, fun) do
    previous = Application.get_env(:atelier, :runtime)
    Application.put_env(:atelier, :runtime, runtime)

    try do
      fun.()
    after
      Application.put_env(:atelier, :runtime, previous)
    end
  end

  # The host's half: every node's agent is built with the same scripted model, so
  # the only thing that differs between the two runs is the framework.
  defmodule Host do
    @behaviour Atelier.Engine.Host

    @impl true
    def build_opts(_run, _node),
      do: [chat_model: Atelier.Runtime.LangChain.TestModel.answering("an answer")]
  end

  defp run_under(runtime, key) do
    version = composition!(key)

    previous_host = Application.get_env(:atelier, :engine_host)
    Application.put_env(:atelier, :engine_host, Host)
    on_exit(fn -> Application.put_env(:atelier, :engine_host, previous_host) end)

    under(runtime, fn ->
      {:ok, run} =
        Engine.run(version, %{"messages" => [%{"role" => "user", "content" => "otters"}]},
          mode: :stubbed
        )

      Atelier.Test.flush_traces()
      run
    end)
  end

  describe "the same composition under both adapters" do
    test "completes, takes the same path, and hands off the same way" do
      runs =
        Map.new(@adapters, fn {name, runtime} ->
          {name, run_under(runtime, "parity_#{name}")}
        end)

      for {name, run} <- runs do
        assert run.status == "completed", "#{name} did not complete: #{inspect(run.error)}"
      end

      # The path, by label rather than by node id: the two runs are two
      # compositions, so the ids differ and the arrangement does not. A run row
      # records the id; the label is looked up through the version, which is
      # exactly what the traces screen does.
      paths = Map.new(runs, fn {name, run} -> {name, labels(run)} end)

      assert paths.sagents == ["Outline", "Write"]
      assert paths.sagents == paths.langchain

      # What each node was handed, and what it wrote. This is the comparison
      # that matters: an adapter that dropped the hand-off would complete, take
      # the same path, and be wrong here.
      for {name, run} <- runs do
        [outline, write] = Engine.node_runs(run)

        assert asked(outline) =~ "otters", "#{name}: the first node was not handed the question"
        assert asked(write) =~ "step_1", "#{name}: the second node was not handed the answer"
        assert answered(outline) == "an answer", "#{name}: the first node's answer"
        assert answered(write) == "an answer", "#{name}: the second node's answer"
      end

      # And the shared state each run ended with, which is what a later node or
      # an assertion reads.
      states = Map.new(runs, fn {name, run} -> {name, Map.keys(run.execution["state"])} end)
      assert Enum.sort(states.sagents) == Enum.sort(states.langchain)
    end

    test "records comparable traces, valid under the payload contract" do
      enable_observability([:capture])

      traces =
        Map.new(@adapters, fn {name, runtime} ->
          run = run_under(runtime, "parity_traces_#{name}")
          {name, Atelier.composition_run_traces(run.id)}
        end)

      for {name, recorded} <- traces do
        assert length(recorded) == 2,
               "#{name} recorded #{length(recorded)} traces, not one per node"

        for trace <- recorded do
          events = Atelier.trace_events(trace.id)
          assert events != [], "#{name}: a trace with no events"

          for event <- events do
            assert Atelier.Traces.Payload.valid?(event.type, event.payload),
                   "#{name}: #{event.type} is not a valid payload"
          end
        end
      end

      # The event types each adapter produced. Not identical — an adapter is
      # entitled to see things the other cannot — but every type the library
      # renders has to be present in both, or one adapter's runs read as
      # half-recorded.
      required = ~w(trace_started llm_interaction state_after)

      for {name, recorded} <- traces do
        types =
          recorded
          |> Enum.flat_map(&Atelier.trace_events(&1.id))
          |> Enum.map(& &1.type)
          |> Enum.uniq()

        for type <- required do
          assert type in types, "#{name} recorded no #{type}"
        end
      end

      # And the replay-grade event is replay-grade in both: a request with the
      # system prompt, the messages, and the same model behind it.
      requests =
        Map.new(traces, fn {name, recorded} ->
          interaction =
            recorded
            |> Enum.flat_map(&Atelier.trace_events(&1.id))
            |> Enum.find(&(&1.type == "llm_interaction"))

          assert interaction, "#{name} recorded no llm_interaction"
          {name, interaction.payload["request"]}
        end)

      for {name, request} <- requests do
        assert is_binary(request["system"]), "#{name}: no system prompt in the request"
        assert is_list(request["messages"]), "#{name}: no messages in the request"
      end

      # The same model, named the same way. Both adapters read one provider
      # table, and an adapter that read it differently would run a definition
      # against a different model — which is not a difference anybody finds fast.
      assert requests.sagents["model"] == requests.langchain["model"]
      assert requests.sagents["provider"] == requests.langchain["provider"]

      # The prompts are *not* equal, and that is correct rather than tolerated:
      # Sagents ships default middleware that appends instructions for the
      # capabilities it adds — a todo list, a virtual filesystem — so what
      # reached the model is the published prompt plus that. The trace records
      # what was sent rather than what was stored, which is the right way round:
      # a host comparing a draft to a trace is looking at two different things,
      # and this is where it would notice.
      published = Atelier.published_definition(Seed.conversation_key()).system_prompt

      for {name, request} <- requests do
        assert String.starts_with?(request["system"], String.trim_trailing(published)),
               "#{name} sent a system prompt that does not begin with the published one"
      end

      assert String.length(requests.sagents["system"]) >
               String.length(requests.langchain["system"]),
             "Sagents' default middleware used to add prompt text and no longer does — " <>
               "worth knowing, because a definition's prompt is now the whole prompt"
    end
  end

  defp asked(run) do
    run.request["messages"] |> List.last() |> Map.get("content") |> to_string()
  end

  defp answered(run), do: Atelier.Schema.Run.response_text(run)

  # A node run records the node's id; what a person calls it lives in the
  # version's topology. The traces screen resolves it the same way.
  defp labels(run) do
    version = Compositions.version(run.execution["composition_version_id"])

    by_id =
      Map.new(Atelier.Compositions.Topology.nodes(version.topology), &{&1["id"], &1["label"]})

    Enum.map(Engine.node_runs(run), &Map.fetch!(by_id, &1.node_id))
  end
end
