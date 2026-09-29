defmodule Atelier.Sagents.CaptureEntryTest do
  @moduledoc """
  The middleware entry capture records through, under this framework.

  `Atelier.Observability` decides *whether* to capture and what correlation the
  entry carries; the adapter decides *where* it hooks in. This is that half.
  """

  use Atelier.Test.DataCase, async: false
  use Atelier.Test.ObservabilityCase

  test "capture hooks in through this framework's observability middleware" do
    assert Atelier.observability_middleware(agent_id: "a", kind: "k") == []

    enable_observability([:capture])
    Atelier.Correlation.Ambient.put(oban_job_id: 42)
    on_exit(&Atelier.Correlation.Ambient.clear/0)

    assert [{Atelier.Runtime.Sagents.Observability, opts}] =
             Atelier.observability_middleware(agent_id: "a", kind: "k")

    assert opts[:oban_job_id] == 42
    assert opts[:kind] == "k"
  end
end
