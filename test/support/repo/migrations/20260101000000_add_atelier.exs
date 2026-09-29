defmodule Atelier.TestRepo.Migrations.AddAtelier do
  @moduledoc "What a host's first Atelier migration is: every version this build knows."
  use Ecto.Migration

  def up, do: Atelier.migrate(to: Atelier.current_migration_version())
  def down, do: Atelier.migrate(down_to: 0)
end
