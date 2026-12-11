defmodule AshFeatureFlags.Test.WebSSEClient do
  @moduledoc false
  # A minimal SSE reader over a raw TCP socket (HTTP/1.1, chunked transfer
  # encoding), for tests against a real Bandit server. Closing the stream
  # really closes the connection, which is what the server-side disconnect
  # tests need.

  import ExUnit.Assertions

  @doc "Starts Bandit on a free loopback port serving `plug`. Returns the base URL."
  def start_server(plug) do
    pid =
      ExUnit.Callbacks.start_supervised!(
        {Bandit,
         plug: plug,
         ip: :loopback,
         port: 0,
         startup_log: false,
         thousand_island_options: [shutdown_timeout: 100]}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{port}"
  end

  @doc """
  Opens a stream with a GET request. Returns `%{socket, status, headers, buffer}`;
  for a non-streaming response `body` holds the whole body.
  """
  def open(url, headers \\ []) do
    %URI{host: host, port: port, path: path, query: query} = URI.parse(url)

    {:ok, socket} =
      :gen_tcp.connect(String.to_charlist(host), port, [:binary, active: false, packet: :raw])

    target = (path || "/") <> if(query, do: "?" <> query, else: "")
    extra = Enum.map(headers, fn {k, v} -> [k, ": ", v, "\r\n"] end)

    :ok =
      :gen_tcp.send(socket, [
        "GET ",
        target,
        " HTTP/1.1\r\nhost: ",
        host,
        "\r\naccept: text/event-stream\r\n",
        extra,
        "\r\n"
      ])

    {status, resp_headers, rest} = read_head(socket, "")

    stream = %{
      socket: socket,
      status: status,
      headers: resp_headers,
      raw: rest,
      buffer: "",
      done: false
    }

    if resp_headers["transfer-encoding"] == "chunked" do
      stream
    else
      length = String.to_integer(resp_headers["content-length"] || "0")
      Map.put(stream, :body, read_exact(socket, rest, length))
    end
  end

  defp read_head(socket, acc) do
    case String.split(acc, "\r\n\r\n", parts: 2) do
      [head, rest] ->
        [status_line | lines] = String.split(head, "\r\n")
        [_, code | _] = String.split(status_line, " ")

        headers =
          Map.new(lines, fn line ->
            [k, v] = String.split(line, ":", parts: 2)
            {String.downcase(k), String.trim(v)}
          end)

        {String.to_integer(code), headers, rest}

      [_] ->
        {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
        read_head(socket, acc <> data)
    end
  end

  defp read_exact(_socket, acc, length) when byte_size(acc) >= length,
    do: binary_part(acc, 0, length)

  defp read_exact(socket, acc, length) do
    {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
    read_exact(socket, acc <> data, length)
  end

  @doc """
  Receives the next block (event or comment). Returns `{block, stream}` where
  block is a map of fields (`"event"`, `"id"`, `"data"` decoded as JSON when
  possible, `"retry"`, `:comment`), or `{:end, stream}` when the server ended
  the response.
  """
  def next(stream, timeout \\ 5_000) do
    case String.split(stream.buffer, "\n\n", parts: 2) do
      [block, rest] ->
        {parse(block), %{stream | buffer: rest}}

      [_incomplete] ->
        if stream.done do
          {:end, stream}
        else
          case decode_chunks(stream) do
            {:more, stream} ->
              case :gen_tcp.recv(stream.socket, 0, timeout) do
                {:ok, data} ->
                  next(%{stream | raw: stream.raw <> data}, timeout)

                {:error, :closed} ->
                  {:end, %{stream | done: true}}

                {:error, :timeout} ->
                  flunk("no SSE data within #{timeout}ms; buffer: #{inspect(stream.buffer)}")
              end

            {:progress, stream} ->
              next(stream, timeout)
          end
        end
    end
  end

  # Moves complete chunks from `raw` into `buffer`.
  defp decode_chunks(stream, progress? \\ false) do
    case String.split(stream.raw, "\r\n", parts: 2) do
      [size_line, rest] ->
        size = size_line |> String.split(";") |> hd() |> String.to_integer(16)

        cond do
          size == 0 ->
            {:progress, %{stream | done: true, raw: ""}}

          byte_size(rest) >= size + 2 ->
            <<data::binary-size(^size), "\r\n", rest::binary>> = rest
            decode_chunks(%{stream | raw: rest, buffer: stream.buffer <> data}, true)

          true ->
            if progress?, do: {:progress, stream}, else: {:more, stream}
        end

      [_] ->
        if progress?, do: {:progress, stream}, else: {:more, stream}
    end
  end

  @doc "Receives the next event, skipping comments and blocks without data."
  def next_event(stream, timeout \\ 5_000) do
    case next(stream, timeout) do
      {%{"data" => _} = event, stream} -> {event, stream}
      {:end, stream} -> {:end, stream}
      {_other, stream} -> next_event(stream, timeout)
    end
  end

  @doc "Asserts that no event (other than comments) arrives within `timeout`."
  def refute_event(stream, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_refute(stream, deadline)
  end

  defp do_refute(stream, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    case String.split(stream.buffer, "\n\n", parts: 2) do
      [block, rest] ->
        parsed = parse(block)
        if Map.has_key?(parsed, "data"), do: flunk("unexpected SSE event: #{inspect(parsed)}")
        do_refute(%{stream | buffer: rest}, deadline)

      [_] when remaining <= 0 ->
        stream

      [_] ->
        case decode_chunks(stream) do
          {:progress, stream} ->
            do_refute(stream, deadline)

          {:more, stream} ->
            case :gen_tcp.recv(stream.socket, 0, remaining) do
              {:ok, data} -> do_refute(%{stream | raw: stream.raw <> data}, deadline)
              {:error, :timeout} -> stream
              {:error, :closed} -> flunk("the stream was closed")
            end
        end
    end
  end

  @doc "Closes the connection."
  def close(stream), do: :gen_tcp.close(stream.socket)

  defp parse(block) do
    block
    |> String.split("\n")
    |> Enum.reduce(%{}, fn
      ":" <> comment, acc ->
        Map.put(acc, :comment, String.trim(comment))

      line, acc ->
        case String.split(line, ":", parts: 2) do
          [field, value] ->
            value = String.trim_leading(value, " ")
            Map.update(acc, field, value, &(&1 <> "\n" <> value))

          [field] ->
            Map.put(acc, field, "")
        end
    end)
    |> decode_data()
  end

  defp decode_data(%{"data" => data} = map) do
    case Jason.decode(data) do
      {:ok, decoded} -> %{map | "data" => decoded}
      _ -> map
    end
  end

  defp decode_data(map), do: map
end
