defmodule Echo.Repo.Migrations.AddThinkingLevelAndImageConfigToAiConversations do
  use Ecto.Migration

  def change do
    alter table(:ai_conversations) do
      add :thinking_level, :string
      add :image_config, :map
    end
  end
end
