defmodule CDPEx.Connection do
  @moduledoc """
  A GenServer owning a single CDP WebSocket connection.

  This is the heart of `cdp_ex`'s OTP model. It connects and upgrades a
  `Mint.WebSocket` in `init/1`, then runs in `:active` mode so every inbound
  frame arrives as a process message in `handle_info/2`. The GenServer:

    * matches command **replies** back to the caller by JSON-RPC `id`
      (concurrent callers are fine — each `call/4` blocks only its own caller),
    * routes unsolicited **events** to subscribers and one-shot waiters,
    * answers WebSocket **pings** with pongs,
    * fails every pending caller with `{:error, {:ws_closed, reason}}` and stops
      if the socket drops — no caller is left hanging.

  One connection backs one socket: the browser endpoint, or a page endpoint at
  `/devtools/page/<targetId>`. A single connection may carry both untagged
  browser/page frames and many flattened sessions' frames, demultiplexed by
  `sessionId`. `CDPEx.Browser` starts and monitors these.
  """

  use GenServer, restart: :temporary

  alias CDPEx.Exits
  alias CDPEx.ProcessLabel
  alias CDPEx.Protocol
  alias CDPEx.Telemetry
  alias Mint.HTTP
  alias Mint.WebSocket

  @upgrade_timeout 15_000
  @default_call_timeout 10_000
  # crdtp's SESSION_NOT_FOUND dispatch code. Chrome returns it only for a sessionId it
  # doesn't know, so on a call that carried one it means that session has detached.
  @session_not_found -32_001
  # The calls that bring a crashed renderer back (see handle_call/3).
  @recovering_methods ["Page.navigate", "Page.reload", "Page.navigateToHistoryEntry"]

  defstruct [
    :conn,
    :ref,
    :websocket,
    next_id: 1,
    # id => {from, method, timer, session_id}. Keyed by id alone: ids are unique per
    # connection, and Chrome answers a call on an unknown session from the browser
    # root, without the call's sessionId.
    pending: %{},
    # method => %{pid => MapSet<session_filter>}; a pid can hold several filters
    # (e.g. observing two sessions), and a nil filter receives every session's
    # events (see subscribe/4).
    subscribers: %{},
    # pid => MapSet<session_filter> for :all subscribers; nil = all sessions.
    all_subscribers: %{},
    monitors: %{},
    waiters: [],
    # A page's own socket (`/devtools/page/…`) rather than a browser one: only there
    # does a crash without a session id mean this connection's renderer.
    page_socket?: false,
    # Session ids (nil on a page's own connection) whose renderer crashed and that
    # have not been navigated since (see track_crash/3 and crash_gated?/3).
    crashed: %{},
    # waiter `to` => monitor ref on the process that registered it, so a waiter
    # whose caller dies goes at once rather than at its timeout (see the :DOWN clause).
    waiter_monitors: %{},
    ws_send_error: nil
  ]

  @type t :: %__MODULE__{}

  # ── Public API ──────────────────────────────────────────────────────────────

  @doc """
  Starts a connection to the given `ws://host:port/path` URL.

  Options: `:upgrade_timeout` (ms, default 15_000) and `:name` (registers the
  GenServer). Returns `{:ok, pid}` once the WebSocket handshake completes. A failed
  connect or upgrade returns its `:ws_connect` / `:ws_upgrade` error without
  exiting the linked caller.
  """
  @spec start_link(String.t(), keyword()) :: GenServer.on_start()
  def start_link(ws_url, opts \\ []) do
    {gen_opts, conn_opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, {ws_url, conn_opts}, gen_opts)
  end

  @typedoc """
  Error reasons from `call/5` — and from every `Network`/`Page` op layered on it.
  Precisely specced (not `term()`) so Dialyzer flags drift at the source.
  """
  @type call_error ::
          {:cdp_error, String.t(), term()}
          | {:timeout, String.t()}
          | {:ws_closed, term()}
          | :noproc
          | {:session_closed, String.t()}
          | :target_crashed
          | {:invalid_args, term()}

  @doc """
  Sends a CDP command and blocks until its reply (or `timeout`).

  Returns `{:ok, result}`, `{:error, {:cdp_error, method, error}}` on a protocol
  error, `{:error, {:timeout, method}}`, or `{:error, {:ws_closed, reason}}` /
  `{:error, :noproc}` if the connection drops or is already gone. `params` that
  can't be encoded as JSON (e.g. a binary that isn't valid UTF-8) return
  `{:error, {:invalid_args, reason}}`; the command is not sent. A `method` that isn't a
  string or `params` that aren't a map raise `FunctionClauseError` in the caller.

  Pass `opts` with `session_id: sid` to address a flattened CDP session. A call on
  a session that has detached (its target closed, or `Target.detachFromTarget`) or
  that Chrome doesn't know at all returns `{:error, {:session_closed, sid}}`: one
  in flight when the connection sees `Target.detachedFromTarget` for it fails
  then, and a later one fails on Chrome's "session not found" reply rather than
  waiting out `timeout`.

  When Chrome reports `Inspector.targetCrashed` for a session (or, on a page's own
  connection, for the page), its calls in flight and its `await_event/4` waiters
  return `{:error, :target_crashed}`, and so does every later call on it, unsent,
  until a `Page.navigate`, `Page.reload` or `Page.navigateToHistoryEntry` succeeds or
  Chrome reports `Inspector.targetReloadedAfterCrash`. Those three, and `Target.*` and
  `Fetch.*` calls (served by the browser, not the renderer), are still sent while it
  is crashed, and a `Target.*` or `Fetch.*` call in flight at the crash still gets
  Chrome's reply. `await_event/4` waiters are not split this way (a waiter holds an
  opaque matcher, not a method): every waiter on the session fails, even one parked
  for a browser-served event such as `Fetch.requestPaused`.
  """
  @spec call(GenServer.server(), String.t(), map(), timeout(), keyword()) ::
          {:ok, map()} | {:error, call_error()}
  def call(conn, method, params \\ %{}, timeout \\ @default_call_timeout, opts \\ [])

  # Guarded here, in the caller, because Protocol.encode/4 raising FunctionClauseError
  # inside the connection would crash it and surface to the caller as :noproc.
  def call(conn, method, params, timeout, opts) when is_binary(method) and is_map(params) do
    session_id = Keyword.get(opts, :session_id)
    # Outer GenServer deadline is slightly longer than the CDP timeout so our own
    # `{:timeout, method}` reply wins over a raw GenServer.call timeout.
    GenServer.call(conn, {:cdp_call, method, params, timeout, session_id}, call_deadline(timeout))
  catch
    :exit, {:noproc, _} -> {:error, :noproc}
    :exit, {:normal, _} -> {:error, :noproc}
    :exit, {{:shutdown, {:ws_closed, reason}}, _} -> {:error, {:ws_closed, reason}}
    :exit, {:shutdown, _} -> {:error, :noproc}
    # Under scheduler starvation the outer GenServer.call deadline (timeout + 1s)
    # can fire before our inner {:call_timeout} reply — return the documented
    # timeout tuple rather than letting the raw exit crash the caller.
    :exit, {:timeout, _} -> {:error, {:timeout, method}}
    :exit, {reason, {GenServer, :call, _}} when reason != :calling_self -> {:error, :noproc}
  end

  @doc """
  Subscribes the calling process to a CDP event method (e.g.
  `"Page.lifecycleEvent"`) or to `:all` events. Delivered as
  `{:cdp_event, conn_pid, method, params, session_id}` — `session_id` is `nil`
  for browser/page-level events.

  The subscription is removed automatically if the subscribing process exits, so
  a crashed subscriber can't accumulate in the connection.

  `timeout` bounds the registration call so a caller can fold it into an overall
  deadline (defaults to the standard call timeout).

  Pass `opts` with `session_id: sid` to receive only events from that session —
  the matching that `await_event/4` already does for waiters. The default (`nil`)
  receives every session's events (current behaviour); on a `:dedicated`
  connection, where every event is for the one page, the two are equivalent.
  `"Target.detachedFromTarget"` (or `:all`) scoped to `sid` also delivers `sid`'s
  own detach, which Chrome sends on the parent session (so its `session_id`
  element is the parent's, usually `nil`, and `params["sessionId"]` is `sid`).

  Returns `{:error, :noproc}` if the connection is gone, or
  `{:error, {:timeout, :subscribe}}` if it doesn't register within `timeout`.
  """
  @spec subscribe(GenServer.server(), String.t() | :all, timeout(), keyword()) ::
          :ok | {:error, :noproc | {:timeout, :subscribe} | {:ws_closed, term()}}
  def subscribe(conn, method, timeout \\ @default_call_timeout, opts \\ []) do
    GenServer.call(conn, {:subscribe, method, Keyword.get(opts, :session_id), self()}, timeout)
  catch
    :exit, {:timeout, {GenServer, :call, _}} -> {:error, {:timeout, :subscribe}}
    :exit, {{:shutdown, {:ws_closed, reason}}, _} -> {:error, {:ws_closed, reason}}
    :exit, {reason, {GenServer, :call, _}} when reason != :calling_self -> {:error, :noproc}
  end

  @doc """
  Removes a subscription created with `subscribe/4`. A connection that is gone has
  no subscriptions left, so that is `:ok` too.
  """
  @spec unsubscribe(GenServer.server(), String.t() | :all) :: :ok
  def unsubscribe(conn, method) do
    GenServer.call(conn, {:unsubscribe, method, self()})
  catch
    :exit, {reason, {GenServer, :call, _}} when reason != :calling_self -> :ok
  end

  # Whether the session's renderer (`nil`: a page's own connection's) is known to have
  # crashed and not been navigated since, asked without sending anything to Chrome.
  # A connection that doesn't answer within `timeout` counts as not crashed: the caller
  # finds out about a dead one by itself.
  @doc false
  @spec crashed?(GenServer.server(), String.t() | nil, timeout()) :: boolean()
  def crashed?(conn, session_id, timeout) do
    GenServer.call(conn, {:crashed?, session_id}, timeout)
  catch
    :exit, {reason, {GenServer, :call, _}} when reason != :calling_self -> false
  end

  @doc """
  Blocks until an event for which `matcher.(params)` returns true, or `timeout`.

  `matcher` receives the event params map. Returns `{:ok, params}` (the matched
  event's params) on a match, or `{:error, reason}` where reason is
  `{:timeout, :await_event}` (no matching event in time) or `:noproc` /
  `{:ws_closed, _}` (the connection itself went away) — callers must be able to
  tell those apart.

  Pass `opts` with `session_id: sid` to only match events from that session. Such
  a waiter returns `{:error, {:session_closed, sid}}` if the session detaches while
  it waits; one registered after the detach has nothing to end it and times out
  (a `call/5` on the session first will tell you it is gone). A waiter whose
  renderer crashes while it waits returns `{:error, :target_crashed}` (see `call/5`).
  One registered while the renderer is crashed is kept, so it can await the event of
  the navigation that recovers the page; without one it times out.

  Keep `matcher` fast and side-effect-free: it runs inside the connection process
  for each candidate event, so a slow or blocking matcher stalls the socket — and,
  on a `:session`-transport connection, every page sharing it.
  """
  @spec await_event(GenServer.server(), (map() -> boolean()), timeout(), keyword()) ::
          {:ok, map()}
          | {:error,
             {:timeout, :await_event}
             | :noproc
             | {:ws_closed, term()}
             | {:session_closed, String.t()}
             | :target_crashed}
  def await_event(conn, matcher, timeout \\ @default_call_timeout, opts \\ [])
      when is_function(matcher, 1) do
    session_id = Keyword.get(opts, :session_id)
    GenServer.call(conn, {:await_event, matcher, timeout, session_id}, call_deadline(timeout))
  catch
    :exit, {:noproc, _} -> {:error, :noproc}
    :exit, {:normal, _} -> {:error, :noproc}
    :exit, {{:shutdown, {:ws_closed, reason}}, _} -> {:error, {:ws_closed, reason}}
    :exit, {:shutdown, _} -> {:error, :noproc}
    :exit, {:timeout, _} -> {:error, {:timeout, :await_event}}
    :exit, {reason, {GenServer, :call, _}} when reason != :calling_self -> {:error, :noproc}
  end

  # await_event/4 without the block: registers the waiter and returns `{:ok, ref}`
  # at once; the outcome (what await_event/4 would return) arrives later as
  # `{:cdp_await, ref, result}`. `ref` is a process alias, so after
  # cancel_await/2 nothing for it can still land in the caller's mailbox. The
  # caller must also monitor `conn`: a killed connection sends no outcome.
  @doc false
  @spec await_event_async(GenServer.server(), (map() -> boolean()), timeout(), keyword()) ::
          {:ok, reference()} | {:error, :noproc | {:timeout, :await_event} | {:ws_closed, term()}}
  def await_event_async(conn, matcher, timeout, opts \\ []) when is_function(matcher, 1) do
    ref = :erlang.alias()
    session_id = Keyword.get(opts, :session_id)

    case register_async(conn, {:await_event_async, matcher, timeout, session_id, ref}, timeout) do
      :ok ->
        {:ok, ref}

      {:error, _} = error ->
        # A timed-out registration can still land once the connection catches up.
        cancel_await(conn, ref)
        error
    end
  end

  # Only registration happens in this call, so it gets the caller's budget rather than
  # call_deadline/1's extra second; the floor keeps timeout: 0 from failing outright.
  defp register_async(conn, request, timeout) do
    GenServer.call(conn, request, registration_timeout(timeout))
  catch
    :exit, {:timeout, {GenServer, :call, _}} -> {:error, {:timeout, :await_event}}
    :exit, {{:shutdown, {:ws_closed, reason}}, _} -> {:error, {:ws_closed, reason}}
    :exit, {reason, {GenServer, :call, _}} when reason != :calling_self -> {:error, :noproc}
  end

  # Drops a waiter from await_event_async/4 and flushes an outcome that already
  # arrived. A cast, so a wedged or dead connection can't block the cleanup.
  @doc false
  @spec cancel_await(GenServer.server(), reference()) :: :ok
  def cancel_await(conn, ref) when is_reference(ref) do
    _ = :erlang.unalias(ref)
    GenServer.cast(conn, {:cancel_await, ref})

    receive do
      {:cdp_await, ^ref, _result} -> :ok
    after
      0 -> :ok
    end
  end

  @doc "Closes the WebSocket and stops the connection. `:ok` if it is already gone."
  @spec close(GenServer.server()) :: :ok
  def close(conn) do
    GenServer.stop(conn, :normal)
  catch
    :exit, {reason, {GenServer, :stop, _}} when reason != :calling_self ->
      Exits.warn_unclean_stop("CDPEx.Connection", reason)
  end

  # ── GenServer callbacks ─────────────────────────────────────────────────────

  # Mint.WebSocket.new/4's success typing interacts badly with Dialyzer: it infers
  # the {:ok, conn, websocket} branch unreachable (claims new/4 only returns
  # {:error, ...}). That's a false positive — every connection test establishes a
  # socket through this branch at runtime. Suppress just this one tiny callback.
  @dialyzer {:nowarn_function, init: 1}

  @impl true
  def init({ws_url, opts}) do
    {scheme, host, port, path} = Protocol.parse_ws_url(ws_url)

    # Before the handshake, not after: a connect that blocks in `recv_upgrade` is
    # exactly when the pid needs to name its target.
    ProcessLabel.set({:cdp_connection, label_target(path)})

    upgrade_timeout = Keyword.get(opts, :upgrade_timeout, @upgrade_timeout)
    {transport, ws_scheme, conn_opts} = transport_for(scheme, host, opts)

    # The handshake runs synchronously in init so its frames can't interleave
    # with post-upgrade CDP frames.
    with {:ok, conn} <- HTTP.connect(transport, host, port, conn_opts),
         {:ok, conn, ref} <- WebSocket.upgrade(ws_scheme, conn, path, []),
         {:ok, conn, status, headers} <- recv_upgrade(conn, ref, upgrade_timeout),
         {:ok, conn, websocket} <- WebSocket.new(conn, ref, status, headers) do
      # Trap exits only AFTER the handshake. During the upgrade, recv_upgrade's
      # wildcard receive would otherwise swallow an owner {:EXIT} (it reaches
      # WebSocket.stream → :unknown → loop), so a dying owner is ignored until the
      # upgrade timeout. Deferred, a mid-handshake owner death takes this still-
      # linked process down (aborting the connect); post-handshake we trap so an
      # owner exit stops us cleanly via the {:EXIT, _, _} handler + terminate/2.
      Process.flag(:trap_exit, true)
      page_socket? = String.starts_with?(path, "/devtools/page/")
      {:ok, %__MODULE__{conn: conn, ref: ref, websocket: websocket, page_socket?: page_socket?}}
    else
      {:error, reason} -> stop_init({:ws_connect, reason})
      {:error, _conn, reason} -> stop_init({:ws_upgrade, reason})
    end
  end

  # A failed init exits with `reason`, which through the link would kill a starter
  # not trapping exits before start_link could return {:error, reason}.
  defp stop_init(reason) do
    case Process.get(:"$ancestors") do
      [pid | _] when is_pid(pid) -> Process.unlink(pid)
      [name | _] when is_atom(name) -> unlink_named(name)
      _ -> true
    end

    {:stop, reason}
  end

  defp unlink_named(name) do
    case Process.whereis(name) do
      nil -> true
      pid -> Process.unlink(pid)
    end
  end

  # The request target keeps any `?query` (Protocol.request_target/2), and a remote
  # CDP endpoint may authenticate with a token there. Labels are read by :observer,
  # LiveDashboard and crash reports — wider exposure than GenServer state — so the
  # label carries the path only.
  defp label_target(target), do: target |> String.split("?", parts: 2) |> hd()

  # `wss://` (a remote/TLS DevTools endpoint, see CDPEx.connect/2) connects over
  # `:https`; everything else is plaintext `:http` to a local Chrome.
  defp transport_for("wss", host, opts) do
    tls = [{:server_name_indication, Protocol.sni(host)} | tls_opts(opts)]
    {:https, :wss, [protocols: [:http1], transport_opts: tls]}
  end

  defp transport_for(_ws, _host, _opts), do: {:http, :ws, [protocols: [:http1]]}

  @doc false
  @spec tls_opts(keyword()) :: keyword()
  def tls_opts(opts) do
    cond do
      Keyword.get(opts, :insecure, false) ->
        [verify: :verify_none]

      file = Keyword.get(opts, :cacertfile) ->
        [verify: :verify_peer, cacertfile: file, depth: 99]

      certs = Keyword.get(opts, :cacerts) ->
        [verify: :verify_peer, cacerts: certs, depth: 99]

      true ->
        [verify: :verify_peer, cacerts: :public_key.cacerts_get(), depth: 99]
    end
  end

  # Deliberately narrow: masks only the secret-bearing call cdp_ex issues itself
  # (Fetch.continueWithAuth), not callers' own (setExtraHTTPHeaders, setCookies...), in the
  # handled request and :sys log (OTP 25+). Not a queued request, nor the raw debug term
  # :sys.get_status/1 returns. GenServer declares format_status/1 only from Elixir 1.17.
  if {:format_status, 1} in GenServer.behaviour_info(:callbacks), do: @impl(true)
  @doc false
  def format_status(status) do
    status
    |> update_present(:message, &redact_auth_call/1)
    |> update_present(:log, fn
      log when is_list(log) -> Enum.map(log, &redact_log_event/1)
      other -> other
    end)
  end

  defp update_present(map, key, fun) do
    case map do
      %{^key => value} -> %{map | key => fun.(value)}
      _ -> map
    end
  end

  defp redact_auth_call({:cdp_call, "Fetch.continueWithAuth", _params, timeout, sid}),
    do: {:cdp_call, "Fetch.continueWithAuth", :redacted, timeout, sid}

  defp redact_auth_call(request), do: request

  defp redact_log_event({:in, {:"$gen_call", from, request}}),
    do: {:in, {:"$gen_call", from, redact_auth_call(request)}}

  defp redact_log_event(event), do: event

  @impl true
  def handle_call({:cdp_call, method, params, timeout, session_id}, from, state) do
    id = state.next_id

    if crash_gated?(state, method, session_id) do
      {:reply, {:error, :target_crashed}, state}
    else
      case encode(method, params, id, session_id) do
        {:ok, payload} -> send_call(payload, method, timeout, session_id, from, state)
        {:error, reason} -> {:reply, {:error, {:invalid_args, reason}}, state}
      end
    end
  end

  def handle_call({:crashed?, session_id}, _from, state),
    do: {:reply, is_map_key(state.crashed, session_id), state}

  def handle_call({:subscribe, :all, session_id, pid}, _from, state) do
    state = monitor_subscriber(state, pid)
    {:reply, :ok, %{state | all_subscribers: add_filter(state.all_subscribers, pid, session_id)}}
  end

  def handle_call({:subscribe, method, session_id, pid}, _from, state) do
    state = monitor_subscriber(state, pid)

    subs =
      Map.update(
        state.subscribers,
        method,
        %{pid => MapSet.new([session_id])},
        &add_filter(&1, pid, session_id)
      )

    {:reply, :ok, %{state | subscribers: subs}}
  end

  def handle_call({:unsubscribe, :all, pid}, _from, state) do
    state = %{state | all_subscribers: Map.delete(state.all_subscribers, pid)}
    {:reply, :ok, demonitor_if_orphaned(state, pid)}
  end

  def handle_call({:unsubscribe, method, pid}, _from, state) do
    subs = Map.update(state.subscribers, method, %{}, &Map.delete(&1, pid))
    state = %{state | subscribers: subs}
    {:reply, :ok, demonitor_if_orphaned(state, pid)}
  end

  def handle_call({:await_event, matcher, timeout, session_id}, {caller, _tag} = from, state) do
    {:noreply, add_waiter(state, {matcher, session_id, from}, timeout, caller)}
  end

  def handle_call({:await_event_async, matcher, timeout, session_id, ref}, {caller, _}, state) do
    {:reply, :ok, add_waiter(state, {matcher, session_id, {:async, ref}}, timeout, caller)}
  end

  @impl true
  def handle_cast({:cancel_await, ref}, state) do
    case pop_waiter(state.waiters, {:async, ref}) do
      {nil, _waiters} ->
        {:noreply, state}

      {{_matcher, _sid, to, timer}, waiters} ->
        cancel_timer(timer)
        {:noreply, forget_waiters(%{state | waiters: waiters}, [to])}
    end
  end

  @impl true
  def handle_info({:call_timeout, id}, state) do
    case Map.pop(state.pending, id) do
      {nil, _} ->
        {:noreply, state}

      {{from, method, _timer, _session_id}, pending} ->
        GenServer.reply(from, {:error, {:timeout, method}})
        {:noreply, %{state | pending: pending}}
    end
  end

  def handle_info({:waiter_timeout, from}, state) do
    case pop_waiter(state.waiters, from) do
      {nil, _waiters} ->
        {:noreply, state}

      {_waiter, waiters} ->
        reply_waiter(from, {:error, {:timeout, :await_event}})
        {:noreply, forget_waiters(%{state | waiters: waiters}, [from])}
    end
  end

  # A subscriber process died without unsubscribing: drop it from every
  # subscription and forget its monitor, so dead pids can't accumulate. Must come
  # before the catch-all clause, which would otherwise feed it to WebSocket.stream.
  # A dead waiter caller is dropped the same way: with nobody left to receive its
  # outcome, it would otherwise run its matcher on every event until its timeout.
  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    {:noreply, state |> drop_dead_waiter(ref) |> drop_subscriber(pid)}
  end

  # A linked process — our owner (e.g. CDPEx.Browser) — went down. Stop too, so
  # terminate/2 closes the socket. This makes cleanup unconditional even when the
  # owner skips its own terminate/2 (a :brutal_kill, or a crash before cleanup);
  # otherwise the connection would linger with an open socket until Chrome drops it.
  def handle_info({:EXIT, _pid, reason}, state) do
    {:stop, reason, state}
  end

  # Any other message is an inbound WebSocket transport frame.
  def handle_info(message, state) do
    case WebSocket.stream(state.conn, message) do
      {:ok, conn, responses} ->
        state = %{state | conn: conn}

        case Protocol.decode_frames(state.websocket, responses, state.ref) do
          {:ok, websocket, frames} ->
            dispatch_frames(frames, %{state | websocket: websocket})

          {:error, reason} ->
            stop_ws_closed(state, reason)
        end

      {:error, conn, reason, _responses} ->
        stop_ws_closed(%{state | conn: conn}, reason)

      :unknown ->
        {:noreply, state}
    end
  end

  @impl true
  def terminate(reason, state) do
    # Single fail point for every stop path (socket drop, close/1, owner exit):
    # reply to in-flight callers/waiters with the documented {:ws_closed, _} shape
    # (not the less precise :noproc they'd otherwise get from the dying process)
    # and cancel their timers so none fire into a dead mailbox.
    fail_all_pending(state, ws_closed_reason(reason))

    # Best-effort graceful close; the socket may already be gone.
    with %{websocket: ws, conn: conn, ref: ref} when not is_nil(ws) <- state,
         {:ok, _ws, data} <- WebSocket.encode(ws, :close),
         {:ok, conn} <- WebSocket.stream_request_body(conn, ref, data) do
      HTTP.close(conn)
    end

    :ok
  rescue
    _ -> :ok
  end

  # Map a stop reason to the {:ws_closed, _} reason reported to in-flight callers.
  defp ws_closed_reason({:shutdown, {:ws_closed, reason}}), do: {:ws_closed, reason}
  defp ws_closed_reason(_), do: {:ws_closed, :closed}

  # A dropped socket is a controlled end of this connection's life, not a crash:
  # stop under `:shutdown` (so OTP emits no crash report) carrying the clean
  # `{:ws_closed, reason}` shape — terminate/2 is the single place that fails the
  # pending callers. The owning Browser sees the reason via its monitor.
  defp stop_ws_closed(state, reason) do
    Telemetry.error(reason, :ws_closed)
    {:stop, {:shutdown, {:ws_closed, reason}}, state}
  end

  # ── frame dispatch ──────────────────────────────────────────────────────────

  # Process a batch of decoded frames. A peer close frame ends the connection:
  # dispatch everything before it (so any final replies/events still land), then
  # fail remaining callers with {:ws_closed, _} and stop — otherwise a graceful
  # close would be silently dropped and callers would only time out.
  defp dispatch_frames(frames, state) do
    {pre, rest} = Enum.split_while(frames, &(not close_frame?(&1)))
    state = Enum.reduce(pre, state, &dispatch/2)

    cond do
      # A failed pong write (recorded by pong/2 during the reduce) means the
      # socket is dead — stop now, mirroring a failed command write, rather than
      # running on it until the next ws_send notices.
      state.ws_send_error ->
        stop_ws_closed(state, state.ws_send_error)

      match?([_ | _], rest) ->
        stop_ws_closed(state, close_reason(hd(rest)))

      true ->
        {:noreply, state}
    end
  end

  defp close_frame?({:close, _code, _reason}), do: true
  defp close_frame?(_frame), do: false

  defp close_reason({:close, code, reason}), do: {:peer_closed, code, reason}

  defp dispatch(frame, state) do
    case Protocol.classify(frame) do
      {:reply, id, _session_id, result} -> dispatch_reply(id, result, state)
      {:event, method, session_id, params} -> dispatch_event(method, session_id, params, state)
      {:ping, data} -> pong(state, data)
      :ignore -> state
    end
  end

  defp dispatch_reply(id, result, state) do
    case Map.pop(state.pending, id) do
      {nil, _} ->
        state

      {{from, method, timer, session_id}, pending} ->
        cancel_timer(timer)
        GenServer.reply(from, normalize_reply(result, method, session_id))
        recovered(%{state | pending: pending}, method, session_id, result)
    end
  end

  # Chrome queues a call to a crashed renderer until a new document replaces it, so it
  # would only time out: it fails at once. A navigation is what brings the renderer back.
  defp crash_gated?(state, method, session_id) do
    is_map_key(state.crashed, session_id) and method not in @recovering_methods and
      not browser_served?(method)
  end

  # Served by the browser process, so a crash neither refuses nor fails them (a recovery
  # navigation's request can pause in Fetch). Other domains may answer too
  # (Network.getCookies does), but which do is Chrome's internals; Runtime, DOM and
  # Input hang, so only these two are trusted.
  defp browser_served?(method), do: String.starts_with?(method, ["Target.", "Fetch."])

  # Only a navigation Chrome accepted brings up a new renderer; one it rejected (an
  # invalid URL, an errorText) leaves the crashed one in place.
  defp recovered(state, method, session_id, {:ok, result})
       when method in @recovering_methods and not is_map_key(result, "errorText"),
       do: %{state | crashed: Map.delete(state.crashed, session_id)}

  defp recovered(state, _method, _session_id, _result), do: state

  defp normalize_reply({:ok, result}, _method, _session_id), do: {:ok, result}

  # Chrome's only -32001 is "Session with given id not found": the session is gone.
  defp normalize_reply({:error, %{"code" => @session_not_found}}, _method, session_id)
       when is_binary(session_id) do
    {:error, {:session_closed, session_id}}
  end

  defp normalize_reply({:error, error}, method, _session_id),
    do: {:error, {:cdp_error, method, error}}

  defp dispatch_event(method, session_id, params, state) do
    state
    |> fail_detached_session(method, params)
    |> track_crash(method, session_id)
    |> notify_waiters(session_id, params)
    |> notify_subscribers(method, session_id, params)
  end

  # Chrome never answers a call that was in flight on a session when it detached,
  # nor fires an event a waiter on it is parked for: fail both now rather than
  # leave them to their own timeouts.
  defp fail_detached_session(state, "Target.detachedFromTarget", %{"sessionId" => sid})
       when is_binary(sid) do
    state = %{state | crashed: Map.delete(state.crashed, sid)}
    fail_session(state, sid, {:error, {:session_closed, sid}})
  end

  defp fail_detached_session(state, _method, _params), do: state

  # Likewise a crashed renderer: nothing it serves in flight is answered and no event a
  # waiter is parked for comes until a navigation brings up a new one. A navigation in
  # flight fails too, unlike a later one: Chrome aborts it (net::ERR_ABORTED, measured),
  # and :target_crashed names the cause.
  defp track_crash(%{page_socket?: false} = state, "Inspector.targetCrashed", nil), do: state

  defp track_crash(state, "Inspector.targetCrashed", sid) do
    state = %{state | crashed: Map.put(state.crashed, sid, true)}
    fail_session(state, sid, {:error, :target_crashed}, &(not browser_served?(&1)))
  end

  # A new renderer is up, whoever brought it: our navigation, another client's reload,
  # or a navigation that failed but still committed Chrome's error page.
  defp track_crash(state, "Inspector.targetReloadedAfterCrash", sid),
    do: %{state | crashed: Map.delete(state.crashed, sid)}

  defp track_crash(state, _method, _sid), do: state

  defp fail_session(state, sid, reason, fails? \\ fn _method -> true end) do
    {gone, pending} =
      Map.split_with(state.pending, fn {_id, {_from, method, _timer, entry_sid}} ->
        entry_sid == sid and fails?.(method)
      end)

    {dead, waiters} = Enum.split_with(state.waiters, fn waiter -> elem(waiter, 1) == sid end)

    Enum.each(gone, fn {_id, {from, _method, timer, _sid}} ->
      cancel_timer(timer)
      GenServer.reply(from, reason)
    end)

    Enum.each(dead, fn {_matcher, _sid, from, timer} ->
      cancel_timer(timer)
      reply_waiter(from, reason)
    end)

    forget_waiters(%{state | pending: pending, waiters: waiters}, Enum.map(dead, &elem(&1, 2)))
  end

  defp notify_waiters(state, event_session_id, params) do
    {matched, kept} =
      Enum.split_with(state.waiters, fn {matcher, want_session_id, _from, _timer} ->
        session_match?(want_session_id, event_session_id) and safe_match(matcher, params)
      end)

    Enum.each(matched, fn {_matcher, _sid, from, timer} ->
      cancel_timer(timer)
      reply_waiter(from, {:ok, params})
    end)

    forget_waiters(%{state | waiters: kept}, Enum.map(matched, &elem(&1, 2)))
  end

  defp add_waiter(state, {matcher, session_id, to}, timeout, caller) do
    timer = arm_timeout({:waiter_timeout, to}, timeout)

    %{
      state
      | waiters: [{matcher, session_id, to, timer} | state.waiters],
        waiter_monitors: Map.put(state.waiter_monitors, to, Process.monitor(caller))
    }
  end

  # Demonitors the callers of waiters that just ended, so a long-lived caller doesn't
  # pile up monitors. [:flush] drops a :DOWN already in the mailbox.
  defp forget_waiters(state, tos) do
    {mons, waiter_monitors} = Map.split(state.waiter_monitors, tos)
    Enum.each(mons, fn {_to, mon} -> Process.demonitor(mon, [:flush]) end)
    %{state | waiter_monitors: waiter_monitors}
  end

  defp drop_dead_waiter(state, mon) do
    case Enum.find(state.waiter_monitors, fn {_to, m} -> m == mon end) do
      nil ->
        state

      {to, _mon} ->
        {waiter, waiters} = pop_waiter(state.waiters, to)
        if waiter, do: cancel_timer(elem(waiter, 3))
        %{state | waiters: waiters, waiter_monitors: Map.delete(state.waiter_monitors, to)}
    end
  end

  # A session-less waiter (`nil`) matches any event — preserving the default
  # behavior; a session-scoped waiter only matches its own session's events.
  defp session_match?(nil, _event_session_id), do: true
  defp session_match?(session_id, session_id), do: true
  defp session_match?(_want, _event), do: false

  defp notify_subscribers(state, method, session_id, params) do
    method_subs = Map.get(state.subscribers, method, %{})
    scopes = delivery_scopes(method, session_id, params)

    # A pid may hold several session filters for one method (e.g. observing two
    # `:session` pages on the shared connection) and may also be an `:all`
    # subscriber. Union the filter sets per pid so delivery is most-permissive — a
    # nil filter or any matching session delivers — and each pid gets one send.
    method_subs
    |> Map.merge(state.all_subscribers, fn _pid, fs1, fs2 -> MapSet.union(fs1, fs2) end)
    |> Enum.each(fn {pid, filters} ->
      if delivered?(filters, scopes) do
        send(pid, {:cdp_event, self(), method, params, session_id})
      end
    end)

    state
  end

  defp delivered?(filters, scopes) do
    Enum.any?(filters, fn filter -> Enum.any?(scopes, &session_match?(filter, &1)) end)
  end

  # Chrome reports a session's detach on the session that attached it, so a
  # subscription scoped to the detached session also receives its own detach.
  defp delivery_scopes("Target.detachedFromTarget", session_id, %{"sessionId" => detached})
       when is_binary(detached) do
    [session_id, detached]
  end

  defp delivery_scopes(_method, session_id, _params), do: [session_id]

  defp safe_match(matcher, params) do
    matcher.(params)
  rescue
    _ -> false
  catch
    # A caller-supplied matcher runs inside this connection process; a throw or
    # exit (not just a raise) must be contained here too, or it would take down
    # the socket owner and every other caller sharing it.
    :throw, _ -> false
    :exit, _ -> false
  end

  # ── subscriber lifecycle ────────────────────────────────────────────────────

  # Add a session filter to a pid's set in a `%{pid => MapSet<filter>}` map,
  # creating the set on first subscribe. Re-subscribing a pid for another session
  # accumulates filters rather than overwriting (so one process can scope-observe
  # several sessions on the shared connection).
  defp add_filter(map, pid, session_id) do
    Map.update(map, pid, MapSet.new([session_id]), &MapSet.put(&1, session_id))
  end

  # Monitor a subscriber the first time it subscribes, so we learn if it dies.
  # At most one monitor per pid, however many methods it subscribes to.
  defp monitor_subscriber(state, pid) do
    if Map.has_key?(state.monitors, pid) do
      state
    else
      ref = Process.monitor(pid)
      %{state | monitors: Map.put(state.monitors, pid, ref)}
    end
  end

  # After an unsubscribe, release our monitor once the pid has no subscriptions
  # left — otherwise we'd hold a monitor for a fully-unsubscribed process.
  defp demonitor_if_orphaned(state, pid) do
    if subscribed_anywhere?(state, pid) do
      state
    else
      case Map.pop(state.monitors, pid) do
        {nil, _monitors} ->
          state

        {ref, monitors} ->
          _ = Process.demonitor(ref, [:flush])
          %{state | monitors: monitors}
      end
    end
  end

  defp subscribed_anywhere?(state, pid) do
    Map.has_key?(state.all_subscribers, pid) or
      Enum.any?(state.subscribers, fn {_method, subs} -> Map.has_key?(subs, pid) end)
  end

  # Remove a (dead) subscriber from every subscription and forget its monitor.
  defp drop_subscriber(state, pid) do
    subscribers =
      Map.new(state.subscribers, fn {method, subs} -> {method, Map.delete(subs, pid)} end)

    %{
      state
      | subscribers: subscribers,
        all_subscribers: Map.delete(state.all_subscribers, pid),
        monitors: Map.delete(state.monitors, pid)
    }
  end

  # ── websocket plumbing ──────────────────────────────────────────────────────

  defp ws_send(state, data) do
    # Protocol.encode returns iodata; WebSocket.encode requires a binary
    # text payload (its guard is is_binary/1), so flatten before framing.
    text = IO.iodata_to_binary(data)

    # Handle each step separately rather than a shared `else`: encode fails with
    # {:error, websocket, _} and stream_request_body with {:error, conn, _}. A
    # combined clause would need to match %Mint.WebSocket{} to tell them apart,
    # which breaks the struct's opaqueness (dialyzer). Splitting sidesteps that.
    case WebSocket.encode(state.websocket, {:text, text}) do
      {:ok, websocket, frame} ->
        state = %{state | websocket: websocket}

        case WebSocket.stream_request_body(state.conn, state.ref, frame) do
          {:ok, conn} -> {:ok, %{state | conn: conn}}
          {:error, conn, reason} -> {:error, %{state | conn: conn}, {:ws_send, reason}}
        end

      {:error, websocket, reason} ->
        {:error, %{state | websocket: websocket}, {:ws_encode, reason}}
    end
  end

  defp pong(state, data) do
    case WebSocket.encode(state.websocket, {:pong, data}) do
      {:ok, websocket, frame} ->
        case WebSocket.stream_request_body(state.conn, state.ref, frame) do
          {:ok, conn} ->
            %{state | websocket: websocket, conn: conn}

          # A failed pong write means the socket is dead. Record it so
          # dispatch_frames/2 stops the connection (mirroring ws_send/2's failure
          # handling) rather than running on a broken socket until the next
          # command write notices.
          {:error, conn, reason} ->
            %{state | websocket: websocket, conn: conn, ws_send_error: {:ws_send, reason}}
        end

      {:error, websocket, reason} ->
        %{state | websocket: websocket, ws_send_error: {:ws_encode, reason}}
    end
  end

  defp recv_upgrade(conn, ref, timeout) do
    # headers starts as [] (not nil) so its type stays a proper header list — this
    # lets Dialyzer prove the WebSocket.new/4 success branch in init/1 is reachable
    # (Mint's opaque types otherwise infer a nil header and flag it impossible).
    recv_upgrade(conn, ref, deadline(timeout), nil, [], false)
  end

  defp recv_upgrade(conn, _ref, _deadline, status, headers, true)
       when not is_nil(status) and is_list(headers) do
    {:ok, conn, status, headers}
  end

  defp recv_upgrade(conn, ref, deadline, status, headers, done) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, conn, :upgrade_timeout}
    else
      receive do
        message ->
          case WebSocket.stream(conn, message) do
            {:ok, conn, responses} ->
              {status, headers, done} = apply_upgrade(responses, ref, {status, headers, done})
              recv_upgrade(conn, ref, deadline, status, headers, done)

            {:error, conn, reason, _responses} ->
              {:error, conn, {:ws_stream, reason}}

            :unknown ->
              recv_upgrade(conn, ref, deadline, status, headers, done)
          end
      after
        remaining -> {:error, conn, :upgrade_timeout}
      end
    end
  end

  defp apply_upgrade(responses, ref, acc) do
    Enum.reduce(responses, acc, fn
      {:status, ^ref, status}, {_s, h, d} -> {status, h, d}
      {:headers, ^ref, headers}, {s, h, d} -> {s, h ++ headers, d}
      {:done, ^ref}, {s, h, _d} -> {s, h, true}
      _other, acc -> acc
    end)
  end

  # ── helpers ─────────────────────────────────────────────────────────────────

  # Encoding runs in this process, so an unencodable param (a non-UTF-8 binary, a pid)
  # must not raise here: that would take the connection down with every page on it.
  defp encode(method, params, id, session_id) do
    {:ok, Protocol.encode(method, params, id, session_id)}
  rescue
    error in [Jason.EncodeError, Elixir.Protocol.UndefinedError] -> {:error, error}
  end

  defp send_call(payload, method, timeout, session_id, from, state) do
    id = state.next_id

    case ws_send(state, payload) do
      {:ok, state} ->
        timer = arm_timeout({:call_timeout, id}, timeout)
        pending = Map.put(state.pending, id, {from, method, timer, session_id})
        {:noreply, %{state | next_id: id + 1, pending: pending}}

      {:error, state, reason} ->
        # A failed socket write means this connection can no longer be trusted:
        # reply with the documented {:ws_closed, _} shape (not the internal
        # {:ws_send,_}/{:ws_encode,_} tuple), fail any other pending callers, and
        # stop — so the next caller doesn't keep trying on a dead socket.
        GenServer.reply(from, {:error, {:ws_closed, reason}})
        stop_ws_closed(state, reason)
    end
  end

  defp fail_all_pending(state, reason) do
    Enum.each(state.pending, fn {_id, {from, _method, timer, _session_id}} ->
      cancel_timer(timer)
      GenServer.reply(from, {:error, reason})
    end)

    # Reply waiters with the real failure reason (e.g. {:ws_closed, _}), not
    # {:error, :timeout} — a dropped socket must be distinguishable from a page
    # that simply never fired the awaited event.
    Enum.each(state.waiters, fn {_matcher, _session_id, from, timer} ->
      cancel_timer(timer)
      reply_waiter(from, {:error, reason})
    end)
  end

  defp reply_waiter({:async, ref}, result) do
    _ = send(ref, {:cdp_await, ref, result})
    :ok
  end

  defp reply_waiter(from, result), do: GenServer.reply(from, result)

  defp pop_waiter(waiters, from) do
    case Enum.split_with(waiters, fn {_m, _sid, f, _t} -> f == from end) do
      {[waiter | _], rest} -> {waiter, rest}
      {[], rest} -> {nil, rest}
    end
  end

  # Process.send_after/3 only accepts a non-negative integer delay. Map :infinity
  # to "no deadline" (a nil timer, which cancel_timer/1 tolerates) and a negative
  # delay (an already-elapsed computed deadline) to an immediate 0 — so no
  # bad-but-plausible timeout value can raise inside the GenServer and crash it.
  defp arm_timeout(_msg, :infinity), do: nil

  defp arm_timeout(msg, timeout) when is_integer(timeout) and timeout < 0,
    do: Process.send_after(self(), msg, 0)

  defp arm_timeout(msg, timeout), do: Process.send_after(self(), msg, timeout)

  defp cancel_timer(nil), do: :ok

  defp cancel_timer(timer) do
    # Process.cancel_timer returns time-left | false; we only call it for the
    # side effect, so normalise to :ok (otherwise the union return is flagged as
    # an unmatched value under --warnings-as-errors).
    _ = Process.cancel_timer(timer)
    :ok
  end

  defp registration_timeout(:infinity), do: :infinity
  defp registration_timeout(timeout), do: max(timeout, 50)

  defp call_deadline(:infinity), do: :infinity
  defp call_deadline(timeout) when is_integer(timeout), do: timeout + 1_000

  defp deadline(timeout), do: System.monotonic_time(:millisecond) + timeout
end
