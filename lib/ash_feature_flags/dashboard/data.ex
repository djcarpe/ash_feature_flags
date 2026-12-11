defmodule AshFeatureFlags.Dashboard.Data do
  @moduledoc """
  Reads and writes for the dashboard.

  With a flag resource every read and write goes through the resource's
  actions with the dashboard's actor and tenant, so policies apply and the
  resource's notifier propagates changes to every bound instance (cache
  invalidation, subscribers, other nodes). Without a resource (provider-backed
  instances) flags are read through the instance and nothing can be written.

      aff = %AshFeatureFlags.Dashboard{instance: MyApp.Flags, resource: MyApp.FeatureFlags.Flag, actor: admin}
      {:ok, flags} = AshFeatureFlags.Dashboard.Data.list(aff)
      {:ok, _flag} = AshFeatureFlags.Dashboard.Data.run(aff, "new_checkout", :enable)
  """

  require Ash.Query

  alias AshFeatureFlags.{Context, Dashboard, Evaluation, Flag, Instance}

  @doc """
  Lists every flag (archived included), sorted by key.

  Stores that cannot list definitions (providers that only evaluate remotely)
  are shown from an evaluation of every flag for an empty context: each flag
  then has the served variant only, and `metadata["evaluated_only"]` is true.
  """
  @spec list(Dashboard.t()) :: {:ok, [Flag.t()]} | {:error, String.t()}
  def list(%Dashboard{resource: nil} = aff) do
    if listable?(aff) do
      case Instance.list_flags(aff.instance, tenant: aff.tenant) do
        {:ok, flags} -> {:ok, Enum.sort_by(flags, & &1.key)}
        {:error, error} -> {:error, message(error)}
      end
    else
      {:ok,
       aff.instance
       |> Instance.evaluate_all(tenant: aff.tenant)
       |> Map.values()
       |> Enum.map(&from_evaluation/1)
       |> Enum.sort_by(& &1.key)}
    end
  end

  def list(%Dashboard{resource: resource} = aff) do
    resource
    |> Ash.Query.for_read(read_action(resource), %{}, opts(aff))
    |> Ash.Query.sort(key: :asc)
    |> Ash.read(page: false)
    |> case do
      {:ok, records} -> {:ok, Enum.map(records, &Flag.from_record/1)}
      {:error, error} -> {:error, message(error)}
    end
  end

  @doc "Fetches one flag. With a resource it also returns the record (needed for update forms)."
  @spec get(Dashboard.t(), String.t()) ::
          {:ok, Flag.t(), struct() | nil} | {:error, :not_found | String.t()}
  def get(%Dashboard{resource: nil} = aff, key) do
    if listable?(aff), do: fetch(aff, key), else: get_evaluated(aff, key)
  end

  def get(%Dashboard{} = aff, key) do
    case record(aff, key) do
      {:ok, record} -> {:ok, Flag.from_record(record), record}
      error -> error
    end
  end

  defp fetch(aff, key) do
    case Instance.fetch_flag(aff.instance, key, tenant: aff.tenant) do
      {:ok, flag} -> {:ok, flag, nil}
      {:error, :not_found} -> {:error, :not_found}
      {:error, error} -> {:error, message(error)}
    end
  end

  defp get_evaluated(aff, key) do
    case Instance.evaluate(aff.instance, key, tenant: aff.tenant) do
      %Evaluation{error: :flag_not_found} ->
        {:error, :not_found}

      %Evaluation{error: nil} = evaluation ->
        {:ok, from_evaluation(evaluation), nil}

      %Evaluation{} = evaluation ->
        {:error, evaluation.error_message || to_string(evaluation.error)}
    end
  end

  defp listable?(aff), do: :list in AshFeatureFlags.Instance.runtime!(aff.instance).capabilities

  defp from_evaluation(%Evaluation{} = e) do
    variant = e.variant || "value"

    %Flag{
      key: e.key,
      enabled: e.reason != :disabled,
      kind: kind_of(e.value),
      variants: %{variant => e.value},
      default_variant: variant,
      off_variant: variant,
      version: e.version || 0,
      source: :remote,
      metadata: %{"evaluated_only" => true}
    }
  end

  defp kind_of(value) when is_boolean(value), do: :boolean
  defp kind_of(value) when is_binary(value), do: :string
  defp kind_of(value) when is_number(value), do: :number
  defp kind_of(_value), do: :json

  defp record(%Dashboard{resource: resource} = aff, key) do
    resource
    |> Ash.Query.for_read(read_action(resource), %{}, opts(aff))
    |> Ash.Query.filter(key == ^key)
    |> Ash.read_one()
    |> case do
      {:ok, nil} -> {:error, :not_found}
      {:ok, record} -> {:ok, record}
      {:error, error} -> {:error, message(error)}
    end
  end

  @doc """
  Runs one of the resource's input-less update actions (`:enable`, `:disable`,
  `:archive`, `:unarchive`) on the flag.
  """
  @spec run(Dashboard.t(), String.t(), :enable | :disable | :archive | :unarchive) ::
          {:ok, Flag.t()} | {:error, String.t()}
  def run(aff, key, action) when action in [:enable, :disable, :archive, :unarchive] do
    with :ok <- writable(aff),
         {:ok, record} <- record(aff, key) |> not_found(key) do
      record
      |> Ash.Changeset.for_update(action, %{}, opts(aff))
      |> Ash.update()
      |> case do
        {:ok, record} -> {:ok, Flag.from_record(record)}
        {:error, error} -> {:error, message(error)}
      end
    end
  end

  @doc "Destroys the flag with the resource's primary destroy action."
  @spec destroy(Dashboard.t(), String.t()) :: :ok | {:error, String.t()}
  def destroy(aff, key) do
    with :ok <- writable(aff),
         {:ok, record} <- record(aff, key) |> not_found(key) do
      action = Ash.Resource.Info.primary_action!(aff.resource, :destroy).name

      record
      |> Ash.Changeset.for_destroy(action, %{}, opts(aff))
      |> Ash.destroy()
      |> case do
        :ok -> :ok
        {:ok, _} -> :ok
        {:error, error} -> {:error, message(error)}
      end
    end
  end

  @doc """
  Reads one page of the flag's audit log, newest first. Returns the entries
  and whether there is a next page.
  """
  @spec audit(Dashboard.t(), String.t(), pos_integer(), pos_integer()) ::
          {:ok, [struct()], boolean()} | {:error, String.t()}
  def audit(aff, key, page, per_page \\ 20)

  def audit(%Dashboard{audit_resource: nil}, _key, _page, _per_page),
    do: {:error, "No audit resource is configured."}

  def audit(%Dashboard{audit_resource: audit} = aff, key, page, per_page) do
    audit
    |> Ash.Query.for_read(read_action(audit), %{}, opts(aff))
    |> Ash.Query.filter(flag_key == ^key)
    |> Ash.Query.sort(inserted_at: :desc, version: :desc)
    |> Ash.Query.offset((max(page, 1) - 1) * per_page)
    |> Ash.Query.limit(per_page + 1)
    |> Ash.read(page: false)
    |> case do
      {:ok, entries} -> {:ok, Enum.take(entries, per_page), length(entries) > per_page}
      {:error, error} -> {:error, message(error)}
    end
  end

  @doc """
  Evaluates a flag through the instance (cache, test overrides and telemetry
  included) for a context built from the preview form:

    * `"targeting_key"` - optional targeting key
    * `"attributes"` - a JSON object of attributes (may be blank)
    * `"as_actor"` - `"true"` to evaluate with the dashboard's actor
  """
  @spec evaluate(Dashboard.t(), String.t(), map()) :: {:ok, Evaluation.t()} | {:error, String.t()}
  def evaluate(%Dashboard{} = aff, key, params) do
    with {:ok, attributes} <- decode_attributes(params["attributes"]) do
      targeting_key = params["targeting_key"] |> blank_to_nil()
      actor = if params["as_actor"] == "true", do: aff.actor

      ctx =
        Context.new(
          targeting_key: targeting_key,
          actor: actor,
          tenant: aff.tenant,
          attributes: attributes
        )

      {:ok, Instance.evaluate(aff.instance, key, ctx)}
    end
  end

  defp decode_attributes(nil), do: {:ok, %{}}

  defp decode_attributes(text) do
    case String.trim(text) do
      "" ->
        {:ok, %{}}

      text ->
        case Jason.decode(text) do
          {:ok, %{} = map} ->
            {:ok, map}

          {:ok, _} ->
            {:error, "Attributes must be a JSON object, like {\"country\": \"NL\"}."}

          {:error, error} ->
            {:error, "Attributes are not valid JSON: " <> Exception.message(error)}
        end
    end
  end

  @doc "Options for Ash calls: the dashboard's actor and tenant."
  @spec opts(Dashboard.t()) :: keyword()
  def opts(%Dashboard{actor: actor, tenant: tenant}), do: [actor: actor, tenant: tenant]

  @doc "Formats an error for display."
  @spec message(term()) :: String.t()
  def message(%Ash.Error.Forbidden{}),
    do: "You are not allowed to do that (forbidden by the resource's policies)."

  def message(%{__exception__: true} = error) do
    case Ash.Error.to_error_class(error) do
      %Ash.Error.Forbidden{} = forbidden ->
        message(forbidden)

      %{errors: [_ | _] = errors} ->
        errors |> Enum.map(&Exception.message/1) |> Enum.uniq() |> Enum.join("; ")

      other ->
        Exception.message(other)
    end
  end

  def message(error) when is_binary(error), do: error
  def message(error), do: inspect(error)

  defp writable(%Dashboard{read_only?: true, read_only_reason: reason}),
    do: {:error, reason || "read-only"}

  defp writable(_), do: :ok

  defp not_found({:error, :not_found}, key), do: {:error, "Flag #{key} no longer exists."}
  defp not_found(other, _key), do: other

  defp read_action(resource), do: Ash.Resource.Info.primary_action!(resource, :read).name

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(text) do
    case String.trim(text) do
      "" -> nil
      text -> text
    end
  end
end
