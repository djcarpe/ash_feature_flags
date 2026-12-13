defmodule AshFeatureFlags.Store.Composite do
  @moduledoc """
  Combines an ordered list of stores: for every flag, the first store that has
  it wins.

  A typical use is local overrides in front of a provider, with static
  defaults behind it:

      use AshFeatureFlags,
        otp_app: :my_app,
        store: {AshFeatureFlags.Store.Composite,
                stores: [
                  {AshFeatureFlags.Store.Ash, resource: MyApp.FeatureFlags.Flag},
                  {AshFeatureFlags.Store.LaunchDarkly, client_side_id: "...", poll_interval: 30_000},
                  {AshFeatureFlags.Store.Memory, flags: [%{key: "new_checkout", enabled: false}]}
                ]}

  Behaviour:

    * Capabilities are the union of the sub-stores' capabilities. When any
      sub-store evaluates remotely, the composite is a remote-evaluation store:
      `evaluate_all/2` asks every store (remote stores through their
      `evaluate_all/2`, definition stores by evaluating their flags locally)
      and merges the results in order, so a flag from an earlier store shadows
      the same key in later stores. `:flag_not_found` results never shadow.
      Otherwise it is a local-evaluation store and the instance evaluates the
      definitions.
    * If any sub-store advertises `:actor_authorization`, the instance bypasses
      caching for the entire composite result, including remote evaluations.
      This also applies to nested composites, because capabilities are merged
      recursively. Authorization-independent composites retain normal caching.
    * `fetch_flag/3` returns the first definition found; `list_flags/2` is the
      union, first store wins per key.
    * A failing sub-store is skipped (and logged); the call only fails when
      every sub-store fails. `fetch_flag/3` returns the failure when no store
      has the flag and one of them failed, so a transient failure is never
      cached as "not found".
    * Writes (`put_flag/3`, `delete_flag/3`) go to the first store with the
      `:write` capability.
    * `children/2` starts the children of every sub-store (their ids are
      prefixed with the store's position, so two stores of the same kind do
      not clash; note that two `Store.Memory` stores in one instance would
      share a table and are not supported).

  Options:

    * `:stores` (required) - list of `{store_module, opts}` or modules, in
      priority order.
  """

  @behaviour AshFeatureFlags.Store

  require Logger
  alias AshFeatureFlags.{Context, Evaluation, Evaluator, Store}

  @impl true
  def init(opts) do
    instance = Keyword.get(opts, :instance)

    case Keyword.get(opts, :stores) do
      [_ | _] = stores ->
        stores
        |> Enum.map(&Store.normalize/1)
        |> Enum.reduce_while({:ok, []}, fn {mod, store_opts}, {:ok, acc} ->
          Code.ensure_loaded!(mod)

          case mod.init(Keyword.put(store_opts, :instance, instance)) do
            {:ok, state} -> {:cont, {:ok, [{mod, state, mod.capabilities(state)} | acc]}}
            {:error, error} -> {:halt, {:error, error}}
          end
        end)
        |> case do
          {:ok, stores} -> {:ok, %{instance: instance, stores: Enum.reverse(stores)}}
          error -> error
        end

      _ ->
        {:error, ArgumentError.exception("#{inspect(__MODULE__)} needs a non-empty :stores list")}
    end
  end

  @impl true
  def capabilities(%{stores: stores}) do
    caps = stores |> Enum.flat_map(fn {_, _, caps} -> caps end) |> Enum.uniq()

    if :remote_evaluation in caps do
      Enum.uniq([:remote_evaluation | caps -- [:local_evaluation]])
    else
      caps
    end
  end

  @impl true
  def children(%{stores: stores}, instance) do
    stores
    |> Enum.with_index()
    |> Enum.flat_map(fn {{mod, state, _}, index} ->
      if function_exported?(mod, :children, 2) do
        for spec <- mod.children(state, instance) do
          %{id: id} = base = Supervisor.child_spec(spec, [])
          %{base | id: {__MODULE__, index, id}}
        end
      else
        []
      end
    end)
  end

  @impl true
  def fetch_flag(%{stores: stores}, key, ctx) do
    stores
    |> Enum.reduce_while(:none, fn {mod, state, _caps}, acc ->
      case safe(mod, :fetch, fn -> fetch_from(mod, state, key, ctx) end) do
        {:ok, flag} -> {:halt, {:ok, flag}}
        {:error, :not_found} -> {:cont, acc}
        {:error, error} -> {:cont, if(acc == :none, do: {:error, error}, else: acc)}
      end
    end)
    |> case do
      :none -> {:error, :not_found}
      result -> result
    end
  end

  @impl true
  def list_flags(%{stores: stores}, ctx) do
    results =
      Enum.map(stores, fn {mod, state, _} ->
        safe(mod, :list, fn -> mod.list_flags(state, ctx) end)
      end)

    case Enum.filter(results, &match?({:ok, _}, &1)) do
      [] ->
        hd(results)

      oks ->
        flags =
          oks
          |> Enum.reverse()
          |> Enum.reduce(%{}, fn {:ok, flags}, acc ->
            Map.merge(acc, Map.new(flags, &{&1.key, &1}))
          end)
          |> Map.values()
          |> Enum.sort_by(& &1.key)

        {:ok, flags}
    end
  end

  @impl true
  def evaluate_all(%{stores: stores}, %Context{} = ctx) do
    results =
      Enum.map(stores, fn {mod, state, caps} ->
        safe(mod, :evaluate_all, fn -> evaluations(mod, state, caps, ctx) end)
      end)

    case Enum.filter(results, &match?({:ok, _}, &1)) do
      [] ->
        hd(results)

      oks ->
        merged =
          oks
          |> Enum.reverse()
          |> Enum.reduce(%{}, fn {:ok, evaluations}, acc ->
            found = Map.reject(evaluations, fn {_k, e} -> e.error == :flag_not_found end)
            Map.merge(acc, found)
          end)

        {:ok, merged}
    end
  end

  @impl true
  def put_flag(state, attrs, opts) do
    case writable(state) do
      {mod, store_state} -> mod.put_flag(store_state, attrs, opts)
      nil -> {:error, :read_only}
    end
  end

  @impl true
  def delete_flag(state, key, opts) do
    case writable(state) do
      {mod, store_state} -> mod.delete_flag(store_state, key, opts)
      nil -> {:error, :read_only}
    end
  end

  defp writable(%{stores: stores}) do
    Enum.find_value(stores, fn {mod, state, caps} -> if :write in caps, do: {mod, state} end)
  end

  defp fetch_from(mod, state, key, ctx) do
    if function_exported?(mod, :fetch_flag, 3) do
      mod.fetch_flag(state, key, ctx)
    else
      with {:ok, flags} <- mod.list_flags(state, ctx) do
        case Enum.find(flags, &(&1.key == key)) do
          nil -> {:error, :not_found}
          flag -> {:ok, flag}
        end
      end
    end
  end

  defp evaluations(mod, state, caps, ctx) do
    if :remote_evaluation in caps do
      mod.evaluate_all(state, ctx)
    else
      with {:ok, flags} <- mod.list_flags(state, ctx) do
        {:ok,
         flags
         |> Enum.reject(& &1.archived)
         |> Map.new(fn flag -> {flag.key, %Evaluation{} = Evaluator.evaluate(flag, ctx)} end)}
      end
    end
  end

  defp safe(mod, op, fun) do
    case fun.() do
      {:error, :not_found} = not_found ->
        not_found

      {:error, error} = result ->
        Logger.warning(
          "[ash_feature_flags] composite store #{inspect(mod)} #{op} failed: #{format(error)}"
        )

        result

      other ->
        other
    end
  rescue
    exception ->
      Logger.warning(
        "[ash_feature_flags] composite store #{inspect(mod)} #{op} raised: #{Exception.message(exception)}"
      )

      {:error, exception}
  end

  defp format(%{__exception__: true} = e), do: Exception.message(e)
  defp format(other), do: inspect(other)
end
