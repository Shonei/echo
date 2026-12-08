defmodule Echo.Agent do
  @moduledoc """
  The context module for AI Agents.
  """

  import Ecto.Query, warn: false
  alias Echo.Repo
  alias Echo.Agent.Message
  alias Echo.Agent.ConversationRecord

  @doc """
  One row per conversation, newest first, for the conversations UI.

  Built from the durable `ai_conversations` records unioned with every session
  that only has messages — a conversation deleted via
  `Echo.Agents.ConversationManager.kill_conversation/1` keeps its history and
  should still be readable, and so should anything predating that table.

  This used to key off a message with role "system", which silently hid every
  conversation started without a system prompt: none is written in that case
  (see `maybe_store_system_prompt/1`), so the conversation had nothing to
  match on and never appeared at all.

  Each row carries `resumable`, false once the durable record is gone.
  """
  def list_conversations do
    records = Map.new(Repo.all(ConversationRecord), &{&1.session_id, &1})
    stats = Map.new(message_stats(), &{&1.session_id, &1})
    previews = Map.new(conversation_previews(), &{&1.session_id, &1})

    (Map.keys(records) ++ Map.keys(stats))
    |> Enum.uniq()
    |> Enum.map(&build_conversation(&1, records, stats, previews))
    |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})
  end

  defp message_stats do
    Repo.all(
      from m in Message,
        group_by: m.session_id,
        select: %{
          session_id: m.session_id,
          started_at: min(m.inserted_at),
          message_count: count(m.id)
        }
    )
  end

  # The opening line of each conversation: its system prompt when there is one,
  # otherwise the first thing the user said, so a row is never blank.
  defp conversation_previews do
    Repo.all(
      from m in Message,
        where: m.type == "text" and m.role in ["system", "user"],
        distinct: m.session_id,
        order_by: [asc: m.session_id, asc: m.id],
        select: %{session_id: m.session_id, role: m.role, content: m.content, model: m.model}
    )
  end

  defp build_conversation(session_id, records, stats, previews) do
    record = Map.get(records, session_id)
    stat = Map.get(stats, session_id)
    preview = Map.get(previews, session_id)

    %{
      session_id: session_id,
      model: (record && record.model) || (preview && preview.model),
      # Null on a record means the default, Gemini. Left nil when the record is
      # gone: we genuinely don't know, and guessing would mislabel a deleted
      # OpenRouter conversation.
      provider: record && (record.provider || "gemini"),
      content: (record && record.system_prompt) || (preview && preview.content),
      preview_role: preview && preview.role,
      message_count: (stat && stat.message_count) || 0,
      inserted_at: (record && record.inserted_at) || (stat && stat.started_at),
      resumable: not is_nil(record)
    }
  end

  @doc """
  Returns the list of messages for a given session, oldest first.

  Ordered by `id` rather than `inserted_at`: insertion order is what matters
  for replaying a conversation, and `id` (an auto-incrementing serial) can't
  tie the way a timestamp can under back-to-back writes.

  ## Examples

      iex> list_messages_by_session("session_123")
      [%Message{}, ...]

  """
  def list_messages_by_session(session_id) do
    Repo.all(from m in Message, where: m.session_id == ^session_id, order_by: [asc: m.id])
  end

  @doc """
  Gets a single message.
  Raises `Ecto.NoResultsError` if the Message does not exist.

  ## Examples

      iex> get_message!(123)
      %Message{}

      iex> get_message!(456)
      ** (Ecto.NoResultsError)

  """
  def get_message!(id), do: Repo.get!(Message, id)

  @doc """
  Creates a message.

  ## Examples

      iex> create_message(%{field: value})
      {:ok, %Message{}}

      iex> create_message(%{field: bad_value})
      {:error, %Ecto.Changeset{}}

  """
  def create_message(attrs \\ %{}) do
    %Message{}
    |> Message.changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  Updates a message.

  ## Examples

      iex> update_message(message, %{field: new_value})
      {:ok, %Message{}}

      iex> update_message(message, %{field: bad_value})
      {:error, %Ecto.Changeset{}}

  """
  def update_message(%Message{} = message, attrs) do
    message
    |> Message.changeset(attrs)
    |> Repo.update()
  end

  @doc """
  Deletes a message.

  ## Examples

      iex> delete_message(message)
      {:ok, %Message{}}

      iex> delete_message(message)
      {:error, %Ecto.Changeset{}}

  """
  def delete_message(%Message{} = message) do
    Repo.delete(message)
  end

  @doc """
  Returns an `%Ecto.Changeset{}` for tracking message changes.

  ## Examples

      iex> change_message(message)
      %Ecto.Changeset{data: %Message{}}

  """
  def change_message(%Message{} = message, attrs \\ %{}) do
    Message.changeset(message, attrs)
  end

  @doc """
  Creates the durable record of a conversation's configuration, plus its one
  system-prompt message (if a system prompt was given). Both are written in
  one transaction, since a `ConversationRecord` without its system message
  (or vice versa) would leave a partially-created conversation behind.

  This is the only place a system-prompt message gets written, so replaying
  a conversation's history (see `Echo.Agents.ConversationServer.init/1`)
  never sees it duplicated across restarts.

  `id` is the conversation id and is always what ends up as `session_id`,
  full stop — it's a separate argument rather than a key in `opts` so a
  caller-supplied `opts` can never override the id
  `Echo.Agents.ConversationManager.start_conversation/1` generated. `opts`
  accepts either atom or string keys for everything else, matching every
  existing caller.

  Returns `{:ok, %ConversationRecord{}}` or `{:error, reason}`.
  """
  def create_conversation(id, opts \\ %{}) do
    attrs = %{
      "session_id" => id,
      "system_prompt" => opt(opts, :system_prompt, "system_prompt"),
      "temperature" => opt(opts, :temperature, "temperature"),
      "max_output_tokens" => opt(opts, :max_output_tokens, "max_output_tokens"),
      "thinking_enabled" => opt(opts, :thinking_enabled, "thinking_enabled"),
      "thinking_budget" => opt(opts, :thinking_budget, "thinking_budget"),
      "thinking_level" => opt(opts, :thinking_level, "thinking_level"),
      "image_config" => opt(opts, :image_config, "image_config"),
      "tools" => opt(opts, :tools, "tools"),
      "model" => opt(opts, :model, "model"),
      "response_modalities" => opt(opts, :response_modalities, "response_modalities"),
      "provider" => opt(opts, :provider, "provider"),
      "variable_scope" => opt(opts, :variable_scope, "variable_scope"),
      "tool_config" => opt(opts, :tool_config, "tool_config")
    }

    Repo.transaction(fn ->
      with {:ok, record} <-
             %ConversationRecord{} |> ConversationRecord.changeset(attrs) |> Repo.insert(),
           :ok <- maybe_store_system_prompt(record) do
        record
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc """
  Calls in a conversation's history that nothing has answered.

  Derived rather than tracked, so it stays correct after a restart: the model's
  `functionCall` is persisted before the tool loop continues, and an executed
  call always produces exactly one `functionResponse`. Paired by position --
  Gemini puts no id on a response, so two parallel calls to one tool cannot be
  matched any other way.

  A conversation with a client behind it will show pending calls in the ordinary
  course of things (the blog editor answers `edit_text` itself). A skill run has
  no client, so anything unanswered there is a call that stopped for a human.
  """
  def unanswered_calls(session_id) do
    rows = list_messages_by_session(session_id)

    responses = Enum.count(rows, &(&1.type == "functionResponse"))

    rows
    |> Enum.filter(&(&1.type == "functionCall"))
    |> Enum.drop(responses)
  end

  @doc """
  Gets the durable record of a conversation's configuration, or `nil` if none
  exists (never created, or deleted via `delete_conversation/1`).
  """
  def get_conversation(session_id), do: Repo.get(ConversationRecord, session_id)

  @doc """
  Deletes the durable record of a conversation's configuration. Message
  history in `ai_messages` is left alone. This is what makes an explicit
  delete stick against `Echo.Agents.ConversationManager`'s transparent
  resume-from-DB path — without it, the next message to that id would just
  rehydrate the "deleted" conversation.
  """
  def delete_conversation(session_id) do
    Repo.delete_all(from c in ConversationRecord, where: c.session_id == ^session_id)
    :ok
  end

  defp opt(opts, atom_key, string_key), do: Map.get(opts, atom_key) || Map.get(opts, string_key)

  defp maybe_store_system_prompt(%ConversationRecord{system_prompt: nil}), do: :ok

  defp maybe_store_system_prompt(%ConversationRecord{} = record) do
    case create_message(%{
           session_id: record.session_id,
           role: "system",
           type: "text",
           content: record.system_prompt,
           model: record.model
         }) do
      {:ok, _message} -> :ok
      {:error, changeset} -> {:error, changeset}
    end
  end
end
