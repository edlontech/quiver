defmodule Quiver.Pool.HTTP3.Connection do
  @moduledoc """
  gen_state_machine process owning a single HTTP/3 connection via `:quic_h3`.

  Translates `{:quic_h3, _, _}` events into caller replies. Supports
  buffered request/response, response streaming, request body streaming,
  and GOAWAY-driven connection draining.

  State machine:

      :connecting -> :connected -> :draining

  The worker transitions to `:draining` on receiving a peer-initiated
  `{:quic_h3, _, {:goaway, GoawayId}}` or self-initiated
  `{:quic_h3, _, {:goaway_sent, GoawayId}}` event. While draining, in-flight
  requests with `stream_id < goaway_id` continue to completion; everything
  else fails with `Quiver.Error.H3GoAway`. New `:forward_request` /
  `:forward_stream` messages are refused. The worker stops `:normal` on the
  first drain-idle tick (every 100ms) that finds no requests left, so
  forwards racing the drain are still rejected instead of lost.

  Note: request body streaming uses `{:stream_chunk, sid, chunk}` and
  `{:stream_end, sid}` info messages, whereas the HTTP/2 sibling uses
  different naming. Aligning the two is tracked separately.
  """

  use GenStateMachine, callback_mode: [:state_functions, :state_enter]

  @dialyzer {:nowarn_function,
             [
               init: 1,
               start_connect_attempt: 1,
               cleanup_attempt: 1,
               emit_early_outcome: 1
             ]}

  alias Quiver.Conn.HTTP3, as: ConnHTTP3
  alias Quiver.Error.H3GoAway
  alias Quiver.Error.H3StreamError
  alias Quiver.Error.QUICHandshakeFailed
  alias Quiver.Error.QUICTransportError
  alias Quiver.HTTP3.Channel
  alias Quiver.Pool.HTTP3.SessionTicket
  alias Quiver.Response
  alias Quiver.Telemetry

  defstruct [
    :h3_conn,
    :h3_conn_mon,
    :quic_conn,
    :origin,
    :config,
    :pool_pid,
    :handshake_start,
    :connect_h3_opts,
    :session_ticket,
    goaway_id: nil,
    peer_max_streams: 100,
    stream_idle_timeout: 30_000,
    connect_candidates: [],
    requests: %{},
    monitors: %{},
    stream_to_ref: %{},
    stream_tasks: %{},
    pending_during_connect: [],
    early_capable: false,
    replay_queue: []
  ]

  @default_stream_idle_timeout 30_000

  @type origin :: {atom(), String.t(), :inet.port_number()}

  @type t :: %__MODULE__{
          h3_conn: pid() | nil,
          h3_conn_mon: reference() | nil,
          quic_conn: pid() | nil,
          origin: origin(),
          config: keyword(),
          pool_pid: pid() | nil,
          handshake_start: integer() | nil,
          connect_h3_opts: map() | nil,
          session_ticket: binary() | nil,
          goaway_id: non_neg_integer() | nil,
          peer_max_streams: non_neg_integer(),
          stream_idle_timeout: non_neg_integer(),
          connect_candidates: [:inet.ip_address() | String.t()],
          requests: map(),
          monitors: map(),
          stream_to_ref: map(),
          stream_tasks: map(),
          pending_during_connect: [tuple()],
          early_capable: boolean(),
          replay_queue: [tuple()]
        }

  @doc false
  def child_spec(opts),
    do: %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :temporary
    }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenStateMachine.start_link(__MODULE__, opts)

  @doc """
  Returns the peer's advertised concurrent stream limit once the connection
  has reached `:connected`. Returns `0` while still handshaking.
  """
  @spec max_streams(pid()) :: non_neg_integer()
  def max_streams(pid), do: GenStateMachine.call(pid, :max_streams)

  @doc false
  @spec get_h3_conn(pid()) :: pid() | nil
  def get_h3_conn(pid), do: GenStateMachine.call(pid, :get_h3_conn)

  @impl true
  def init(opts) do
    {_scheme, host, _port} = origin = Keyword.fetch!(opts, :origin)
    config = Keyword.get(opts, :config, [])
    pool_pid = Keyword.get(opts, :pool_pid)
    ticket = Keyword.get(opts, :session_ticket)

    handshake_start = System.monotonic_time()
    emit_start(origin, pool_pid)

    # The Happy Eyeballs winner is handed off only after the handshake. A ticket
    # needs a direct dial so the worker can write while 0-RTT keys are live.
    candidates =
      Keyword.get_lazy(opts, :connect_candidates, fn ->
        if ticket, do: ConnHTTP3.resolve_candidates(host), else: [host]
      end)

    data = %__MODULE__{
      origin: origin,
      config: config,
      pool_pid: pool_pid,
      handshake_start: handshake_start,
      stream_idle_timeout:
        Keyword.get(config, :stream_idle_timeout, @default_stream_idle_timeout),
      session_ticket: ticket,
      connect_h3_opts: build_h3_opts(config, ticket, host),
      connect_candidates: candidates
    }

    # Racing addresses can block until a handshake completes. Release the pool
    # and its supervisor before dialing.
    if ticket do
      case start_connect_attempt(data) do
        {:connecting, data, actions} ->
          {:ok, :connecting, data, actions}

        {:error, reason} ->
          emit_exception(origin, reason, handshake_start)
          {:stop, QUICHandshakeFailed.exception(origin: origin, reason: reason)}
      end
    else
      {:ok, :connecting, data, [{:next_event, :internal, :dial}]}
    end
  end

  # Dial the next candidate. Returns `{:connecting, data, actions}` on a started
  # attempt (with the per-attempt connect timeout armed) or `{:error, reason}` once
  # every candidate has been exhausted.
  defp start_connect_attempt(%{connect_candidates: []}), do: {:error, :nxdomain}

  defp start_connect_attempt(%{connect_candidates: [target | rest]} = data) do
    {_scheme, _host, port} = data.origin

    case :quic_h3.connect(target, port, data.connect_h3_opts) do
      {:ok, h3_conn} ->
        mon = Process.monitor(h3_conn)
        quic_conn = :quic_h3.get_quic_conn(h3_conn)

        data = %{
          data
          | h3_conn: h3_conn,
            h3_conn_mon: mon,
            quic_conn: quic_conn,
            connect_candidates: rest,
            early_capable: data.session_ticket != nil and :quic.has_early_keys(quic_conn)
        }

        {:connecting, data,
         [{:state_timeout, attempt_timeout(data.config, rest), :connect_timeout}]}

      {:error, reason} when rest == [] ->
        {:error, reason}

      {:error, _reason} ->
        start_connect_attempt(%{data | connect_candidates: rest})
    end
  end

  defp attempt_timeout(config, [] = _remaining), do: connect_timeout(config)

  defp attempt_timeout(config, _remaining),
    do: min(connect_timeout(config), ConnHTTP3.connect_probe_timeout())

  # Tear down the current attempt and dial the next candidate. When none remain,
  # fail the queued callers and stop normally.
  #
  # Requests already opened on the dying connection (0-RTT early requests sent
  # while still :connecting) would otherwise be stranded: their streams live on
  # the now-dead connection and are never re-sent. Harvest their replay specs so
  # they ride the next candidate (drained on :connected), or fail their callers
  # when no candidate remains.
  defp retry_or_fail(data, reason) do
    cleanup_attempt(data)
    {data, harvested} = harvest_inflight_requests(data)

    data = %{
      data
      | h3_conn: nil,
        h3_conn_mon: nil,
        quic_conn: nil,
        replay_queue: data.replay_queue ++ harvested
    }

    case start_connect_attempt(data) do
      {:connecting, data, actions} ->
        {:keep_state, data, actions}

      {:error, _} ->
        err = QUICHandshakeFailed.exception(origin: data.origin, reason: reason)
        emit_exception(data.origin, reason, data.handshake_start)
        fail_pending(data, err)
        fail_replay_queue(data, err)
        {:stop, :normal, data}
    end
  end

  # During :connecting only early requests are tracked (regular requests open in
  # :connected), and every early request carries a `:spec`. Reclaim those specs
  # for replay and drop the defunct stream bookkeeping tied to the dead connection.
  defp harvest_inflight_requests(data) do
    specs =
      data.requests
      |> Map.values()
      |> Enum.flat_map(fn req ->
        case Map.get(req, :spec) do
          nil -> []
          spec -> [spec]
        end
      end)

    Enum.each(data.requests, fn {ref, req} ->
      Process.demonitor(req.monitor, [:flush])

      case Map.get(data.stream_tasks, ref) do
        nil -> :ok
        pid -> kill_stream_task(pid)
      end
    end)

    data = %{data | requests: %{}, monitors: %{}, stream_to_ref: %{}, stream_tasks: %{}}
    {data, specs}
  end

  defp fail_replay_queue(data, err) do
    Enum.each(data.replay_queue, fn {_method, _path, _headers, _body, from, _timeout} ->
      GenStateMachine.reply(from, {:error, err})
    end)
  end

  defp cleanup_attempt(%{h3_conn: nil}), do: :ok

  defp cleanup_attempt(%{h3_conn: h3_conn, h3_conn_mon: mon}) do
    if mon, do: Process.demonitor(mon, [:flush])
    _ = :quic_h3.close(h3_conn)
    :ok
  end

  defp connect_timeout(config), do: Keyword.get(config, :connect_timeout, 5_000)

  @impl true
  def terminate(_reason, state, %{quic_conn: conn, origin: origin})
      when state in [:connected, :draining] and is_pid(conn) do
    # get_stats/1 waits indefinitely. Never let a stalled transport block shutdown.
    task = Task.async(fn -> transport_stats(conn) end)

    case Task.yield(task, 100) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, stats}} ->
        :telemetry.execute(
          Telemetry.connection_http3_event_prefix() ++ [:stats],
          Map.take(stats, [:bytes_sent, :packets_lost, :bytes_lost]),
          %{origin: origin}
        )

      _ ->
        :ok
    end
  end

  def terminate(_reason, _state, _data), do: :ok

  defp transport_stats(conn) do
    :quic.get_stats(conn)
  catch
    :exit, _ -> {:error, :closed}
  end

  defp emit_start(origin, pool_pid) do
    :telemetry.execute(
      [:quiver, :connection, :http3, :start],
      %{system_time: System.system_time()},
      %{origin: origin, pool_pid: pool_pid}
    )
  end

  defp emit_stop(data) do
    duration = System.monotonic_time() - data.handshake_start

    :telemetry.execute(
      [:quiver, :connection, :http3, :stop],
      %{duration: duration},
      %{origin: data.origin, peer_max_streams: data.peer_max_streams}
    )
  end

  defp emit_exception(origin, reason, handshake_start) do
    duration = System.monotonic_time() - handshake_start

    :telemetry.execute(
      [:quiver, :connection, :http3, :exception],
      %{duration: duration},
      %{origin: origin, reason: reason, kind: :error}
    )
  end

  defp emit_draining(data, goaway_id) do
    :telemetry.execute(
      [:quiver, :connection, :http3, :draining],
      %{system_time: System.system_time()},
      %{origin: data.origin, last_stream_id: goaway_id, error_code: nil}
    )
  end

  defp build_h3_opts(config, ticket, host) do
    base = %{
      sync: false,
      alpn: [<<"h3">>],
      verify: Keyword.get(config, :verify, :verify_peer)
    }

    base
    |> maybe_put(:cacerts, Keyword.get(config, :cacerts))
    |> maybe_put(:settings, Keyword.get(config, :h3_settings))
    |> Map.put(:quic_opts, maybe_put_ticket(ConnHTTP3.build_quic_opts(config, host), ticket))
    |> maybe_put_datagram(Keyword.get(config, :h3_datagram_enabled, true))
  end

  defp maybe_put_ticket(opts, nil), do: opts
  defp maybe_put_ticket(opts, ticket), do: Map.put(opts, :session_ticket, ticket)

  defp maybe_put(map, _k, nil), do: map
  defp maybe_put(map, _k, :default), do: map
  defp maybe_put(map, _k, v) when is_map(v) and map_size(v) == 0, do: map
  defp maybe_put(map, k, v), do: Map.put(map, k, v)

  defp maybe_put_datagram(map, true), do: Map.put(map, :h3_datagram_enabled, true)
  defp maybe_put_datagram(map, _), do: map

  # -- :connecting state --

  def connecting(:enter, _old, _data), do: :keep_state_and_data

  def connecting(:internal, :dial, data) do
    case start_connect_attempt(data) do
      {:connecting, data, actions} ->
        {:keep_state, data, actions}

      {:error, reason} ->
        emit_exception(data.origin, reason, data.handshake_start)
        error = QUICHandshakeFailed.exception(origin: data.origin, reason: reason)
        if data.pool_pid, do: send(data.pool_pid, {:connection_failed, self(), error})
        {:stop, :normal, data}
    end
  end

  def connecting(:info, {:quic_h3, h3_conn, :connected}, %{h3_conn: h3_conn} = data) do
    fallback = Keyword.get(data.config, :initial_max_streams, 100)
    peer = ConnHTTP3.query_peer_max_streams(h3_conn, fallback)
    data = emit_early_outcome(data)
    Enum.each(Enum.reverse(data.pending_during_connect), &send(self(), &1))
    data = drain_replay_queue(%{data | peer_max_streams: peer, pending_during_connect: []})
    {:next_state, :connected, data}
  end

  def connecting(:state_timeout, :connect_timeout, data) do
    retry_or_fail(data, :connect_timeout)
  end

  def connecting(:info, {:quic_h3, h3_conn, :closed}, %{h3_conn: h3_conn} = data) do
    retry_or_fail(data, :closed)
  end

  def connecting(:info, {:quic_h3, h3_conn, {:error, code, reason}}, %{h3_conn: h3_conn} = data) do
    retry_or_fail(data, {:error, code, reason})
  end

  def connecting({:call, from}, :max_streams, _data) do
    {:keep_state_and_data, [{:reply, from, 0}]}
  end

  def connecting({:call, from}, :get_h3_conn, %{h3_conn: pid}) do
    {:keep_state_and_data, [{:reply, from, pid}]}
  end

  def connecting(:info, {:forward_request, _from, _m, _p, _h, _b, _t} = msg, data) do
    {:keep_state, %{data | pending_during_connect: [msg | data.pending_during_connect]}}
  end

  def connecting(
        :info,
        {:forward_early_request, from, method, path, headers, body, timeout},
        data
      ) do
    if data.early_capable do
      open_early_request(data, from, method, path, headers, body, timeout)
    else
      msg = {:forward_request, from, method, path, headers, body, timeout}
      {:keep_state, %{data | pending_during_connect: [msg | data.pending_during_connect]}}
    end
  end

  def connecting(:info, {:forward_stream, _from, _m, _p, _h, _b, _t} = msg, data) do
    {:keep_state, %{data | pending_during_connect: [msg | data.pending_during_connect]}}
  end

  def connecting(:info, {:forward_open_channel, _from, _m, _p, _h, _co} = msg, data) do
    {:keep_state, %{data | pending_during_connect: [msg | data.pending_during_connect]}}
  end

  def connecting(:info, {:DOWN, mon, :process, _, reason}, %{h3_conn_mon: mon} = data) do
    retry_or_fail(data, reason)
  end

  def connecting(
        :info,
        {:quic_h3, h3_conn, {:session_ticket, ticket}},
        %{h3_conn: h3_conn} = data
      ) do
    notify_pool(data, {:session_ticket, ticket})
    emit_ticket_received(data, ticket)
    :keep_state_and_data
  end

  def connecting(
        :info,
        {:quic_h3, h3_conn, {:early_data_rejected, sids}},
        %{h3_conn: h3_conn} = data
      ) do
    {:keep_state, handle_early_data_rejected(data, sids)}
  end

  # Safety net for the QUIC owner-transfer race: raw QUIC events that landed in our
  # mailbox during the brief window before the H3 process became the connection owner
  # (e.g. the server's control/QPACK SETTINGS streams) are forwarded on so the
  # handshake converges instead of stalling in `h3_connecting`.
  def connecting(:info, {:quic, quic_conn, _} = msg, %{quic_conn: quic_conn, h3_conn: h3_conn})
      when is_pid(h3_conn) do
    send(h3_conn, msg)
    :keep_state_and_data
  end

  def connecting(:info, {:quic_h3, _, _}, _data), do: :keep_state_and_data
  def connecting(:info, _other, _data), do: :keep_state_and_data

  # -- :connected state --

  def connected(:enter, :connecting, data) do
    emit_stop(data)

    if data.pool_pid do
      send(data.pool_pid, {:connection_ready, self(), data.peer_max_streams})
    end

    :keep_state_and_data
  end

  def connected(:enter, _old, _data), do: :keep_state_and_data

  def connected({:call, from}, :max_streams, %{peer_max_streams: n}) do
    {:keep_state_and_data, [{:reply, from, n}]}
  end

  def connected({:call, from}, :get_h3_conn, %{h3_conn: pid}) do
    {:keep_state_and_data, [{:reply, from, pid}]}
  end

  def connected(:info, {:forward_request, from, method, path, headers, body, _timeout}, data) do
    open_buffered_request(data, from, method, path, headers, body)
  end

  def connected(
        :info,
        {:forward_early_request, from, method, path, headers, body, _timeout},
        data
      ) do
    open_buffered_request(data, from, method, path, headers, body)
  end

  def connected(:info, {:forward_stream, from, method, path, headers, body, timeout}, data) do
    open_streaming_request(data, from, method, path, headers, body, timeout)
  end

  def connected(:info, {:forward_open_channel, from, method, path, headers, channel_opts}, data) do
    open_channel_request(data, from, method, path, headers, channel_opts)
  end

  def connected(:info, msg, data), do: dispatch_runtime(msg, data)

  # -- :draining state --

  @drain_grace_ms 100

  def draining(:enter, _old, data) do
    if data.pool_pid, do: send(data.pool_pid, {:connection_draining, self()})
    {:keep_state_and_data, [{:state_timeout, @drain_grace_ms, :drain_idle}]}
  end

  def draining(:state_timeout, :drain_idle, data) do
    if map_size(data.requests) == 0 do
      {:stop, :normal, data}
    else
      {:keep_state_and_data, [{:state_timeout, @drain_grace_ms, :drain_idle}]}
    end
  end

  def draining({:call, from}, :max_streams, _data) do
    {:keep_state_and_data, [{:reply, from, 0}]}
  end

  def draining({:call, from}, :get_h3_conn, %{h3_conn: pid}) do
    {:keep_state_and_data, [{:reply, from, pid}]}
  end

  def draining(:info, {:forward_request, from, _m, _p, _h, _b, _t}, data) do
    reject_with_goaway(data, from)
    :keep_state_and_data
  end

  def draining(:info, {:forward_early_request, from, _m, _p, _h, _b, _t}, data) do
    reject_with_goaway(data, from)
    :keep_state_and_data
  end

  def draining(:info, {:forward_stream, from, _m, _p, _h, _b, _t}, data) do
    reject_with_goaway(data, from)
    :keep_state_and_data
  end

  def draining(:info, {:forward_open_channel, from, _m, _p, _h, _co}, data) do
    reject_with_goaway(data, from)
    :keep_state_and_data
  end

  def draining(:info, msg, data), do: dispatch_runtime(msg, data)

  # -- shared runtime dispatch --

  defp dispatch_runtime(msg, data) do
    case dispatch_event(msg, data) do
      :unhandled -> :keep_state_and_data
      result -> result
    end
  end

  defp dispatch_event({:demand, ref, consumer_pid}, data),
    do: handle_demand(data, ref, consumer_pid)

  defp dispatch_event({:cancel_stream, ref, _consumer_pid}, data),
    do: handle_cancel_stream(data, ref)

  defp dispatch_event({:stream_idle_timeout, ref}, data),
    do: handle_idle_timeout(data, ref)

  defp dispatch_event({:stream_chunk, sid, chunk}, data),
    do: handle_stream_chunk(data, sid, chunk)

  defp dispatch_event({:stream_end, sid}, data),
    do: handle_stream_end(data, sid)

  defp dispatch_event({:stream_chunk_error, sid, reason}, data),
    do: handle_stream_chunk_error(data, sid, reason)

  defp dispatch_event(
         {:quic_h3, h3_conn, {:response, sid, status, headers}},
         %{h3_conn: h3_conn} = data
       ),
       do: handle_response(data, sid, status, headers)

  defp dispatch_event(
         {:quic_h3, h3_conn, {:data, sid, chunk, false}},
         %{h3_conn: h3_conn} = data
       ),
       do: handle_data_chunk(data, sid, chunk)

  defp dispatch_event({:quic_h3, h3_conn, {:data, sid, chunk, true}}, %{h3_conn: h3_conn} = data),
    do: handle_data_final(data, sid, chunk)

  defp dispatch_event(
         {:quic_h3, h3_conn, {:trailers, sid, trailers}},
         %{h3_conn: h3_conn} = data
       ),
       do: handle_trailers(data, sid, trailers)

  defp dispatch_event(
         {:quic_h3, h3_conn, {:stream_reset, sid, code}},
         %{h3_conn: h3_conn} = data
       ),
       do: handle_stream_reset(data, sid, code)

  defp dispatch_event({:quic_h3, h3_conn, {:goaway, gid}}, %{h3_conn: h3_conn} = data),
    do: handle_goaway(data, gid)

  defp dispatch_event({:quic_h3, h3_conn, {:goaway_sent, gid}}, %{h3_conn: h3_conn} = data),
    do: handle_goaway(data, gid)

  defp dispatch_event({:quic_h3, h3_conn, :closed}, %{h3_conn: h3_conn} = data) do
    data = fail_all(data, QUICTransportError.exception(code: 0, reason: :closed))
    {:stop, :normal, data}
  end

  defp dispatch_event({:quic_h3, h3_conn, {:error, code, reason}}, %{h3_conn: h3_conn} = data) do
    data = fail_all(data, QUICTransportError.exception(code: code, reason: reason))
    {:stop, :shutdown, data}
  end

  defp dispatch_event(
         {:quic_h3, h3_conn, {:datagram, sid, payload}},
         %{h3_conn: h3_conn} = data
       ) do
    with {:ok, ref} <- Map.fetch(data.stream_to_ref, sid),
         {:ok, req} <- Map.fetch(data.requests, ref) do
      deliver_datagram(req, payload, data)
    end

    :keep_state_and_data
  end

  defp dispatch_event({:quic_h3, h3_conn, {:session_ticket, ticket}}, %{h3_conn: h3_conn} = data) do
    notify_pool(data, {:session_ticket, ticket})
    emit_ticket_received(data, ticket)
    :keep_state_and_data
  end

  defp dispatch_event(
         {:quic_h3, h3_conn, {:early_data_rejected, sids}},
         %{h3_conn: h3_conn} = data
       ) do
    data = handle_early_data_rejected(data, sids)
    {:keep_state, drain_replay_queue(data)}
  end

  defp dispatch_event({:replay_request, {method, path, headers, body, from, _timeout}}, data) do
    open_buffered_request(data, from, method, path, headers, body)
  end

  defp dispatch_event({:quic_h3, _, _}, _data), do: :keep_state_and_data

  defp dispatch_event({:DOWN, mon, :process, _, reason}, %{h3_conn_mon: mon} = data) do
    data = fail_all(data, QUICTransportError.exception(code: 0, reason: {:h3_conn_down, reason}))
    {:stop, :shutdown, data}
  end

  defp dispatch_event({:DOWN, mon, :process, _, _reason}, data) do
    case Map.fetch(data.monitors, mon) do
      :error -> {:keep_state, %{data | monitors: Map.delete(data.monitors, mon)}}
      {:ok, ref} -> handle_caller_down(data, ref, mon)
    end
  end

  defp dispatch_event(_other, _data), do: :unhandled

  defp deliver_datagram(
         %{mode: :datagram_channel, channel_owner: pid, channel_ref: cref, stream_id: sid},
         payload,
         data
       ) do
    send(pid, {:quiver_h3_channel, cref, {:datagram, payload}})
    emit_datagram_received(data, sid, byte_size(payload))
  end

  defp deliver_datagram(%{stream_id: sid}, _payload, data) do
    emit_datagram_dropped(data, sid, :wrong_mode)
    :ok
  end

  defp handle_goaway(%{goaway_id: existing} = data, gid) when is_integer(existing) do
    effective_gid = min(existing, gid)
    drained = drain_for_goaway(data, effective_gid)
    {:next_state, :draining, drained}
  end

  defp handle_goaway(data, gid) do
    data = drain_for_goaway(data, gid)
    emit_draining(data, gid)
    {:next_state, :draining, data}
  end

  defp drain_for_goaway(data, gid) do
    {to_fail, to_keep} =
      Enum.split_with(data.requests, fn {_ref, %{stream_id: sid}} -> sid >= gid end)

    Enum.each(to_fail, fn {ref, req} ->
      cancel_idle_timer(req)

      case req do
        %{mode: :datagram_channel, channel_owner: pid, channel_ref: cref} ->
          send(pid, {:quiver_h3_channel, cref, {:closed, {:goaway, gid}}})

        _ ->
          err =
            H3GoAway.exception(
              goaway_id: gid,
              stream_id: req.stream_id,
              unprocessed_stream: true
            )

          reply_error(req, ref, err)
      end

      Process.demonitor(req.monitor, [:flush])

      case Map.get(data.stream_tasks, ref) do
        nil -> :ok
        task_pid -> kill_stream_task(task_pid)
      end

      _ = :quic_h3.cancel(data.h3_conn, req.stream_id)
      notify_pool(data, :stream_done)
    end)

    failed_mons = Enum.map(to_fail, fn {_ref, %{monitor: m}} -> m end)
    failed_sids = Enum.map(to_fail, fn {_ref, %{stream_id: s}} -> s end)
    failed_refs = Enum.map(to_fail, fn {ref, _req} -> ref end)

    %{
      data
      | goaway_id: gid,
        requests: Map.new(to_keep),
        monitors: Map.drop(data.monitors, failed_mons),
        stream_to_ref: Map.drop(data.stream_to_ref, failed_sids),
        stream_tasks: Map.drop(data.stream_tasks, failed_refs)
    }
  end

  defp reject_with_goaway(data, from) do
    err = H3GoAway.exception(goaway_id: data.goaway_id, stream_id: nil, unprocessed_stream: true)
    GenStateMachine.reply(from, {:error, err})
    notify_pool(data, :stream_open_failed)
  end

  # -- request helpers --

  defp open_buffered_request(data, from, method, path, headers, body) do
    open_request(data, from, method, path, headers, body, :buffered)
  end

  # The per-request `:receive_timeout`, when given, bounds the wait for each
  # body chunk; otherwise the pool's `:stream_idle_timeout` applies.
  defp open_streaming_request(data, from, method, path, headers, body, timeout) do
    idle_timeout = timeout || data.stream_idle_timeout
    open_request(data, from, method, path, headers, body, {:streaming, idle_timeout})
  end

  defp open_channel_request(data, from, method, path, headers, channel_opts) do
    {caller_pid, _tag} = from

    with {:ok, h3_headers} <-
           ConnHTTP3.build_headers(method, path, headers, data.origin,
             protocol: channel_opts[:protocol]
           ),
         {:ok, sid} <- :quic_h3.request(data.h3_conn, h3_headers, %{end_stream: false}) do
      ref = make_ref()
      mon = Process.monitor(caller_pid)

      channel = %Channel{
        ref: ref,
        worker_pid: self(),
        h3_conn: data.h3_conn,
        stream_id: sid,
        origin: data.origin
      }

      req = %{
        from: from,
        caller_pid: caller_pid,
        monitor: mon,
        mode: :datagram_channel,
        stream_id: sid,
        channel_owner: caller_pid,
        channel_ref: ref,
        status: nil,
        headers: [],
        open_replied?: false
      }

      data = %{
        data
        | requests: Map.put(data.requests, ref, req),
          monitors: Map.put(data.monitors, mon, ref),
          stream_to_ref: Map.put(data.stream_to_ref, sid, ref)
      }

      GenStateMachine.reply(from, {:ok, channel, ref})
      data = put_request(data, ref, %{req | open_replied?: true})

      {:keep_state, data}
    else
      {:error, reason} ->
        GenStateMachine.reply(from, {:error, normalize_open_error(reason)})
        notify_pool(data, :stream_open_failed)
        :keep_state_and_data
    end
  end

  defp open_request(data, from, method, path, headers, body, mode) do
    {caller_pid, _tag} = from

    with {:ok, h3_headers} <- ConnHTTP3.build_headers(method, path, headers, data.origin),
         {:ok, sid, task_pid} <- open_stream(data.h3_conn, h3_headers, body) do
      ref = make_ref()
      mon = Process.monitor(caller_pid)
      req = build_request(from, caller_pid, mon, sid, mode)

      data = %{
        data
        | requests: Map.put(data.requests, ref, req),
          monitors: Map.put(data.monitors, mon, ref),
          stream_to_ref: Map.put(data.stream_to_ref, sid, ref),
          stream_tasks: maybe_track_task(data.stream_tasks, ref, task_pid)
      }

      {:keep_state, data}
    else
      {:error, reason} ->
        GenStateMachine.reply(from, {:error, normalize_open_error(reason)})
        notify_pool(data, :stream_open_failed)
        :keep_state_and_data
    end
  end

  defp open_early_request(data, from, method, path, headers, body, timeout) do
    {caller_pid, _tag} = from

    with {:ok, h3_headers} <- ConnHTTP3.build_headers(method, path, headers, data.origin),
         {:ok, sid, task_pid} <-
           open_stream(data.h3_conn, inject_early_data(h3_headers), body, %{early_data: true}) do
      ref = make_ref()
      mon = Process.monitor(caller_pid)

      req =
        early_request(from, caller_pid, mon, sid, {method, path, headers, body, from, timeout})

      data = %{
        data
        | requests: Map.put(data.requests, ref, req),
          monitors: Map.put(data.monitors, mon, ref),
          stream_to_ref: Map.put(data.stream_to_ref, sid, ref),
          stream_tasks: maybe_track_task(data.stream_tasks, ref, task_pid)
      }

      emit_early_sent(data, sid)
      {:keep_state, data}
    else
      {:error, :not_connected} ->
        msg = {:forward_request, from, method, path, headers, body, timeout}
        {:keep_state, %{data | pending_during_connect: [msg | data.pending_during_connect]}}

      {:error, _reason} ->
        send(self(), {:forward_request, from, method, path, headers, body, timeout})
        :keep_state_and_data
    end
  end

  defp early_request(from, caller_pid, mon, sid, spec) do
    from
    |> build_request(caller_pid, mon, sid, :buffered)
    |> Map.put(:early?, true)
    |> Map.put(:spec, spec)
  end

  defp inject_early_data(h3_headers), do: h3_headers ++ [{<<"early-data">>, <<"1">>}]

  defp open_stream(pid, h3_headers, body, opts \\ %{})

  defp open_stream(pid, h3_headers, {:stream, enum}, opts) do
    with {:ok, sid} <- :quic_h3.request(pid, h3_headers, Map.put(opts, :end_stream, false)) do
      worker = self()
      {:ok, task_pid} = Task.start_link(fn -> stream_enumerable(worker, sid, enum) end)
      {:ok, sid, task_pid}
    end
  end

  defp open_stream(pid, h3_headers, body, opts) do
    opts = if empty_body?(body), do: opts, else: Map.put(opts, :end_stream, false)

    with {:ok, sid} <- :quic_h3.request(pid, h3_headers, opts),
         :ok <- send_body_or_cancel(pid, sid, body) do
      {:ok, sid, nil}
    end
  end

  defp empty_body?(nil), do: true
  defp empty_body?(""), do: true
  defp empty_body?([]), do: true
  defp empty_body?(_), do: false

  defp send_body_or_cancel(pid, sid, body) do
    case maybe_send_body(pid, sid, body) do
      :ok ->
        :ok

      {:error, reason} ->
        _ = :quic_h3.cancel(pid, sid)
        {:error, reason}
    end
  end

  defp stream_enumerable(worker, sid, enum) do
    Enum.each(enum, fn chunk -> send(worker, {:stream_chunk, sid, chunk}) end)
    send(worker, {:stream_end, sid})
  catch
    kind, reason ->
      send(worker, {:stream_chunk_error, sid, {kind, reason, __STACKTRACE__}})
  end

  defp maybe_track_task(tasks, _ref, nil), do: tasks
  defp maybe_track_task(tasks, ref, pid), do: Map.put(tasks, ref, pid)

  defp build_request(from, caller_pid, mon, sid, :buffered) do
    %{
      from: from,
      caller_pid: caller_pid,
      monitor: mon,
      mode: :buffered,
      status: nil,
      headers: [],
      trailers: [],
      acc: [],
      stream_id: sid
    }
  end

  # `consumer` is the last process to demand a chunk (initially the caller).
  # Stream errors go there even when no demand is pending, so its next receive
  # raises instead of waiting forever.
  defp build_request(from, caller_pid, mon, sid, {:streaming, idle_timeout}) do
    %{
      from: from,
      caller_pid: caller_pid,
      monitor: mon,
      mode: :streaming,
      phase: :awaiting_headers,
      status: nil,
      headers: [],
      trailers: [],
      pending_data: :queue.new(),
      demand_pid: nil,
      consumer: caller_pid,
      idle_timeout: idle_timeout,
      idle_timer: nil,
      stream_id: sid
    }
  end

  defp normalize_open_error({:forbidden_header, name}),
    do: ArgumentError.exception(message: "forbidden HTTP/3 header: #{name}")

  defp normalize_open_error(%_{} = exception), do: exception
  defp normalize_open_error(other), do: other

  defp maybe_send_body(_pid, _sid, nil), do: :ok
  defp maybe_send_body(_pid, _sid, ""), do: :ok
  defp maybe_send_body(_pid, _sid, []), do: :ok

  defp maybe_send_body(pid, sid, body) when is_binary(body) do
    :quic_h3.send_data(pid, sid, body, true)
  end

  defp maybe_send_body(pid, sid, body) when is_list(body) do
    :quic_h3.send_data(pid, sid, IO.iodata_to_binary(body), true)
  end

  defp handle_response(data, sid, status, headers) do
    with_request(data, sid, fn ref, req ->
      if early_reject_425?(req, status) do
        replay_after_425(data, ref, sid, req)
      else
        handle_response_normal(data, ref, req, status, headers)
      end
    end)
  end

  defp early_reject_425?(req, status), do: status == 425 and Map.get(req, :early?, false)

  defp replay_after_425(data, ref, sid, req) do
    Process.demonitor(req.monitor, [:flush])
    _ = :quic_h3.cancel(data.h3_conn, sid)

    data = %{
      data
      | requests: Map.delete(data.requests, ref),
        monitors: Map.delete(data.monitors, req.monitor),
        stream_to_ref: Map.delete(data.stream_to_ref, sid)
    }

    emit_early_rejected(data, 1, :too_early_425)
    {method, path, headers, body, from, _timeout} = req.spec
    open_buffered_request(data, from, method, path, headers, body)
  end

  defp handle_response_normal(data, ref, req, status, headers) do
    case req.mode do
      :buffered ->
        {:keep_state, put_request(data, ref, %{req | status: status, headers: headers})}

      :streaming ->
        req = %{
          req
          | status: status,
            headers: headers,
            phase: :awaiting_body,
            idle_timer: schedule_idle_timeout(req, ref)
        }

        GenStateMachine.reply(req.from, {:ok, status, headers, ref, self()})
        {:keep_state, put_request(data, ref, req)}

      :datagram_channel ->
        send(
          req.channel_owner,
          {:quiver_h3_channel, req.channel_ref, {:response, status, headers}}
        )

        {:keep_state, put_request(data, ref, %{req | status: status, headers: headers})}
    end
  end

  defp handle_data_chunk(data, sid, chunk) do
    with_request(data, sid, fn ref, req ->
      case req.mode do
        :buffered ->
          {:keep_state, put_request(data, ref, %{req | acc: [req.acc, chunk]})}

        :streaming ->
          {:keep_state, put_request(data, ref, push_streaming_chunk(data, req, ref, chunk))}

        :datagram_channel ->
          forward_channel_stream_data(req, chunk)
          :keep_state_and_data
      end
    end)
  end

  # Zero-length DATA frames carry no application data (RFC 9114 §4.1) and only
  # appear as flush artifacts; never surface them as `:stream_data` events.
  defp forward_channel_stream_data(_req, <<>>), do: :ok

  defp forward_channel_stream_data(req, chunk) do
    send(req.channel_owner, {:quiver_h3_channel, req.channel_ref, {:stream_data, chunk}})
  end

  defp handle_data_final(data, sid, chunk) do
    with_request(data, sid, fn ref, req ->
      case req.mode do
        :buffered ->
          finish_buffered(data, ref, sid, req, chunk, [])

        :streaming ->
          req = push_streaming_chunk(data, req, ref, chunk)
          finish_streaming(data, ref, sid, req)

        :datagram_channel ->
          finish_datagram_channel(data, ref, sid, req, chunk)
      end
    end)
  end

  defp finish_datagram_channel(data, ref, sid, req, chunk) do
    forward_channel_stream_data(req, chunk)
    close_channel_owner(data, ref, sid, req, :peer)
  end

  defp handle_trailers(data, sid, trailers) do
    with_request(data, sid, fn ref, req ->
      case req.mode do
        :buffered ->
          finish_buffered(data, ref, sid, req, <<>>, trailers)

        :streaming ->
          finish_streaming(data, ref, sid, %{req | trailers: trailers})

        :datagram_channel ->
          send(req.channel_owner, {:quiver_h3_channel, req.channel_ref, {:trailers, trailers}})
          close_channel_owner(data, ref, sid, req, :peer)
      end
    end)
  end

  defp handle_stream_reset(data, sid, code) do
    with_request(data, sid, fn ref, req ->
      case req.mode do
        :datagram_channel ->
          close_channel_owner(data, ref, sid, req, {:reset, code})

        _ ->
          cancel_idle_timer(req)
          err = H3StreamError.exception(stream_id: sid, code: code)
          reply_error(req, ref, err)
          data = cleanup_request(data, ref, sid, req.monitor)
          notify_pool(data, :stream_done)
          {:keep_state, data}
      end
    end)
  end

  defp close_channel_owner(data, ref, sid, req, close_reason) do
    send(req.channel_owner, {:quiver_h3_channel, req.channel_ref, {:closed, close_reason}})
    data = cleanup_request(data, ref, sid, req.monitor)
    notify_pool(data, :stream_done)
    {:keep_state, data}
  end

  defp handle_stream_chunk(data, sid, chunk) do
    case Map.fetch(data.stream_to_ref, sid) do
      :error ->
        :keep_state_and_data

      {:ok, _ref} ->
        case :quic_h3.send_data(data.h3_conn, sid, chunk_to_binary(chunk), false) do
          :ok -> :keep_state_and_data
          {:error, reason} -> handle_send_error(data, sid, reason)
        end
    end
  end

  defp chunk_to_binary(chunk) when is_binary(chunk), do: chunk
  defp chunk_to_binary(chunk), do: IO.iodata_to_binary(chunk)

  defp handle_stream_end(data, sid) do
    case Map.fetch(data.stream_to_ref, sid) do
      :error ->
        :keep_state_and_data

      {:ok, ref} ->
        _ = :quic_h3.send_data(data.h3_conn, sid, <<>>, true)
        {:keep_state, %{data | stream_tasks: Map.delete(data.stream_tasks, ref)}}
    end
  end

  defp handle_stream_chunk_error(data, sid, reason) do
    with_request(data, sid, fn ref, req ->
      cancel_idle_timer(req)
      err = QUICTransportError.exception(code: 0, reason: {:stream_body_error, reason})
      reply_error(req, ref, err)
      _ = :quic_h3.cancel(data.h3_conn, sid)
      data = cleanup_request(data, ref, sid, req.monitor)
      notify_pool(data, :stream_done)
      {:keep_state, data}
    end)
  end

  defp handle_send_error(data, sid, reason) do
    with_request(data, sid, fn ref, req ->
      cancel_idle_timer(req)
      err = QUICTransportError.exception(code: 0, reason: {:send_failed, reason})
      reply_error(req, ref, err)
      _ = :quic_h3.cancel(data.h3_conn, sid)
      data = cleanup_request(data, ref, sid, req.monitor)
      notify_pool(data, :stream_done)
      {:keep_state, data}
    end)
  end

  defp with_request(data, sid, fun) do
    with {:ok, ref} <- Map.fetch(data.stream_to_ref, sid),
         {:ok, req} <- Map.fetch(data.requests, ref) do
      fun.(ref, req)
    else
      :error -> :keep_state_and_data
    end
  end

  defp put_request(data, ref, req), do: put_in(data, [Access.key!(:requests), ref], req)

  defp finish_buffered(data, ref, sid, req, last_chunk, trailers) do
    body = IO.iodata_to_binary([req.acc, last_chunk])

    response = %Response{
      status: req.status,
      headers: req.headers,
      body: body,
      trailers: trailers
    }

    GenStateMachine.reply(req.from, {:ok, response})
    data = cleanup_request(data, ref, sid, req.monitor)
    notify_pool(data, :stream_done)
    {:keep_state, data}
  end

  defp push_streaming_chunk(_data, %{demand_pid: nil} = req, _ref, <<>>), do: req

  defp push_streaming_chunk(_data, %{demand_pid: nil} = req, _ref, chunk) do
    %{req | pending_data: :queue.in(chunk, req.pending_data)}
  end

  defp push_streaming_chunk(_data, %{demand_pid: pid} = req, ref, chunk) when pid != nil do
    if chunk == <<>> do
      req
    else
      send(pid, {:chunk, ref, chunk})
      timer = reschedule_idle_timeout(req, ref)
      %{req | demand_pid: nil, idle_timer: timer}
    end
  end

  defp finish_streaming(data, ref, _sid, req) do
    cancel_idle_timer(req)

    if req.demand_pid != nil do
      if req.trailers != [], do: send(req.demand_pid, {:trailers, ref, req.trailers})
      send(req.demand_pid, {:done, ref})
      data = cleanup_request(data, ref, req.stream_id, req.monitor)
      notify_pool(data, :stream_done)
      {:keep_state, data}
    else
      {:keep_state, put_request(data, ref, %{req | phase: :done, idle_timer: nil})}
    end
  end

  defp reply_error(%{mode: :streaming, phase: :awaiting_headers, from: from}, _ref, err) do
    GenStateMachine.reply(from, {:error, err})
  end

  defp reply_error(%{mode: :streaming, consumer: pid}, ref, err) do
    send(pid, {:error, ref, err})
  end

  defp reply_error(%{mode: :datagram_channel, open_replied?: false, from: from}, _ref, err) do
    GenStateMachine.reply(from, {:error, err})
  end

  defp reply_error(
         %{mode: :datagram_channel, channel_owner: pid, channel_ref: cref},
         _ref,
         err
       ) do
    send(pid, {:quiver_h3_channel, cref, {:closed, {:transport, err}}})
  end

  defp reply_error(%{from: from}, _ref, err) do
    GenStateMachine.reply(from, {:error, err})
  end

  defp handle_demand(data, ref, consumer_pid) do
    case Map.fetch(data.requests, ref) do
      {:ok, %{mode: :streaming} = req} ->
        serve_demand(data, ref, req, consumer_pid)

      _ ->
        :keep_state_and_data
    end
  end

  defp serve_demand(data, ref, %{phase: :done} = req, consumer_pid) do
    case :queue.out(req.pending_data) do
      {{:value, chunk}, rest} ->
        send(consumer_pid, {:chunk, ref, chunk})
        {:keep_state, put_request(data, ref, %{req | pending_data: rest})}

      {:empty, _} ->
        serve_demand_empty(data, ref, req, consumer_pid)
    end
  end

  defp serve_demand(data, ref, req, consumer_pid) do
    case :queue.out(req.pending_data) do
      {{:value, chunk}, rest} ->
        send(consumer_pid, {:chunk, ref, chunk})
        timer = reschedule_idle_timeout(req, ref)
        req = %{req | pending_data: rest, consumer: consumer_pid, idle_timer: timer}
        {:keep_state, put_request(data, ref, req)}

      {:empty, _} ->
        serve_demand_empty(data, ref, req, consumer_pid)
    end
  end

  defp serve_demand_empty(data, ref, %{phase: :done} = req, consumer_pid) do
    if req.trailers != [], do: send(consumer_pid, {:trailers, ref, req.trailers})
    send(consumer_pid, {:done, ref})
    data = cleanup_request(data, ref, req.stream_id, req.monitor)
    notify_pool(data, :stream_done)
    {:keep_state, data}
  end

  defp serve_demand_empty(data, ref, req, consumer_pid) do
    timer = reschedule_idle_timeout(req, ref)
    req = %{req | demand_pid: consumer_pid, consumer: consumer_pid, idle_timer: timer}
    {:keep_state, put_request(data, ref, req)}
  end

  defp handle_cancel_stream(data, ref) do
    case Map.fetch(data.requests, ref) do
      {:ok, %{mode: :streaming} = req} ->
        cancel_idle_timer(req)
        _ = :quic_h3.cancel(data.h3_conn, req.stream_id)
        data = cleanup_request(data, ref, req.stream_id, req.monitor)
        notify_pool(data, :stream_done)
        {:keep_state, data}

      {:ok, %{mode: :datagram_channel} = req} ->
        _ = :quic_h3.cancel(data.h3_conn, req.stream_id)
        data = cleanup_request(data, ref, req.stream_id, req.monitor)
        notify_pool(data, :stream_done)
        {:keep_state, data}

      _ ->
        :keep_state_and_data
    end
  end

  defp handle_caller_down(data, ref, mon) do
    case Map.fetch(data.requests, ref) do
      {:ok, req} ->
        cancel_idle_timer(req)
        _ = :quic_h3.cancel(data.h3_conn, req.stream_id)
        data = cleanup_request(data, ref, req.stream_id, mon)
        notify_pool(data, :stream_done)
        {:keep_state, data}

      :error ->
        {:keep_state, %{data | monitors: Map.delete(data.monitors, mon)}}
    end
  end

  defp cleanup_request(data, ref, sid, monitor) do
    Process.demonitor(monitor, [:flush])
    stream_tasks = reap_stream_task(data.stream_tasks, ref, data.h3_conn, sid)

    %{
      data
      | requests: Map.delete(data.requests, ref),
        monitors: Map.delete(data.monitors, monitor),
        stream_to_ref: Map.delete(data.stream_to_ref, sid),
        stream_tasks: stream_tasks
    }
  end

  defp reap_stream_task(stream_tasks, ref, h3_conn, sid) do
    case Map.pop(stream_tasks, ref) do
      {nil, tasks} ->
        tasks

      {pid, tasks} ->
        _ = :quic_h3.cancel(h3_conn, sid)
        kill_stream_task(pid)
        tasks
    end
  end

  defp kill_stream_task(pid) do
    if Process.alive?(pid) do
      Process.unlink(pid)
      Process.exit(pid, :kill)
    end

    :ok
  end

  defp fail_all(data, error) do
    Enum.each(data.requests, fn {ref, req} ->
      Process.demonitor(req.monitor, [:flush])
      cancel_idle_timer(req)
      reply_error(req, ref, error)
    end)

    Enum.each(data.stream_tasks, fn {_ref, pid} -> kill_stream_task(pid) end)

    %{data | requests: %{}, monitors: %{}, stream_to_ref: %{}, stream_tasks: %{}}
  end

  defp handle_early_data_rejected(data, sids) do
    {data, specs} =
      Enum.reduce(sids, {data, []}, fn sid, {acc_data, acc_specs} ->
        reject_early_stream(acc_data, sid, acc_specs)
      end)

    if specs != [], do: emit_early_rejected(data, length(specs), :early_data_rejected)
    %{data | replay_queue: data.replay_queue ++ Enum.reverse(specs)}
  end

  defp reject_early_stream(data, sid, specs) do
    with {:ok, ref} <- Map.fetch(data.stream_to_ref, sid),
         {:ok, %{early?: true, spec: spec} = req} <- Map.fetch(data.requests, ref) do
      Process.demonitor(req.monitor, [:flush])

      data = %{
        data
        | requests: Map.delete(data.requests, ref),
          monitors: Map.delete(data.monitors, req.monitor),
          stream_to_ref: Map.delete(data.stream_to_ref, sid)
      }

      {data, [spec | specs]}
    else
      _ -> {data, specs}
    end
  end

  defp drain_replay_queue(%{replay_queue: []} = data), do: data

  defp drain_replay_queue(%{replay_queue: specs} = data) do
    Enum.each(specs, fn spec -> send(self(), {:replay_request, spec}) end)
    %{data | replay_queue: []}
  end

  defp fail_pending(data, error) do
    Enum.each(data.pending_during_connect, fn
      {:forward_request, from, _m, _p, _h, _b, _t} ->
        GenStateMachine.reply(from, {:error, error})

      {:forward_stream, from, _m, _p, _h, _b, _t} ->
        GenStateMachine.reply(from, {:error, error})

      {:forward_open_channel, from, _m, _p, _h, _co} ->
        GenStateMachine.reply(from, {:error, error})

      _ ->
        :ok
    end)
  end

  defp notify_pool(%{pool_pid: nil}, _), do: :ok

  defp notify_pool(%{pool_pid: pid, origin: origin}, {:session_ticket, ticket}),
    do: send(pid, {:session_ticket, origin, ticket})

  defp notify_pool(%{pool_pid: pid}, :stream_done), do: send(pid, {:stream_done, self()})

  defp notify_pool(%{pool_pid: pid}, :stream_open_failed),
    do: send(pid, {:stream_open_failed, self()})

  defp handle_idle_timeout(data, ref) do
    case Map.fetch(data.requests, ref) do
      {:ok, %{mode: :streaming} = req} ->
        send(req.consumer, {:error, ref, :idle_timeout})
        _ = :quic_h3.cancel(data.h3_conn, req.stream_id)
        data = cleanup_request(data, ref, req.stream_id, req.monitor)
        notify_pool(data, :stream_done)
        {:keep_state, data}

      _ ->
        :keep_state_and_data
    end
  end

  defp schedule_idle_timeout(req, ref) do
    Process.send_after(self(), {:stream_idle_timeout, ref}, req.idle_timeout)
  end

  defp reschedule_idle_timeout(req, ref) do
    cancel_idle_timer(req)
    schedule_idle_timeout(req, ref)
  end

  defp cancel_idle_timer(%{idle_timer: nil}), do: :ok
  defp cancel_idle_timer(%{idle_timer: timer}), do: Process.cancel_timer(timer)
  defp cancel_idle_timer(_), do: :ok

  defp emit_datagram_received(data, sid, bytes) do
    :telemetry.execute(
      Telemetry.connection_http3_datagram_event_prefix() ++ [:received],
      %{bytes: bytes},
      %{origin: data.origin, stream_id: sid}
    )
  end

  defp emit_datagram_dropped(data, sid, reason) do
    :telemetry.execute(
      Telemetry.connection_http3_datagram_event_prefix() ++ [:dropped],
      %{system_time: System.system_time()},
      %{origin: data.origin, stream_id: sid, reason: reason}
    )
  end

  defp emit_early_sent(data, sid) do
    :telemetry.execute(
      Telemetry.connection_http3_early_data_event_prefix() ++ [:sent],
      %{count: 1},
      %{origin: data.origin, stream_id: sid}
    )
  end

  defp emit_early_outcome(%{session_ticket: nil} = data), do: data

  defp emit_early_outcome(data) do
    count = count_early(data)

    case :quic_h3.early_data_accepted(data.h3_conn) do
      true ->
        # QUIC can discard the early keys before our first probe on fast handshakes.
        emit_early_accepted(data, count)
        %{data | early_capable: true}

      false when data.early_capable ->
        emit_early_rejected(data, count, :early_data_rejected)
        data

      _ ->
        data
    end
  end

  defp count_early(data) do
    Enum.count(data.requests, fn {_ref, req} -> Map.get(req, :early?, false) end)
  end

  defp emit_early_accepted(data, count) do
    :telemetry.execute(
      Telemetry.connection_http3_early_data_event_prefix() ++ [:accepted],
      %{count: count},
      %{origin: data.origin}
    )
  end

  defp emit_early_rejected(data, count, reason) do
    :telemetry.execute(
      Telemetry.connection_http3_early_data_event_prefix() ++ [:rejected],
      %{count: count},
      %{origin: data.origin, reason: reason}
    )
  end

  defp emit_ticket_received(data, ticket) do
    :telemetry.execute(
      Telemetry.connection_http3_event_prefix() ++ [:ticket_received],
      %{
        lifetime: SessionTicket.lifetime(ticket) || 0,
        max_early_data: SessionTicket.max_early_data(ticket) || 0
      },
      %{origin: data.origin}
    )
  end

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(data, opts) do
      fields = [
        origin: data.origin,
        h3_conn: data.h3_conn,
        requests: map_size(data.requests),
        peer_max_streams: data.peer_max_streams,
        goaway_id: data.goaway_id
      ]

      container_doc(
        "#Quiver.Pool.HTTP3.Connection<",
        fields,
        ">",
        opts,
        &keyword_field/2,
        separator: ","
      )
    end

    defp keyword_field({key, value}, opts) do
      concat([Atom.to_string(key), ": ", to_doc(value, opts)])
    end
  end
end
