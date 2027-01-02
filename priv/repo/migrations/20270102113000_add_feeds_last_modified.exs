defmodule Garrulus.Repo.Migrations.AddFeedsLastModified do
  use Ecto.Migration

  def change do
    alter table(:feeds) do
      # the Last-Modified header exactly as the server sent it
      add :last_modified, :string
    end
  end
end
