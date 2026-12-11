defmodule AshFeatureFlags.Test.Providers do
  @moduledoc false
  # Helpers for the provider store tests: Req.Test stubs that record what the
  # provider received and answer with documented response shapes.

  import Plug.Conn

  @doc "Sends `data` as a JSON response with `status` and extra headers."
  def json(conn, status, data, headers \\ []) do
    conn
    |> then(fn conn ->
      Enum.reduce(headers, conn, fn {k, v}, c -> put_resp_header(c, k, v) end)
    end)
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(data))
  end

  @doc "Sends a raw body (for malformed JSON tests)."
  def raw(conn, status, body, content_type \\ "application/json") do
    conn
    |> put_resp_content_type(content_type)
    |> send_resp(status, body)
  end

  @doc """
  What the stub received: method, path, query params, headers and the decoded
  JSON body (read from the raw body, so it works for REPORT too).
  """
  def request_info(conn) do
    body = raw_json(conn)

    %{
      method: conn.method,
      path: conn.request_path,
      query: Plug.Conn.Query.decode(conn.query_string),
      headers: Map.new(conn.req_headers),
      body: body
    }
  end

  defp raw_json(conn) do
    case conn |> Req.Test.raw_body() |> IO.iodata_to_binary() do
      "" -> nil
      body -> Jason.decode!(body)
    end
  end

  @doc """
  Stubs `name` with `fun.(conn, info)` and forwards every request's info to
  the calling (test) process as `{:provider_request, name, info}`.
  """
  def stub(name, fun) do
    test = self()

    Req.Test.stub(name, fn conn ->
      info = request_info(conn)
      send(test, {:provider_request, name, info})
      fun.(conn, info)
    end)
  end

  @doc """
  A stub whose responses come from an Agent, so a test can change what the
  "provider" answers while pollers run. The agent holds
  `fn conn, info -> conn end`.
  """
  def mutable_stub(name, fun) do
    {:ok, agent} = Agent.start_link(fn -> fun end)
    stub(name, fn conn, info -> Agent.get(agent, & &1).(conn, info) end)
    agent
  end

  def set_response(agent, fun), do: Agent.update(agent, fn _ -> fun end)

  @doc "Drains `{:provider_request, name, _}` messages and returns how many there were."
  def count_requests(name) do
    receive do
      {:provider_request, ^name, _} -> 1 + count_requests(name)
    after
      0 -> 0
    end
  end
end

defmodule AshFeatureFlags.Test.ProvidersStaticStore do
  @moduledoc false
  # A read-only local-evaluation store with fixed flags, for Composite tests.
  @behaviour AshFeatureFlags.Store

  alias AshFeatureFlags.Flag

  @impl true
  def init(opts) do
    case Keyword.get(opts, :fail) do
      nil -> {:ok, %{flags: Enum.map(Keyword.get(opts, :flags, []), &Flag.new/1), fail: false}}
      _ -> {:ok, %{flags: [], fail: true}}
    end
  end

  @impl true
  def capabilities(_), do: [:list, :local_evaluation]

  @impl true
  def list_flags(%{fail: true}, _ctx), do: {:error, :boom}
  def list_flags(%{flags: flags}, _ctx), do: {:ok, flags}

  @impl true
  def children(_state, _instance), do: [{Agent, fn -> :static_store_child end}]
end
