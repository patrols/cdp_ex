defmodule CDPEx.Page do
  @moduledoc """
  A page (tab) handle and the operations you run against it.

  A `CDPEx.Page` is a lightweight struct — not a process — holding the page's
  `CDPEx.Connection` pid and target id. Operations are functions over that
  connection, so the OTP properties (supervision, crash isolation) live in the
  connection/browser layer while page calls stay ergonomic.

  Obtain one with `CDPEx.new_page/2`. If the underlying page goes away (closed, or
  its connection dropped), operations return `{:error, :noproc}` and you should
  open a fresh page. On a `:session` page, whose connection is the shared browser
  socket and outlives it, a closed or detached target returns
  `{:error, {:session_closed, session_id}}` instead.

  If the page's renderer crashes (out of memory, `chrome://crash`), the calls in
  flight on it, a `navigate/3`, `wait_for_navigation/2` or `wait_for_network_idle/2`
  waiting on it included, return `{:error, :target_crashed}` at once, and so does
  every later call or wait until the page is navigated again: `navigate/3` brings up
  a new renderer, and the page works as before. Navigate first, then reconfigure:
  `set_user_agent/3`, `set_extra_headers/3` and the cookie calls are refused until
  that navigation succeeds. Closing the page and opening a fresh one works too.

  ## Operations

    * **Navigation** — `navigate/3`, `wait_for_navigation/2`
    * **Evaluation** — `evaluate/3`, `call_function/4`, `html/2`
    * **Waiting** — `wait_for_selector/3`, `wait_for_function/3`
    * **Elements** — `text/3`, `attribute/4`, `visible?/3`, `click/3`, `click_text/3`, `type/4`, `press/4`
    * **Scrolling** — `scroll/3`
    * **Capture** — `screenshot/2`, `pdf/2`
    * **Emulation** — `set_viewport/4`, `set_user_agent/3`
    * **Cookies & headers** — `cookies/2`, `set_cookies/3`, `clear_cookies/2`, `set_extra_headers/3`
    * **Network** — `observe_network/2`, `stop_observing_network/2`, `response_body/3`
    * **Interception** — `enable_request_interception/2`, `disable_request_interception/2`, `continue_request/3`, `fulfill_request/3`, `fail_request/3`
    * **Auth** — `authenticate/4` (proxy / HTTP Basic challenges)
  """

  alias CDPEx.Browser
  alias CDPEx.Connection
  alias CDPEx.ProcessLabel
  alias CDPEx.Protocol
  alias CDPEx.Secret
  alias CDPEx.Telemetry

  require Logger

  @navigate_timeout 30_000
  @evaluate_timeout 15_000
  @selector_timeout 5_000
  @screenshot_timeout 30_000
  @command_timeout 10_000
  @click_poll_interval 100
  @probe_timeout 2_000
  @retryable_locate [:selector_not_found, :text_not_found, :not_clickable]
  # All -32000: a context that never existed (the script didn't run) vs one torn down mid-call.
  @context_not_found ["Cannot find context", "Cannot find default execution context"]
  @context_torn_down ["Execution context was destroyed", "Inspected target navigated or closed"]
  @context_missing @context_not_found ++ @context_torn_down
  # Slack past a capture/wait helper's own deadline before run_in_helper/4 force-kills it.
  # The helper bounds every op by the deadline, so it returns on its own well within this;
  # the grace is a last-resort net (generous, to never pre-empt a merely-slow helper under
  # the scheduler starvation these deadlines guard against).
  @helper_grace 5_000

  # Named keys supported by press/4, with the CDP fields Input.dispatchKeyEvent
  # needs for default actions to fire (Enter submits, Tab moves focus, etc.).
  @keymap %{
    # `text: "\r"` is required for Enter's default action (implicit form submit) to
    # fire under Input.dispatchKeyEvent; a bare keyDown is treated as a raw key.
    "Enter" => %{"key" => "Enter", "code" => "Enter", "windowsVirtualKeyCode" => 13, "text" => "\r"},
    "Tab" => %{"key" => "Tab", "code" => "Tab", "windowsVirtualKeyCode" => 9},
    "Escape" => %{"key" => "Escape", "code" => "Escape", "windowsVirtualKeyCode" => 27},
    "Backspace" => %{"key" => "Backspace", "code" => "Backspace", "windowsVirtualKeyCode" => 8},
    "Delete" => %{"key" => "Delete", "code" => "Delete", "windowsVirtualKeyCode" => 46},
    "ArrowUp" => %{"key" => "ArrowUp", "code" => "ArrowUp", "windowsVirtualKeyCode" => 38},
    "ArrowDown" => %{"key" => "ArrowDown", "code" => "ArrowDown", "windowsVirtualKeyCode" => 40},
    "ArrowLeft" => %{"key" => "ArrowLeft", "code" => "ArrowLeft", "windowsVirtualKeyCode" => 37},
    "ArrowRight" => %{"key" => "ArrowRight", "code" => "ArrowRight", "windowsVirtualKeyCode" => 39},
    "Home" => %{"key" => "Home", "code" => "Home", "windowsVirtualKeyCode" => 36},
    "End" => %{"key" => "End", "code" => "End", "windowsVirtualKeyCode" => 35}
  }

  @lifecycle_method "Page.lifecycleEvent"
  @target_detached "Target.detachedFromTarget"
  @target_crashed "Inspector.targetCrashed"
  @request_will_be_sent "Network.requestWillBeSent"
  @response_received "Network.responseReceived"
  @loading_finished "Network.loadingFinished"
  @loading_failed "Network.loadingFailed"
  @network_events [@request_will_be_sent, @response_received]
  # In-flight accounting for wait_for_network_idle/2: requestWillBeSent (+1),
  # loadingFinished / loadingFailed (−1). responseReceived is deliberately excluded.
  @idle_events [@request_will_be_sent, @loading_finished, @loading_failed]
  @fetch_paused "Fetch.requestPaused"

  @enforce_keys [:browser, :conn, :target_id]
  defstruct [:browser, :conn, :target_id, :session_id]

  @type t :: %__MODULE__{
          browser: pid(),
          conn: pid(),
          target_id: String.t(),
          session_id: String.t() | nil
        }

  @doc """
  Navigates to `url` and (by default) waits until the network is almost idle.

  Returns `{:ok, page}` so it pipelines with `with`. The readiness wait is
  best-effort: if it times out, navigation still returns `{:ok, page}` (the page
  may simply be slow); a hard navigation error returns `{:error, _}`. The milestone
  is matched to *this* navigation's document (by `loaderId`) — or to a document that
  replaces it before it settles, such as a `<meta http-equiv="refresh">` target — so a
  late lifecycle event from the page's previous document (e.g. the `about:blank` a
  fresh page starts on) can't end the wait early, and a client-side redirect doesn't
  stall it until the deadline.

  ## Capturing the document response

  Pass `response: true` to also get the main document's HTTP outcome — a clean signal
  for "did I land on the real page", versus a 403 wall / 404 / redirect-to-login that
  all otherwise look like success:

      {:ok, page, %{status: 200, url: final_url}} = Page.navigate(page, url, response: true)

  `status` is the HTTP status and `url` is the **final** URL after redirects,
  correlated to *this* navigation's main document by its `loaderId` (not "the first
  `Document` response seen"). This lazily enables the `Network` domain (and leaves it
  enabled). If no main document response arrives before the wait ends, it returns
  `{:error, {:no_document_response, url}}` (e.g. a same-document/hash navigation that
  loads no new document, or a connection that never produced an HTTP response — though
  the latter usually surfaces earlier as `{:navigate, _}`).

  `response: true` captures the document response in a short-lived helper process with
  its own `Network.responseReceived` subscription, so it composes safely with
  `observe_network/2` on the same page — the caller's subscription and any buffered
  events are left untouched. A normal connection drop still surfaces as
  `{:error, :noproc}` / `{:error, {:ws_closed, _}}` (a `:session` page's detach as
  `{:error, {:session_closed, sid}}`); only an abnormal crash of that
  internal helper returns `{:error, {:capture_failed, reason}}`.

  Options:
    * `:wait_until` — `:network_almost_idle` (default), `:load`, or `:none`
    * `:response` — `true` to also return `%{status, url}` (default `false`). On a page
      whose renderer crashed, the lazy `Network.enable` is refused, so it first navigates
      to `about:blank` to bring up a new renderer (within the same `:timeout`), then
      navigates to `url` and captures its response; `url` loads only once. If that
      recovery navigation fails, its error is returned, so a `{:navigate, _}` error may
      come from it rather than from `url`. The recovery leaves an `about:blank` history
      entry before `url` (a later back navigation lands there) and emits that document's
      frame and lifecycle events. A recovery that runs out of `:timeout` but that Chrome
      accepts late leaves the page refusing calls with `:target_crashed` until the next
      navigation, so retrying recovers it.
    * `:timeout` — overall ceiling in ms (default 30_000); spans the lazy `Network.enable`,
      the event subscription, the navigation, and the readiness/capture wait
  """
  @spec navigate(t(), String.t(), keyword()) ::
          {:ok, t()}
          | {:ok, t(), %{status: non_neg_integer(), url: String.t()}}
          | {:error, term()}
  def navigate(%__MODULE__{} = page, url, opts \\ []) do
    Telemetry.span(:navigate, %{url: url}, fn ->
      result = do_navigate(page, url, opts)
      {result, navigate_metadata(url, result)}
    end)
  end

  defp do_navigate(page, url, opts) do
    timeout = Keyword.get(opts, :timeout, @navigate_timeout)
    wait_until = Keyword.get(opts, :wait_until, :network_almost_idle)

    if Keyword.get(opts, :response, false) do
      navigate_capturing_response(page, url, wait_until, timeout)
    else
      navigate_with_wait(page, url, wait_until, timeout)
    end
  end

  # Span :stop metadata for navigate/3: status + final_url are populated only on the
  # response:true 3-tuple; an error tuple flows through :stop with :error set.
  defp navigate_metadata(url, {:ok, _page, resp}),
    do: %{url: url, status: resp.status, final_url: resp.url}

  defp navigate_metadata(url, {:ok, _page}), do: %{url: url, status: nil, final_url: nil}

  defp navigate_metadata(url, {:error, reason}),
    do: %{url: url, status: nil, final_url: nil, error: reason}

  # `:none` is a single Page.navigate call with no subscribe/wait step, so there is no
  # multi-step budget to share — it uses the raw timeout directly (the other clauses thread
  # an absolute deadline because they span subscribe + navigate + wait).
  defp navigate_with_wait(page, url, :none, timeout) do
    case do_call(page, "Page.navigate", %{"url" => url}, timeout) do
      {:ok, %{"errorText" => error}} -> {:error, {:navigate, error}}
      {:ok, _result} -> {:ok, page}
      {:error, _} = error -> error
    end
  end

  defp navigate_with_wait(page, url, wait_until, timeout) do
    name = lifecycle_name(wait_until)
    deadline = System.monotonic_time(:millisecond) + timeout

    # Issue the navigate (after subscribing — see subscribe_then_await/4) and wait
    # for its lifecycle milestone. The readiness wait is best-effort: a timeout
    # still returns {:ok, page} (the page may just be slow); a dead connection does not.
    # One deadline spans subscribe + navigate + the wait, so :timeout is a true ceiling.
    trigger = fn ->
      case do_call(page, "Page.navigate", %{"url" => url}, remaining(deadline)) do
        {:ok, %{"errorText" => error}} -> {:error, {:navigate, error}}
        {:ok, result} -> {:ok, result["loaderId"], result["frameId"]}
        {:error, _} = error -> error
      end
    end

    case subscribe_then_await(page, name, deadline, trigger) do
      :reached ->
        {:ok, page}

      :timeout ->
        Logger.debug("[CDPEx.Page] readiness wait (#{name}) timed out; returning best-effort")
        {:ok, page}

      {:down, reason} ->
        {:error, down_reason(reason)}

      {:error, _} = error ->
        error
    end
  end

  # Like navigate_with_wait/4 but also captures the main-document Network.responseReceived
  # (HTTP status + final URL) for THIS navigation. Kept separate so the default path
  # stays untouched. Requires the Network domain; enables it lazily. The capture itself
  # runs in an isolated helper process (run_in_helper/4) so it never disturbs a
  # same-process observe_network/2 subscription (#42).
  defp navigate_capturing_response(page, url, wait_until, timeout) do
    # Validate :wait_until up front (lifecycle_name/1 raises on a bad value) so an
    # invalid option never enables Network / spawns the helper first — matching the
    # default path, which validates before any side effect.
    milestone = if wait_until == :none, do: nil, else: lifecycle_name(wait_until)
    deadline = System.monotonic_time(:millisecond) + timeout

    # One deadline spans enable + subscribe + navigate + the capture wait, so :timeout is a
    # true overall ceiling (mirrors wait_for_response/3 and wait_for_network_idle/2).
    with :ok <- enable_network_recovering(page, deadline) do
      run_in_helper(
        fn -> run_capture(page, url, milestone, deadline) end,
        :capture_failed,
        deadline,
        {:cdp_page_helper, :capture, page.target_id}
      )
    end
  end

  # A crashed renderer refuses Network.enable (unsent, so no probe is needed first), and
  # the capture can't navigate without it: an about:blank navigation brings up a new
  # renderer, so the caller's URL still loads only once.
  defp enable_network_recovering(page, deadline) do
    case ensure_network(page, remaining(deadline)) do
      {:error, :target_crashed} ->
        with :ok <- recover_renderer(page, deadline), do: ensure_network(page, remaining(deadline))

      other ->
        other
    end
  end

  defp recover_renderer(page, deadline) do
    case do_call(page, "Page.navigate", %{"url" => "about:blank"}, remaining(deadline)) do
      {:ok, %{"errorText" => error}} -> {:error, {:navigate, error}}
      {:ok, _result} -> :ok
      {:error, _} = error -> error
    end
  end

  # Run a capture/wait body (`fun`) in its own short-lived, monitored process and return
  # its result. The body subscribes to its CDP events on *the helper's* pid and drains
  # *the helper's* mailbox, so a caller that is also running observe_network/2 on this page
  # keeps its subscription and its buffered events intact (#42, #48). Connection monitors
  # every subscriber and drops it on :DOWN, so the helper's subscriptions are released when
  # it exits — no explicit unsubscribe. `fun` must bound every blocking op it makes against
  # `deadline` (subscribe_each + the CDP calls carry `remaining(deadline)`; the await loops
  # monitor the conn and honour `deadline`), so it returns on its own within the budget;
  # `after remaining(deadline) + @helper_grace` is a last-resort net that force-kills a body
  # that ignores the deadline, so the caller never blocks past the ceiling. A helper that
  # crashes before replying (a should-never-happen bug) surfaces as {:error, {on_crash, reason}}.
  defp run_in_helper(fun, on_crash, deadline, label) when is_function(fun, 0) do
    parent = self()
    tag = make_ref()

    {helper, mon} =
      spawn_monitor(fn ->
        ProcessLabel.set(label)
        send(parent, {tag, fun.()})
      end)

    receive do
      {^tag, result} ->
        Process.demonitor(mon, [:flush])
        result

      {:DOWN, ^mon, :process, ^helper, reason} ->
        {:error, {on_crash, reason}}
    after
      remaining(deadline) + @helper_grace ->
        # Prefer a result that just landed (the helper raced the ceiling). Otherwise kill the
        # wedged helper and drain any reply it sent right before dying, so a tagged message
        # can't linger in the caller's mailbox — demonitor [:flush] clears only the :DOWN.
        # Mirrors the deadline-vs-DOWN tie guards in await_lifecycle/await_capture.
        receive do
          {^tag, result} ->
            Process.demonitor(mon, [:flush])
            result
        after
          0 ->
            Process.exit(helper, :kill)
            Process.demonitor(mon, [:flush])

            receive do
              {^tag, _} -> :ok
            after
              0 -> :ok
            end

            {:error, {on_crash, :timeout}}
        end
    end
  end

  # The capture helper body (runs in the spawned process). Subscribes on its own pid (within
  # the shared deadline), then issues the navigation and accumulates the main-document
  # response. Returns capture_after_navigate/5's fully mapped result: {:ok, page, %{status,
  # url}} | {:error, reason}. No before/after drain is needed — the helper's mailbox starts
  # empty and dies with it.
  defp run_capture(page, url, milestone, deadline) do
    methods = watched(page, [@target_crashed, @lifecycle_method, @response_received])

    case subscribe_each(page.conn, methods, remaining(deadline), page.session_id) do
      :ok ->
        ref = Process.monitor(page.conn)
        capture_after_navigate(page, url, milestone, ref, deadline)

      {:error, _} = error ->
        error
    end
  end

  defp capture_after_navigate(page, url, milestone, ref, deadline) do
    case do_call(page, "Page.navigate", %{"url" => url}, remaining(deadline)) do
      {:ok, %{"errorText" => error}} ->
        {:error, {:navigate, error}}

      {:ok, result} ->
        nav = navigation(result["loaderId"], result["frameId"])

        case await_capture(page, milestone, ref, deadline, nav, nil) do
          {:ok, nil} -> {:error, {:no_document_response, url}}
          {:ok, resp} -> {:ok, page, resp}
          {:down, reason} -> {:error, down_reason(reason)}
        end

      {:error, _} = error ->
        error
    end
  end

  # Await the readiness milestone (or, with :none, the document response itself) while
  # accumulating the main-document response — scoped to this page's session (`^sid`).
  # The response is correlated to THIS navigation's document (`nav.loader`, type
  # "Document"); the milestone follows track_lifecycle/2, so a successor document can
  # end the wait while %{status, url} still describes the document we navigated to.
  defp await_capture(
         %__MODULE__{conn: conn, session_id: sid} = page,
         milestone,
         ref,
         deadline,
         nav,
         captured
       ) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:cdp_event, ^conn, @response_received, params, ^sid} ->
        captured =
          if document_response?(params, nav.loader, nav.frame),
            do: response_summary(params),
            else: captured

        if is_nil(milestone) and not is_nil(captured) do
          {:ok, captured}
        else
          await_capture(page, milestone, ref, deadline, nav, captured)
        end

      {:cdp_event, ^conn, @lifecycle_method, %{"name" => name} = params, ^sid}
      when not is_nil(milestone) ->
        case track_lifecycle(params, nav) do
          {:ours, _nav} when name == milestone -> {:ok, captured}
          {_, nav} -> await_capture(page, milestone, ref, deadline, nav, captured)
        end

      {:cdp_event, ^conn, @target_detached, %{"sessionId" => ^sid}, _parent} ->
        {:down, {:session_closed, sid}}

      {:cdp_event, ^conn, @target_crashed, _params, ^sid} ->
        {:down, :target_crashed}

      {:cdp_event, ^conn, _method, _params, _other_sid} ->
        # Another session's event, or (with milestone nil) a lifecycle we don't wait on.
        await_capture(page, milestone, ref, deadline, nav, captured)

      {:DOWN, ^ref, :process, ^conn, reason} ->
        {:down, reason}
    after
      remaining ->
        # Best-effort: return whatever document response we captured (nil → the caller
        # maps it to {:error, {:no_document_response, _}}). Prefer a just-landed :DOWN
        # or detach.
        receive do
          {:DOWN, ^ref, :process, ^conn, reason} ->
            {:down, reason}

          {:cdp_event, ^conn, @target_detached, %{"sessionId" => ^sid}, _} ->
            {:down, {:session_closed, sid}}

          {:cdp_event, ^conn, @target_crashed, _params, ^sid} ->
            {:down, :target_crashed}
        after
          0 -> {:ok, captured}
        end
    end
  end

  # The main document response for THIS navigation: type "Document", matching loaderId
  # (+ frameId when the navigate result carried one), and a well-formed response (an
  # integer status and a URL). Requiring both keeps the {:ok, page, %{status, url}}
  # contract honest — a degenerate response missing them is not reported as the landing,
  # so the call falls through to {:error, {:no_document_response, _}} rather than
  # returning nils. (Real Chrome always populates both on a Document response.)
  # Deliberately stricter than own_loader?/3: with no loaderId on the navigate result the
  # milestone still ends the wait promptly, but nothing is captured, so the call reports
  # {:error, {:no_document_response, _}} instead of guessing which response was ours.
  defp document_response?(
         %{
           "type" => "Document",
           "loaderId" => loader,
           "response" => %{"status" => status, "url" => url}
         } = params,
         lid,
         fid
       )
       when is_integer(status) and is_binary(url) do
    loader == lid and Map.get(params, "frameId", fid) == fid
  end

  defp document_response?(_params, _lid, _fid), do: false

  # The document a navigation wait is pinned to. `loader`/`frame` are the Page.navigate
  # result's (nil when absent — see own_loader?/3): the response capture correlates on
  # `loader` for the whole wait. `wait_loader` is the loader whose milestone ends the
  # wait; it starts as `loader` and track_lifecycle/2 re-pins it to a successor document.
  # `committed` records that our own document has emitted a lifecycle event.
  defp navigation(lid, fid), do: %{loader: lid, frame: fid, wait_loader: lid, committed: false}

  # Classify a lifecycle event against the pinned navigation. Chrome emits `init` for
  # every new document on a frame, and a document can only be replaced after it has
  # committed, so an `init` on our frame with another loaderId AFTER our own document's
  # first lifecycle event is a successor — a meta refresh, a JS location change, a
  # waiting-room bounce. Its milestone must end the wait: the original document is gone
  # and never reaches network-quiet, so without the re-pin the wait would only end at
  # the deadline. Before our document commits, the same shape is a predecessor (see
  # own_loader?/3) and stays stale. Puppeteer's LifecycleWatcher gets the same result
  # by accepting any loader other than the pre-navigation one; we don't track the
  # frame's loader before navigating, so we pin to the navigate result and re-pin.
  defp track_lifecycle(params, nav) do
    cond do
      own_loader?(params, nav.wait_loader, nav.frame) ->
        {:ours, %{nav | committed: true}}

      nav.committed and params["name"] == "init" and correlates?(params["frameId"], nav.frame) ->
        {:successor, %{nav | wait_loader: params["loaderId"]}}

      true ->
        {:stale, nav}
    end
  end

  # Does this lifecycle event belong to the document we are waiting on? A fresh page's
  # about:blank document emits networkAlmostIdle ~500ms after the target is created (its
  # network-quiet timer, counted from target creation), and Chrome *replays* lifecycle
  # events for the current document whenever Page.setLifecycleEventsEnabled(true) is
  # called — both carry the PREVIOUS loaderId and can land mid-navigation, closing the
  # wait on a document that is not the one being navigated to.
  #
  # Correlation only *rejects* when both sides carry the id and they differ: `loaderId`
  # is optional on the Page.navigate result (and, in principle, on the event), and
  # treating an absent id as a mismatch would make the milestone unmatchable — turning a
  # prompt return into a full-timeout hang. Same rule for frameId, which also guards
  # against a sub-frame's milestone.
  defp own_loader?(params, lid, fid),
    do: correlates?(params["loaderId"], lid) and correlates?(params["frameId"], fid)

  defp correlates?(nil, _expected), do: true
  defp correlates?(_actual, nil), do: true
  defp correlates?(actual, expected), do: actual == expected

  defp response_summary(%{"response" => response}) do
    %{status: response["status"], url: response["url"]}
  end

  # Generic mailbox drain for one cdp method.
  defp drain_events(conn, method) do
    receive do
      {:cdp_event, ^conn, ^method, _params, _sid} -> drain_events(conn, method)
    after
      0 -> :ok
    end
  end

  # Subscribe to lifecycle events, run `trigger` (issue the navigation, or a no-op),
  # then await the `name` milestone — always unsubscribing + draining on the way out.
  # Subscribing BEFORE `trigger` closes the race where a fast event (e.g. `load` on
  # a cached page) fires before the listener is in place. Returns await_lifecycle/5's
  # outcome (`:reached` | `{:down, reason}` | `:timeout`), or `{:error, reason}` when
  # subscription fails or `trigger` returns one.
  #
  # `trigger` returns `{:ok, loader_id, frame_id}` to pin the wait to that navigation's
  # document (navigate/3) or a bare `:ok` when there is nothing to pin it to
  # (wait_for_navigation/2, where the caller — a click, say — triggered the navigation
  # out of band and no loaderId is available; it keeps the pre-existing name-only match).
  defp subscribe_then_await(page, name, deadline, trigger) do
    case subscribe_each(page.conn, [@lifecycle_method], remaining(deadline), page.session_id) do
      {:error, reason} ->
        {:error, reason}

      :ok ->
        drain_events(page.conn, @lifecycle_method)
        ref = Process.monitor(page.conn)
        watch = watch_target(page, deadline)
        await = &await_lifecycle(page, name, {ref, watch_tag(watch)}, deadline, &1)

        try do
          case trigger.() do
            :ok -> await.(navigation(nil, nil))
            {:ok, lid, fid} -> await.(navigation(lid, fid))
            {:error, _} = error -> error
          end
        after
          stop_watch(watch)
          Process.demonitor(ref, [:flush])
          :ok = unsubscribe_each(page.conn, [@lifecycle_method])
          drain_events(page.conn, @lifecycle_method)
        end
    end
  end

  # With nothing to send, a wait on a renderer that crashed before the watcher
  # subscribed would only time out, so the connection is asked first; the watcher sees
  # a later crash.
  defp probe_target(page, deadline) do
    timeout = min(remaining(deadline), @probe_timeout)

    if Connection.crashed?(page.conn, page.session_id, timeout),
      do: {:error, :target_crashed},
      else: probe_session(page, deadline)
  end

  # Likewise a session that detached before the watcher subscribed: one round trip
  # after subscribing surfaces Chrome's "session not found" as {:session_closed, sid}.
  # Any other answer, or none within @probe_timeout (an endpoint that drops the call),
  # means carry on.
  defp probe_session(%__MODULE__{session_id: nil}, _deadline), do: :ok

  defp probe_session(page, deadline) do
    timeout = min(remaining(deadline), @probe_timeout)

    case do_call(page, "Target.getTargetInfo", %{}, timeout) do
      {:error, {:session_closed, _sid}} = error -> error
      _answered -> :ok
    end
  end

  # A `:session` page's connection is the shared browser socket, which outlives the
  # page, so a wait that ends on the connection's :DOWN also watches for the
  # session's detach — the session-transport equivalent (#121). The helper-run waits
  # subscribe to it on their own pid.
  defp watched(%__MODULE__{session_id: nil}, methods), do: methods
  defp watched(_page, methods), do: [@target_detached | methods]

  # The caller-run wait can't subscribe to the detach or the crash itself: unsubscribing
  # would drop a subscription the caller holds on that method, and the drain would eat
  # its queued events. A monitored watcher subscribes instead and sends
  # `{tag, {:session_closed, sid}}` (a `:session` page's detach) or
  # `{tag, :target_crashed}` (no milestone comes from a crashed renderer); Connection
  # prunes its subscriptions when it exits. Returns `{pid, monitor, tag}`, or nil for
  # a failed subscribe: it is bounded by the wait's own deadline, so a failure means
  # either that deadline is spent or the connection is dead, which the wait reports
  # by itself.
  defp watch_target(%__MODULE__{conn: conn, session_id: sid} = page, deadline) do
    parent = self()
    tag = make_ref()

    {pid, mon} =
      spawn_monitor(fn ->
        ProcessLabel.set({:cdp_page_helper, :target_watch, page.target_id})
        parent_mon = Process.monitor(parent)

        case subscribe_each(conn, watched(page, [@target_crashed]), remaining(deadline), sid) do
          :ok -> report_target(conn, sid, {parent, parent_mon}, tag)
          {:error, _reason} -> :ok
        end
      end)

    receive do
      {^tag, :watching} -> {pid, mon, tag}
      {:DOWN, ^mon, :process, ^pid, _reason} -> nil
    end
  end

  defp report_target(conn, sid, {parent, parent_mon}, tag) do
    send(parent, {tag, :watching})

    receive do
      {:cdp_event, ^conn, @target_detached, %{"sessionId" => ^sid}, _parent}
      when is_binary(sid) ->
        send(parent, {tag, {:session_closed, sid}})

      {:cdp_event, ^conn, @target_crashed, _params, ^sid} ->
        send(parent, {tag, :target_crashed})

      {:DOWN, ^parent_mon, :process, ^parent, _reason} ->
        :ok
    end
  end

  # A process's messages arrive before its :DOWN, so once the :DOWN is in, a late
  # `{tag, _}` can be flushed for good.
  defp stop_watch(nil), do: :ok

  defp stop_watch({pid, mon, tag}) do
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^mon, :process, ^pid, _reason} -> :ok
    end

    receive do
      {^tag, _} -> :ok
    after
      0 -> :ok
    end
  end

  # A tag no message carries, so without a watcher the wait never matches the clause.
  defp watch_tag(nil), do: make_ref()
  defp watch_tag({_pid, _mon, tag}), do: tag

  # Wait for the named lifecycle event — scoped to this page's session (the
  # subscription filters on it; `^sid` keeps the match honest) and the
  # `Page.lifecycleEvent` method (the subscription is method-keyed, so other
  # methods never arrive here) — the connection dying, the session's detach, or the
  # deadline. The milestone
  # is pinned to the navigated document per track_lifecycle/2 (a stale about:blank
  # milestone can't end the wait early; a successor document's can); with no loaderId
  # in `nav` it matches on name alone. Returns `:reached` | `{:down, reason}` |
  # `:timeout`; callers map it to their own contract.
  defp await_lifecycle(%__MODULE__{conn: conn, session_id: sid} = page, name, mons, deadline, nav) do
    {ref, tag} = mons
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:cdp_event, ^conn, @lifecycle_method, %{"name" => event} = params, ^sid} ->
        case track_lifecycle(params, nav) do
          {:ours, _nav} when event == name -> :reached
          {_, nav} -> await_lifecycle(page, name, mons, deadline, nav)
        end

      {^tag, reason} ->
        {:down, reason}

      {:cdp_event, ^conn, @lifecycle_method, _params, _session_id} ->
        await_lifecycle(page, name, mons, deadline, nav)

      {:DOWN, ^ref, :process, ^conn, reason} ->
        {:down, reason}
    after
      remaining ->
        # Exact deadline-vs-DOWN tie: a {:DOWN} (or the detach) may have just landed
        # but lost the race to `after`. Prefer it over a misleading timeout.
        receive do
          {:DOWN, ^ref, :process, ^conn, reason} -> {:down, reason}
          {^tag, reason} -> {:down, reason}
        after
          0 -> :timeout
        end
    end
  end

  defp down_reason({:session_closed, _sid} = reason), do: reason
  defp down_reason(:target_crashed), do: :target_crashed
  defp down_reason({:shutdown, {:ws_closed, reason}}), do: {:ws_closed, reason}
  defp down_reason(_), do: :noproc

  defp lifecycle_name(:load), do: "load"
  defp lifecycle_name(:network_almost_idle), do: "networkAlmostIdle"

  # Both navigate/3 and wait_for_navigation/2 route through here. Fail fast on an
  # unknown value rather than silently waiting for the wrong milestone (`:none` is
  # handled by the callers before this point).
  defp lifecycle_name(other) do
    raise ArgumentError,
          "invalid :wait_until #{inspect(other)} (expected :network_almost_idle, :load, or :none)"
  end

  @doc """
  Waits for a navigation lifecycle milestone, without issuing a navigation.

  Useful after a `click/3` (or other in-page action) that triggers navigation.

  Options:
    * `:wait_until` — `:network_almost_idle` (default), `:load`, or `:none`
    * `:timeout` — ms (default 30_000)

  Returns `:ok`, `{:error, :timeout}`, or `{:error, reason}` if the connection
  drops while waiting. On a `:session` page it also returns
  `{:error, {:session_closed, session_id}}` when the session detaches, and makes one
  `Target.getTargetInfo` call before waiting so that a session already gone fails
  at once rather than at `:timeout`.
  """
  @spec wait_for_navigation(t(), keyword()) :: :ok | {:error, term()}
  def wait_for_navigation(%__MODULE__{} = page, opts \\ []) do
    case Keyword.get(opts, :wait_until, :network_almost_idle) do
      :none -> :ok
      wait_until -> await_navigation(page, wait_until, opts)
    end
  end

  # Same machinery as navigate/3 (subscribe-before-wait, scoped to this session +
  # the Page.lifecycleEvent method) but without issuing a navigation — the caller
  # already triggered one (e.g. a click). Unlike the previous await_event matcher,
  # this can't be tripped by params from another event method carrying a "name".
  defp await_navigation(page, wait_until, opts) do
    name = lifecycle_name(wait_until)
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, @navigate_timeout)

    case subscribe_then_await(page, name, deadline, fn -> probe_target(page, deadline) end) do
      :reached -> :ok
      :timeout -> {:error, :timeout}
      {:down, reason} -> {:error, down_reason(reason)}
      {:error, _} = error -> error
    end
  end

  @doc """
  Arms HTTP/proxy authentication on this page with `username`/`password`.

  Headless Chrome launched with `--proxy-server=host:port` can't send proxy
  credentials, so an authenticated proxy rejects the connection
  (`net::ERR_INVALID_AUTH_CREDENTIALS`). Call this after `new_page/2` and
  **before** `navigate/3`: it answers the proxy (or HTTP Basic) auth challenge with
  the given credentials. It also covers Basic-auth-gated origins.

  This enables the CDP `Fetch` domain for the page, which pauses (and
  auto-continues) **every** request — measurable overhead on heavy pages.

  Only `:dedicated` pages (the `new_page/2` default) are supported; a `:session`
  page returns `{:error, {:unsupported_transport, :session}}`. A page that isn't one
  of this browser's open pages returns `{:error, :unknown_page}`, a page that is
  already authenticated returns `{:error, :already_authenticated}`, and a page that
  already has request interception enabled returns `{:error, {:conflict, :intercepting}}`
  (auth and interception both drive the `Fetch` domain — use one per page). A browser
  that is gone returns `{:error, :noproc}`, and one that can't arm the handler within
  15s returns `{:error, {:timeout, :authenticate}}`.

  If an earlier `authenticate/4` on this page was abandoned while still arming (e.g. its
  call timed out under heavy load), the orphaned handler is torn down automatically and
  the page becomes re-authenticatable — a retry succeeds once that teardown completes (it
  may briefly still see `{:error, :already_authenticated}` in the meantime).
  A timeout can also race the handler finishing arming, leaving the page authenticated
  after all: a retry then returns `{:error, :already_authenticated}` for good, which
  means the page is armed.

  The bad-credentials loop guard keys on the request id, so a single request that
  must answer **both** a proxy and an origin challenge isn't supported — the second
  challenge is cancelled (Puppeteer-parity).

  Options:
    * `:source` — which challenges to answer: `:any` (default), `:proxy`, `:server`.
      An unknown value returns `{:error, {:invalid_source, value}}`.
  """
  @spec authenticate(t(), String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def authenticate(%__MODULE__{} = page, username, password, opts \\ [])
      when is_binary(username) and is_binary(password) do
    case validate_source(Keyword.get(opts, :source, :any)) do
      :ok ->
        credentials = Secret.hide({username, password})
        Browser.authenticate(page.browser, page, [credentials: credentials] ++ opts)

      {:error, _} = error ->
        error
    end
  end

  defp validate_source(source) when source in [:any, :proxy, :server], do: :ok
  defp validate_source(source), do: {:error, {:invalid_source, source}}

  @doc """
  Evaluates a JavaScript expression and returns its value (`returnByValue`).

  A thrown JS exception is `{:error, {:evaluate_exception, details}}`.

  The value must be JSON-serializable. Under `returnByValue`, three results are
  worth knowing (return a serializable projection like `el.outerHTML` / `el.id`
  to avoid them):

    * a DOM node or function serializes **lossily** to `{:ok, %{}}` — an empty
      map, not the object and not an error;
    * an unserializable number Chrome reports only as an `unserializableValue`
      (`NaN`, `Infinity`, `-0`, a `BigInt`) has no by-value value and surfaces as
      `{:error, {:unserializable_value, uv}}` (the raw string, e.g. `"NaN"`);
    * a value Chrome can't serialize at all — a self-referential object like
      `window`, a circular structure, or a `Symbol` — fails the call as
      `{:error, {:cdp_error, "Runtime.evaluate", _}}`.

  Options: `:timeout` (default 15_000), `:await_promise` (default `false`).
  """
  @spec evaluate(t(), String.t(), keyword()) :: {:ok, term()} | {:error, term()}
  def evaluate(%__MODULE__{} = page, js, opts \\ []) when is_binary(js) do
    timeout = Keyword.get(opts, :timeout, @evaluate_timeout)

    params = %{
      "expression" => js,
      "returnByValue" => true,
      "awaitPromise" => Keyword.get(opts, :await_promise, false)
    }

    case do_call(page, "Runtime.evaluate", params, timeout) do
      {:ok, result} -> Protocol.evaluate_result(result)
      {:error, _} = error -> error
    end
  end

  @doc "Returns the page's full serialized HTML (`document.documentElement.outerHTML`)."
  @spec html(t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def html(%__MODULE__{} = page, opts \\ []) do
    evaluate(page, "document.documentElement.outerHTML", opts)
  end

  @doc """
  Calls a JavaScript function with `args` and returns its value.

  `function_declaration` is a JS function expression (e.g. `"(a, b) => a + b"`).
  `args` are JSON-encoded (not string-interpolated) before being applied, so
  passing data values through them is safe. A thrown exception is
  `{:error, {:evaluate_exception, details}}`; non-serializable `args` return
  `{:error, {:invalid_args, reason}}`.

  > #### Trusted input {: .warning}
  >
  > `function_declaration` is interpolated into the page script **verbatim** —
  > treat it as trusted code and never build it from untrusted input.

  Options: `:timeout` (default 15_000), `:await_promise` (default `false`).
  """
  @spec call_function(t(), String.t(), [term()], keyword()) :: {:ok, term()} | {:error, term()}
  def call_function(%__MODULE__{} = page, function_declaration, args \\ [], opts \\ [])
      when is_binary(function_declaration) and is_list(args) do
    case Jason.encode(args) do
      {:ok, json} ->
        evaluate(page, "(#{function_declaration}).apply(undefined, #{json})", opts)

      {:error, reason} ->
        {:error, {:invalid_args, reason}}
    end
  end

  @doc """
  Polls until `css` matches an element, or `timeout` elapses.

  The selector is `Jason.encode!`-ed into the injected `document.querySelector(...)`
  call, so quote characters in attribute selectors (`[id^='ticket-card-']`,
  `[data-x="foo"]`) reach the page intact — no naive string concatenation.

  Returns `:ok`, `{:error, :timeout}`, or `{:error, reason}` if a non-transient
  evaluate error occurs — including `{:error, {:evaluate_exception, _}}` when
  `querySelector` itself throws (e.g. a syntactically invalid CSS selector). A
  transient CDP error (e.g. the execution context is rebuilding mid-navigation)
  keeps polling; a thrown JS exception is fatal so a bad selector doesn't hide as
  a perpetual no-match, and so is a closed page (`:noproc`, or
  `{:session_closed, _}` on a `:session` page) or a crashed renderer
  (`:target_crashed`). Options: `:timeout` (default 5_000), `:interval` (poll
  interval ms, default 100).
  """
  @spec wait_for_selector(t(), String.t(), keyword()) :: :ok | {:error, term()}
  def wait_for_selector(%__MODULE__{} = page, css, opts \\ []) when is_binary(css) do
    wait_for_function(page, "document.querySelector(#{Jason.encode!(css)}) !== null", opts)
  end

  @doc """
  Polls a JavaScript expression until it is truthy, or `timeout` elapses.

  The expression is coerced with `!!(...)`, so JS truthiness applies. Returns
  `:ok`, `{:error, :timeout}`, or `{:error, reason}` if a non-transient evaluate
  error occurs. A transient CDP error (e.g. the execution context is rebuilding
  mid-navigation) keeps polling; a non-transient one is fatal — including
  `{:error, {:evaluate_exception, _}}` when the expression itself throws, a
  dropped connection, a closed page (`:noproc`, or `{:session_closed, _}` on a
  `:session` page, whose detach Chrome reports as "session not found"), and a
  crashed renderer (`:target_crashed`). This is the shared error taxonomy behind
  `wait_for_selector/3`.
  Options: `:timeout` (default 5_000), `:interval` (poll interval ms, default 100).
  """
  @spec wait_for_function(t(), String.t(), keyword()) :: :ok | {:error, term()}
  def wait_for_function(%__MODULE__{} = page, js, opts \\ []) when is_binary(js) do
    timeout = Keyword.get(opts, :timeout, @selector_timeout)
    interval = Keyword.get(opts, :interval, 100)
    deadline = System.monotonic_time(:millisecond) + timeout
    poll_truthy(page, "!!(#{js})", interval, deadline)
  end

  defp poll_truthy(page, js, interval, deadline) do
    case probe_truthy(page, js) do
      :truthy ->
        :ok

      {:fatal, reason} ->
        {:error, reason}

      :falsy ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, :timeout}
        else
          Process.sleep(interval)
          poll_truthy(page, js, interval, deadline)
        end
    end
  end

  defp probe_truthy(page, js) do
    case evaluate(page, js) do
      {:ok, true} ->
        :truthy

      {:ok, _falsy} ->
        :falsy

      # A CDP error here is typically transient (e.g. the execution context is
      # not ready mid-navigation). Keep polling until the deadline rather than
      # failing hard — that's the point of a wait.
      {:error, {:cdp_error, _method, _info}} ->
        :falsy

      {:error, reason} ->
        {:fatal, reason}
    end
  end

  @doc """
  Returns the `textContent` of the first element matching `css`, or `nil` when
  no element matches.
  """
  @spec text(t(), String.t(), keyword()) :: {:ok, String.t() | nil} | {:error, term()}
  def text(%__MODULE__{} = page, css, opts \\ []) when is_binary(css) do
    sel = Jason.encode!(css)

    js = """
    (() => {
      const el = document.querySelector(#{sel});
      return el ? el.textContent : null;
    })()
    """

    evaluate(page, js, opts)
  end

  @doc """
  Returns attribute `name` of the first element matching `css`, or `nil` when the
  element or attribute is absent.
  """
  @spec attribute(t(), String.t(), String.t(), keyword()) ::
          {:ok, String.t() | nil} | {:error, term()}
  def attribute(%__MODULE__{} = page, css, name, opts \\ [])
      when is_binary(css) and is_binary(name) do
    sel = Jason.encode!(css)
    attr = Jason.encode!(name)

    js = """
    (() => {
      const el = document.querySelector(#{sel});
      return el ? el.getAttribute(#{attr}) : null;
    })()
    """

    evaluate(page, js, opts)
  end

  @doc """
  Returns `{:ok, true}` when the first element matching `css` is rendered and
  visible (has layout boxes, not `display: none` / `visibility: hidden`),
  `{:ok, false}` otherwise — including when no element matches.
  """
  @spec visible?(t(), String.t(), keyword()) :: {:ok, boolean()} | {:error, term()}
  def visible?(%__MODULE__{} = page, css, opts \\ []) when is_binary(css) do
    sel = Jason.encode!(css)

    js = """
    (() => {
      const el = document.querySelector(#{sel});
      if (!el) return false;
      const s = window.getComputedStyle(el);
      return el.getClientRects().length > 0 && s.visibility !== "hidden" && s.display !== "none";
    })()
    """

    evaluate(page, js, opts)
  end

  @doc """
  Clicks the first element matching `css` with a real, trusted mouse event.

  Scrolls the element into view (instantly, even under CSS `scroll-behavior: smooth`),
  then dispatches `Input.dispatchMouseEvent` `mousePressed`/`mouseReleased` at its
  center, so `event.isTrusted` is `true`.

  The click is dispatched at the element's center but is **not** verified against
  what is actually on top — if an overlay covers the center, the overlay receives
  the event and the call still returns `:ok`. `{:error, {:not_clickable, css}}`
  reflects the layout at call time; on pages that render or animate content in
  late (an SPA that hydrates after load), pass `:wait` so the click retries until
  the element is there and has a box.

  Options:
    * `:wait` — total milliseconds to keep retrying while the element is missing
      (`:selector_not_found`), has no box yet (`:not_clickable`), or the lookup
      finds no execution context (a `{:cdp_error, _, _}` while the page is
      mid-navigation), waiting #{@click_poll_interval}ms between attempts; the last
      of those errors is returned once the budget is spent. Any other CDP error
      returns immediately, as does one from the mouse dispatch (the press may
      already have landed), an evaluate exception, a timeout, a dropped
      connection, or a closed page (`:noproc`, or `{:session_closed, _}` on a
      `:session` page). Each attempt locates and clicks in one step, so there is
      no gap between "found" and "clicked".
      The budget bounds the retrying, not an attempt already in flight, so the
      worst case is about `wait` plus one attempt's CDP calls (each bounded by
      `:timeout`). Default `0` (a single attempt); anything but a non-negative
      integer raises `ArgumentError`.
    * `:trusted` — `false` falls back to a synthetic JS `.click()` (no
      hit-testing, `event.isTrusted == false`); the escape hatch for elements not
      at a clickable point. It clicks the element whatever its box, so it never
      returns `:not_clickable` and `:wait` only waits for the element to exist.
      The lookup and the click are one script there, so `:wait` retries a CDP
      error only when the context was never found; one torn down mid-call may be
      the click's own navigation, and a retry would click twice. Default `true`.
    * `:timeout` — per-CDP-call timeout, default #{@evaluate_timeout}.

  Returns `:ok`, `{:error, {:selector_not_found, css}}` when nothing matches, or
  `{:error, {:not_clickable, css}}` when the element has no usable box (zero-size
  or not visible even after scroll; trusted clicks only).
  """
  @spec click(t(), String.t(), keyword()) :: :ok | {:error, term()}
  def click(%__MODULE__{} = page, css, opts \\ []) when is_binary(css) do
    locator = "document.querySelector(#{Jason.encode!(css)})"
    click_with_wait(page, locator, {:selector_not_found, css}, css, opts)
  end

  @doc """
  Clicks the element whose text content is `text` — a button or link by its label.

  Text is compared after collapsing internal whitespace and trimming both sides
  (XPath `normalize-space()` semantics), against each candidate's `textContent`;
  the match is exact after that normalization. Being `textContent`, it includes the
  text of hidden descendants, and as in XPath only space, tab, CR and LF count as
  whitespace (`&nbsp;` does not). A wrapping container's text equals
  its only child's, so when matches nest the **innermost** one is clicked: in
  `<div><button>Load more</button></div>` that is the button, not the div.

  Each innermost match is first resolved to its click target: itself if it has a box,
  otherwise (unless it is `display: none`) its nearest matching HTML ancestor that
  has one. The first target in document order **that is visible** (a non-zero box,
  not `visibility: hidden` or `opacity: 0`) wins, so a hidden copy of the label
  earlier in the page (a collapsed mobile menu, say) doesn't shadow the visible one;
  a copy moved off-canvas with a transform is not detected. Failing that, the first
  target with a box wins. The climb is what makes an SVG `<title>` in an icon button,
  or a `display: contents` span in a link, click the button or the link (not the
  `<svg>`, which has a box and the same text but isn't an HTML element). When nothing
  has a box the first innermost match is chosen, and a trusted click reports
  `:not_clickable`.

  Candidates are the elements under `document.body`, never inside `<script>`,
  `<style>`, `<template>` or `<noscript>`; text in such a child still counts toward its
  parent's `textContent`, so a button with an inline `<svg><style>` doesn't match its
  label (use `click/3` with a selector there). `:selector` narrows candidates to
  those matching a CSS selector (e.g. `selector: "button, a"`), which also stops a
  label from matching unrelated text elsewhere on the page. The search doesn't enter
  shadow roots or iframes, and its cost grows with the page's text (it re-runs on every
  `:wait` attempt).

  Clicks the same way as `click/3` — trusted by default, synthetic with
  `trusted: false`, with the same overlay caveat. A synthetic click picks the same
  element but clicks it whatever its box, so it never reports `:not_clickable`.

  Options:
    * `:selector` — CSS selector (a string) the candidates must match; any other
      value raises `ArgumentError`. Default: any element.
    * `:wait` — as in `click/3`, retrying while nothing matches, no match has a
      box yet (trusted clicks only), or the lookup finds no execution context.
      Default `0`; an invalid value raises `ArgumentError`.
    * `:trusted` — as in `click/3`. Default `true`.
    * `:timeout` — per-CDP-call timeout, default #{@evaluate_timeout}.

  An empty or whitespace-only `text` raises `ArgumentError`: after normalization it
  would match any element with no text.

  Returns `:ok`, `{:error, {:text_not_found, text}}` when no candidate matches,
  `{:error, {:not_clickable, text}}` when the match has no usable box, or
  `{:error, {:evaluate_exception, _}}` for an invalid `:selector`.
  """
  @spec click_text(t(), String.t(), keyword()) :: :ok | {:error, term()}
  def click_text(%__MODULE__{} = page, text, opts \\ []) when is_binary(text) do
    if blank_text?(text) do
      raise ArgumentError,
            "invalid click_text/3 text #{inspect(text)} (expected a non-whitespace label)"
    end

    selector = text_selector!(Keyword.get(opts, :selector))
    locator = text_locator(text, selector)
    click_with_wait(page, locator, {:text_not_found, text}, text, opts)
  end

  @doc """
  Scrolls the window to `target`: `:top` or `:bottom` of the document (keeping the
  horizontal position), or `{x, y}` document coordinates.

  The scroll is instant even on a page that sets `scroll-behavior: smooth`, so
  `window.scrollY` reflects it as soon as this returns. Content a page loads in
  response (infinite scroll) arrives later — follow up with `wait_for_selector/3`,
  `wait_for_function/3`, or `wait_for_network_idle/2`.

  This scrolls the window only. An app whose scroll container is an inner element
  (`body { overflow: hidden }` around a scrolling `<main>`) needs `evaluate/3` on that
  element, e.g. `el.scrollTop = el.scrollHeight`.

  Returns `:ok` or `{:error, reason}`; any other `target` raises `FunctionClauseError`.
  Option: `:timeout` (default #{@evaluate_timeout}).
  """
  @spec scroll(t(), :top | :bottom | {number(), number()}, keyword()) :: :ok | {:error, term()}
  def scroll(page, target, opts \\ [])

  def scroll(%__MODULE__{} = page, :top, opts), do: scroll_to(page, "window.scrollX", "0", opts)

  def scroll(%__MODULE__{} = page, :bottom, opts) do
    height =
      "Math.max(document.documentElement.scrollHeight, document.body ? document.body.scrollHeight : 0)"

    scroll_to(page, "window.scrollX", height, opts)
  end

  def scroll(%__MODULE__{} = page, {x, y}, opts) when is_number(x) and is_number(y),
    do: scroll_to(page, Jason.encode!(x), Jason.encode!(y), opts)

  defp scroll_to(page, left, top, opts) do
    js = """
    (function () {
      window.scrollTo({left: #{left}, top: #{top}, behavior: "instant"});
      return true;
    })()
    """

    case evaluate(page, js, opts) do
      {:ok, true} -> :ok
      {:ok, other} -> {:error, {:unexpected_evaluate, other}}
      {:error, _} = error -> error
    end
  end

  @doc """
  Types `text` into the first element matching `css`.

  Focuses the element, then sends the text via `Input.insertText` (fires `input`
  and `change`; does not emit per-character `keydown`/`keyup`).

  Returns `:ok` or `{:error, {:selector_not_found, css}}`. Option: `:timeout`
  (default #{@evaluate_timeout}).
  """
  @spec type(t(), String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def type(%__MODULE__{} = page, css, text, opts \\ []) when is_binary(css) and is_binary(text) do
    timeout = Keyword.get(opts, :timeout, @evaluate_timeout)

    case focus(page, css, opts) do
      :ok ->
        case do_call(page, "Input.insertText", %{"text" => text}, timeout) do
          {:ok, _} -> :ok
          {:error, _} = error -> error
        end

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Presses a single named `key`, dispatching real `keyDown`/`keyUp` events.

  When `css` is a selector, the element is focused first; when `css` is `nil`, the
  key goes to the currently-focused element. Supported keys: `Enter`, `Tab`,
  `Escape`, `Backspace`, `Delete`, `ArrowUp`/`ArrowDown`/`ArrowLeft`/`ArrowRight`,
  `Home`, `End`.

  Returns `:ok`, `{:error, {:selector_not_found, css}}`, or
  `{:error, {:unknown_key, key}}`. Option: `:timeout` (default #{@evaluate_timeout}).
  """
  @spec press(t(), String.t() | nil, String.t(), keyword()) :: :ok | {:error, term()}
  def press(%__MODULE__{} = page, css, key, opts \\ [])
      when (is_binary(css) or is_nil(css)) and is_binary(key) do
    timeout = Keyword.get(opts, :timeout, @evaluate_timeout)

    with {:ok, fields} <- keymap(key),
         :ok <- maybe_focus(page, css, opts),
         {:ok, _} <-
           do_call(page, "Input.dispatchKeyEvent", Map.put(fields, "type", "keyDown"), timeout),
         {:ok, _} <-
           do_call(page, "Input.dispatchKeyEvent", Map.put(fields, "type", "keyUp"), timeout) do
      :ok
    end
  end

  # Same whitespace set as the locator's normalize-space() port.
  defp blank_text?(text), do: Regex.match?(~r/\A[ \t\r\n]*\z/, text)

  defp click_with_wait(page, locator, not_found, label, opts) do
    attempt =
      if Keyword.get(opts, :trusted, true) do
        fn -> trusted_click(page, locator, not_found, label, opts) end
      else
        fn -> synthetic_click(page, locator, not_found, opts) end
      end

    result =
      case Keyword.get(opts, :wait, 0) do
        0 ->
          attempt.()

        wait when is_integer(wait) and wait > 0 ->
          retry_click(attempt, System.monotonic_time(:millisecond) + wait)

        other ->
          raise ArgumentError, "invalid :wait #{inspect(other)} (expected a non-negative integer)"
      end

    case result do
      :ok -> :ok
      {_phase, reason} -> {:error, reason}
    end
  end

  # Only :locate failures (nothing dispatched yet) are retried; after :dispatch the click
  # may have happened, and a retry could double-click.
  defp retry_click(attempt, deadline) do
    case attempt.() do
      {:locate, reason} = failure ->
        if retryable_locate?(reason) and remaining(deadline) > 0 do
          Process.sleep(min(@click_poll_interval, remaining(deadline)))
          retry_click(attempt, deadline)
        else
          failure
        end

      result ->
        result
    end
  end

  defp retryable_locate?({tag, _}) when tag in @retryable_locate, do: true

  defp retryable_locate?({:cdp_error, _method, %{"message" => message}}) do
    is_binary(message) and String.contains?(message, @context_missing)
  end

  defp retryable_locate?(_reason), do: false

  defp text_selector!(selector) when is_nil(selector) or is_binary(selector), do: selector

  defp text_selector!(other),
    do: raise(ArgumentError, "invalid :selector #{inspect(other)} (expected a CSS string)")

  # A descendant's normalized text is a substring of its ancestor's, so a subtree that
  # can't contain the target is skipped. The climb only accepts HTML ancestors (an SVG
  # <title>'s <svg> has a box but no .click()) and stops at display:none, so a hidden
  # copy can't borrow its wrapper's box.
  defp text_locator(text, selector) do
    """
    (function () {
      var norm = function (s) { return s.replace(/[ \\t\\r\\n]+/g, " ").replace(/^ | $/g, ""); };
      var target = norm(#{Jason.encode!(text)});
      var selector = #{Jason.encode!(selector)};
      var matches = [];
      var boxed = function (el) {
        var r = el.getBoundingClientRect();
        return r.width > 0 && r.height > 0;
      };
      var visible = function (el) {
        return boxed(el) && (typeof el.checkVisibility !== "function" ||
          el.checkVisibility({visibilityProperty: true, opacityProperty: true}));
      };
      var walk = function (el) {
        if (/^(SCRIPT|STYLE|TEMPLATE|NOSCRIPT)$/.test(el.tagName.toUpperCase())) { return false; }
        var t = norm(el.textContent);
        if (t.indexOf(target) === -1) { return false; }
        var inner = false;
        for (var c = el.firstElementChild; c; c = c.nextElementSibling) {
          if (walk(c)) { inner = true; }
        }
        if (inner) { return true; }
        if (t === target && (selector === null || el.matches(selector))) {
          matches.push(el);
          return true;
        }
        return false;
      };
      if (selector !== null) { document.createDocumentFragment().querySelector(selector); }
      if (!document.body) { return null; }
      for (var c = document.body.firstElementChild; c; c = c.nextElementSibling) { walk(c); }
      var hidden = function (el) { return getComputedStyle(el).display === "none"; };
      var resolve = function (m) {
        if (boxed(m) || (m instanceof HTMLElement && hidden(m))) { return m; }
        for (var el = m.parentElement; el && el !== document.body; el = el.parentElement) {
          if (hidden(el) || norm(el.textContent) !== target) { break; }
          if (el instanceof HTMLElement && (selector === null || el.matches(selector)) && boxed(el)) {
            return el;
          }
        }
        return m;
      };
      var targets = matches.map(resolve);
      for (var i = 0; i < targets.length; i++) { if (visible(targets[i])) { return targets[i]; } }
      for (var k = 0; k < targets.length; k++) { if (boxed(targets[k])) { return targets[k]; } }
      return targets.length > 0 ? targets[0] : null;
    })()
    """
  end

  # One evaluate locates and clicks, so only a never-found context or `false` proves
  # nothing ran; a torn-down context may be the click's own navigation.
  defp synthetic_click(page, locator, not_found, opts) do
    js = """
    (function () {
      var el = #{locator};
      if (!el) { return false; }
      if (typeof el.click === "function") { el.click(); }
      else { el.dispatchEvent(new MouseEvent("click", {bubbles: true, cancelable: true, view: window})); }
      return true;
    })()
    """

    case evaluate(page, js, opts) do
      {:ok, true} -> :ok
      {:ok, false} -> {:locate, not_found}
      {:error, {:cdp_error, _, _} = reason} -> {synthetic_phase(reason), reason}
      {:error, reason} -> {:dispatch, reason}
    end
  end

  defp synthetic_phase({:cdp_error, _, %{"message" => msg}}) when is_binary(msg) do
    if String.contains?(msg, @context_not_found), do: :locate, else: :dispatch
  end

  defp synthetic_phase(_reason), do: :dispatch

  # Centres `el` unless it is wholly in view (also of every clipping ancestor), as
  # scrollIntoViewIfNeeded() did, but instantly: that and a default scrollIntoView()
  # follow CSS `scroll-behavior: smooth`, so the box read right after would still be
  # the off-screen one and the click would land on nothing.
  @scroll_into_view """
  var vr = el.getBoundingClientRect();
      var hidden = vr.top < 0 || vr.left < 0 || vr.bottom > window.innerHeight || vr.right > window.innerWidth;
      for (var sp = el.parentElement; sp && !hidden; sp = sp.parentElement) {
        var ss = getComputedStyle(sp);
        if (ss.overflowX === "visible" && ss.overflowY === "visible") { continue; }
        var pr = sp.getBoundingClientRect();
        hidden = vr.top < pr.top || vr.left < pr.left || vr.bottom > pr.bottom || vr.right > pr.right;
      }
      if (hidden) { el.scrollIntoView({block: "center", inline: "center", behavior: "instant"}); }\
  """

  defp trusted_click(page, locator, not_found, label, opts) do
    js = """
    (function () {
      var el = #{locator};
      if (!el) { return {found: false}; }
      #{@scroll_into_view}
      var r = el.getBoundingClientRect();
      if (r.width === 0 || r.height === 0) { return {found: true, clickable: false}; }
      return {found: true, clickable: true, x: r.left + r.width / 2, y: r.top + r.height / 2};
    })()
    """

    timeout = Keyword.get(opts, :timeout, @evaluate_timeout)

    case evaluate(page, js, opts) do
      {:ok, %{"found" => false}} ->
        {:locate, not_found}

      {:ok, %{"clickable" => false}} ->
        {:locate, {:not_clickable, label}}

      {:ok, %{"clickable" => true, "x" => x, "y" => y}} ->
        with :ok <- dispatch_mouse(page, "mousePressed", x, y, 1, timeout),
             :ok <- dispatch_mouse(page, "mouseReleased", x, y, 0, timeout) do
          :ok
        else
          {:error, reason} -> {:dispatch, reason}
        end

      {:error, reason} ->
        {:locate, reason}
    end
  end

  defp dispatch_mouse(page, type, x, y, buttons, timeout) do
    params = %{
      "type" => type,
      "x" => x,
      "y" => y,
      "button" => "left",
      "buttons" => buttons,
      "clickCount" => 1
    }

    case do_call(page, "Input.dispatchMouseEvent", params, timeout) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  defp focus(page, css, opts) do
    selector = Jason.encode!(css)

    js = """
    (function () {
      var el = document.querySelector(#{selector});
      if (!el) { return false; }
      el.focus();
      return true;
    })()
    """

    case evaluate(page, js, opts) do
      {:ok, true} -> :ok
      {:ok, false} -> {:error, {:selector_not_found, css}}
      {:error, _} = error -> error
    end
  end

  defp maybe_focus(_page, nil, _opts), do: :ok
  defp maybe_focus(page, css, opts), do: focus(page, css, opts)

  @doc """
  Captures a PNG screenshot.

  Returns `{:ok, data}` where `data` is the PNG bytes — or, when `:path` is
  given, the written file path (also a binary).

  Options: `:path` (write to file), `:full_page` (capture beyond the viewport,
  default `false`), `:timeout` (default 30_000).
  """
  @spec screenshot(t(), keyword()) :: {:ok, binary()} | {:error, term()}
  def screenshot(%__MODULE__{} = page, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @screenshot_timeout)

    params = maybe_full_page(%{"format" => "png"}, Keyword.get(opts, :full_page, false))

    with {:ok, %{"data" => base64}} <-
           do_call(page, "Page.captureScreenshot", params, timeout),
         {:ok, bytes} <- decode_base64(base64, :invalid_screenshot_data) do
      write_or_return(bytes, Keyword.get(opts, :path))
    end
  end

  @doc """
  Returns all browser cookies as a list of CDP cookie maps.

  Lazily enables the `Network` domain. Options: `:timeout` (default 10_000).
  """
  @spec cookies(t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def cookies(%__MODULE__{} = page, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @command_timeout)

    with :ok <- ensure_network(page, timeout),
         {:ok, %{"cookies" => cookies}} <-
           do_call(page, "Network.getAllCookies", %{}, timeout) do
      {:ok, cookies}
    end
  end

  @doc """
  Sets cookies. Each is a CDP `CookieParam` map — at least `"name"`, `"value"`,
  and a `"url"` or `"domain"`. Lazily enables `Network`. Options: `:timeout`.
  """
  @spec set_cookies(t(), [map()], keyword()) :: :ok | {:error, term()}
  def set_cookies(%__MODULE__{} = page, cookies, opts \\ []) when is_list(cookies) do
    timeout = Keyword.get(opts, :timeout, @command_timeout)

    with :ok <- ensure_network(page, timeout),
         {:ok, _} <-
           do_call(page, "Network.setCookies", %{"cookies" => cookies}, timeout) do
      :ok
    end
  end

  @doc "Clears all browser cookies. Lazily enables `Network`. Options: `:timeout`."
  @spec clear_cookies(t(), keyword()) :: :ok | {:error, term()}
  def clear_cookies(%__MODULE__{} = page, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @command_timeout)

    with :ok <- ensure_network(page, timeout),
         {:ok, _} <- do_call(page, "Network.clearBrowserCookies", %{}, timeout) do
      :ok
    end
  end

  @doc """
  Starts observing network traffic, delivering CDP `Network` events to the calling
  process.

  Subscribes the caller to `:events` (default the request + response lifecycle),
  then enables the `Network` domain (idempotent). Each event arrives as
  `{:cdp_event, conn, method, params, session_id}` — handle them in a `handle_info`.
  Call `stop_observing_network/2` to unsubscribe.

  Start observing **before** navigating: requests already in flight when you call
  this are not captured. Delivery is scoped to this page's session, so on a
  `:session`-transport connection you receive only this page's `Network` events,
  not those of other pages sharing the socket. Observing several pages from one
  process accumulates — you receive each observed page's events, told apart by the
  `session_id` element.

  Options:
    * `:events` — `Network.*` method names (default request + response lifecycle)
    * `:timeout` — ms for the enable call (default 10_000)
  """
  @spec observe_network(t(), keyword()) :: :ok | {:error, term()}
  def observe_network(%__MODULE__{} = page, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @command_timeout)
    methods = Keyword.get(opts, :events, @network_events)

    # Subscribe BEFORE enabling so an event emitted the instant the domain turns on
    # can't slip through before the caller is registered (mirrors navigate/3's
    # subscribe-before-trigger).
    with :ok <- subscribe_each(page.conn, methods, timeout, page.session_id),
         :ok <- ensure_network(page, timeout) do
      :ok
    else
      {:error, _} = error ->
        # Enable failed — undo the subscriptions we just added. This drops every
        # method in `methods`; if the caller had independently subscribed to one of
        # them beforehand, that subscription goes too (an accepted edge case —
        # observe_network owns the lifecycle of the methods it is given).
        unsubscribe_each(page.conn, methods)
        error
    end
  end

  @doc """
  Stops observing — unsubscribes the caller from the network `:events`. Leaves the
  `Network` domain enabled.

  Pass the **same** `:events` you gave `observe_network/2`. Both default to the
  request + response lifecycle, but if you observed with a custom list you must
  repeat it here — otherwise the original subscriptions are never removed and the
  caller keeps receiving those events.
  """
  @spec stop_observing_network(t(), keyword()) :: :ok
  def stop_observing_network(%__MODULE__{} = page, opts \\ []) do
    unsubscribe_each(page.conn, Keyword.get(opts, :events, @network_events))
  end

  @doc """
  Returns a response's body by its `request_id` (from a `Network.responseReceived`
  event), via `Network.getResponseBody`.

  Returns `{:ok, body}` (decoding base64 when Chrome sends it that way) or
  `{:error, reason}`. The `Network` domain must have been enabled (e.g. via
  `observe_network/2`) **when the request was captured** — unlike the other Network
  ops this does not lazily enable it, since enabling now can't recover a past body.
  If it wasn't enabled, the call surfaces as
  `{:error, {:cdp_error, "Network.getResponseBody", _}}`.

  The body is only retrievable once the request has finished loading. Calling this in
  the window between `Network.responseReceived` (what `wait_for_response/3` resolves on)
  and `Network.loadingFinished` can return
  `{:error, {:cdp_error, "Network.getResponseBody", %{"code" => -32000}}}`
  ("No data found …"). Wait for the network to settle (e.g. `wait_for_network_idle/2`)
  before reading, or retry on that transient error.

  Options: `:timeout` (default 10_000).
  """
  @spec response_body(t(), String.t(), keyword()) :: {:ok, binary()} | {:error, term()}
  def response_body(%__MODULE__{} = page, request_id, opts \\ []) when is_binary(request_id) do
    timeout = Keyword.get(opts, :timeout, @command_timeout)

    case do_call(page, "Network.getResponseBody", %{"requestId" => request_id}, timeout) do
      {:ok, %{"body" => body, "base64Encoded" => true}} ->
        decode_base64(body, :invalid_response_body)

      {:ok, %{"body" => body}} ->
        {:ok, body}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Blocks until a network response whose URL matches `matcher` arrives, or `timeout`.

  Useful after a `click/3` (or other in-page action) that triggers an XHR/`fetch`:
  wait for the specific response, then read it with `response_body/3` (the returned
  params carry the `"requestId"`). Pass the action as `:trigger`:

      Page.wait_for_response(page, "/api/search",
        trigger: fn -> Page.click(page, "#search") end
      )

  `matcher` selects on the response URL and may be:

    * a **function** `(url :: String.t() -> boolean())`,
    * a **`Regex`** (matched against the URL), or
    * a **binary** substring (matched with `String.contains?/2`).

  A function `matcher` runs inside the connection process for each candidate
  response, so keep it fast and side-effect-free (a slow matcher stalls the
  socket, and every page on a `:session`-transport connection with it).

  Returns `{:ok, params}` — the full `Network.responseReceived` params (HTTP status
  under `params["response"]["status"]`, request id under `params["requestId"]`) — or
  `{:error, :timeout}` if nothing matched in time, or `{:error, reason}` if the
  connection drops (or, on a `:session` page, `{:error, {:session_closed, sid}}` if
  the session detaches). Lazily enables the `Network` domain. Only responses
  observed **after** this call are considered.

  ## Triggering the request

  With `:trigger`, the wait is registered (and `Network` enabled) first, then
  `trigger` runs in the calling process, then the call waits for the match, so a
  response that arrives while `trigger` is still running, however fast, is caught.
  A `{:error, _}` from `trigger` is returned without waiting, unless the response
  already matched while it ran (then the match wins); any other return value starts
  the wait. A raise, throw or exit in `trigger` propagates, and the wait is cancelled
  first. The outcome is delivered to the calling process's mailbox while `trigger`
  runs, so `trigger` must not consume messages it doesn't own. If the calling process
  is killed mid-call, the wait stays registered in the connection until `:timeout`.

  `:timeout` bounds the enable and the wait, and `trigger`'s run time counts
  against it, but `trigger` runs in the calling process and is not interrupted.
  One that runs past `:timeout` makes the call return when it finishes: with the
  response if one matched before the deadline, else `{:error, :timeout}`. Give
  `trigger`'s own operations shorter timeouts than the overall one. If the enable
  leaves no budget, `trigger` doesn't run, and the call returns an outcome that
  already arrived (a match, a detach, a dropped connection), else `{:error, :timeout}`.

  Without `:trigger` the call blocks from the start, so the request has to come
  from another process (e.g. the wait in a `Task`, then the click). That races: a
  response that lands before the wait is registered, including during its
  `Network.enable`, is missed and the call runs to `:timeout`, and on a `:session`
  page so is a detach in that window. Prefer `:trigger`.

  > #### Returns `{:ok, params}`, not a bare `:ok` {: .info}
  >
  > Unlike `wait_for_navigation/2` / `wait_for_selector/3` / `wait_for_network_idle/2`
  > (which return `:ok`), this returns the matched event — match on `{:ok, params}`.

  Options:
    * `:trigger` — a 0-arity function that starts the request (see above)
    * `:timeout` — ceiling in ms; a running `trigger` is not interrupted (see
      above) (default 30_000)
  """
  @spec wait_for_response(t(), (String.t() -> boolean()) | Regex.t() | String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def wait_for_response(%__MODULE__{} = page, matcher, opts \\ []) do
    trigger = response_trigger(Keyword.get(opts, :trigger))
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, @navigate_timeout)
    predicate = response_url_predicate(matcher)

    if trigger do
      await_triggered_response(page, predicate, trigger, deadline)
    else
      await_response(page, predicate, deadline)
    end
  end

  defp response_trigger(nil), do: nil
  defp response_trigger(fun) when is_function(fun, 0), do: fun

  defp response_trigger(other) do
    raise ArgumentError, "invalid :trigger #{inspect(other)} (expected a 0-arity function)"
  end

  # One deadline for the whole call so :timeout is a true overall ceiling: the lazy
  # Network.enable and the await draw from the same budget.
  defp await_response(page, predicate, deadline) do
    with :ok <- enable_network_within(page, deadline) do
      case Connection.await_event(page.conn, predicate, remaining(deadline),
             session_id: page.session_id
           ) do
        {:ok, params} -> {:ok, params}
        {:error, {:timeout, :await_event}} -> {:error, :timeout}
        {:error, _} = error -> error
      end
    end
  end

  # The waiter is registered before Network.enable, not after, so a detach during
  # the enable fails it too: Connection fails a session's waiters on its detach.
  defp await_triggered_response(page, predicate, trigger, deadline) do
    case Connection.await_event_async(page.conn, predicate, remaining(deadline),
           session_id: page.session_id
         ) do
      {:ok, ref} ->
        mon = Process.monitor(page.conn)

        try do
          case enable_network_within(page, deadline) do
            :ok -> trigger_and_wait(ref, mon, trigger, deadline)
            {:error, :timeout} -> receive_response(ref, mon, deadline)
            {:error, _} = error -> error
          end
        after
          Process.demonitor(mon, [:flush])
          Connection.cancel_await(page.conn, ref)
        end

      {:error, reason} ->
        await_result({:error, reason})
    end
  end

  # A trigger usually has side effects (a click, a submit), so don't fire one with
  # no budget left. With the budget spent, receive_response/3 only reports an
  # outcome already in the mailbox (a match, a detach, a closed socket), else times out.
  defp trigger_and_wait(ref, mon, trigger, deadline) do
    if remaining(deadline) == 0 do
      receive_response(ref, mon, deadline)
    else
      case run_trigger(trigger) do
        :ok -> receive_response(ref, mon, deadline)
        {:error, _} = error -> matched_already(ref, error)
      end
    end
  end

  defp run_trigger(trigger) do
    case trigger.() do
      {:error, _} = error -> error
      _ -> :ok
    end
  end

  defp matched_already(ref, error) do
    receive do
      {:cdp_await, ^ref, {:ok, _} = matched} -> matched
    after
      0 -> error
    end
  end

  defp receive_response(ref, mon, deadline) do
    receive do
      {:cdp_await, ^ref, result} -> await_result(result)
      {:DOWN, ^mon, :process, _conn, reason} -> {:error, down_reason(reason)}
    after
      remaining(deadline) -> {:error, :timeout}
    end
  end

  defp await_result({:error, {:timeout, :await_event}}), do: {:error, :timeout}
  defp await_result(result), do: result

  # Build a params-predicate from the public URL matcher (function / Regex / substring),
  # always guarding that the event actually carries a response URL — so it fires only on
  # a Network.responseReceived, never a request or lifecycle event.
  defp response_url_predicate(fun) when is_function(fun, 1) do
    fn params -> match_response_url(params, fun) end
  end

  defp response_url_predicate(%Regex{} = regex) do
    fn params -> match_response_url(params, &Regex.match?(regex, &1)) end
  end

  defp response_url_predicate(substring) when is_binary(substring) do
    fn params -> match_response_url(params, &String.contains?(&1, substring)) end
  end

  defp match_response_url(%{"response" => %{"url" => url}}, fun) when is_binary(url), do: fun.(url)
  defp match_response_url(_params, _fun), do: false

  @doc """
  Blocks until the network has been idle — at most `:max_inflight` in-flight requests —
  for `:idle_time` ms continuously, or `timeout`.

  The Puppeteer "networkidle" primitive: use it after a `click/3` (or other action)
  that kicks off XHR/`fetch` hydration to wait for the page to settle. Idleness is
  measured **from the call onward** — requests already in flight when you call are not
  counted — so call it right after triggering the work.

  Returns `:ok` once idle, `{:error, :timeout}` if it never settles within `timeout`
  (e.g. a streaming / SSE / long-poll connection that never closes), or
  `{:error, reason}` if the connection drops. Lazily enables the `Network` domain.

  The idle wait runs in a short-lived helper process with its own subscription, so it
  composes safely with `observe_network/2` on the same page — the caller's subscription
  and any buffered events are left untouched. A normal connection drop surfaces as
  `{:error, :noproc}` / `{:error, {:ws_closed, _}}` (a `:session` page's detach as
  `{:error, {:session_closed, sid}}`); only an abnormal crash of that
  internal helper returns `{:error, {:idle_wait_failed, reason}}`.

  Options:
    * `:idle_time` — ms of continuous idleness required (default 500)
    * `:max_inflight` — in-flight requests still considered idle (default 0; 2 is
      Puppeteer's `networkidle2`)
    * `:timeout` — overall ceiling in ms (default 30_000)
  """
  @spec wait_for_network_idle(t(), keyword()) :: :ok | {:error, term()}
  def wait_for_network_idle(%__MODULE__{} = page, opts \\ []) do
    idle_time = Keyword.get(opts, :idle_time, 500)
    max_inflight = Keyword.get(opts, :max_inflight, 0)
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, @navigate_timeout)

    run_in_helper(
      fn -> run_network_idle(page, idle_time, max_inflight, deadline) end,
      :idle_wait_failed,
      deadline,
      {:cdp_page_helper, :idle_wait, page.target_id}
    )
  end

  # The idle-wait helper body (runs in the spawned process). Subscribes BEFORE enabling so a
  # request that starts the instant the domain turns on is counted (mirrors observe_network/2),
  # then tracks in-flight requests until the network stays idle. `deadline` is an absolute
  # monotonic time computed by the caller, so one deadline spans enable + the idle wait and
  # :timeout is a true overall ceiling. Returns :ok | {:error, reason}. No try/after teardown:
  # the helper's subscriptions are pruned by Connection on its :DOWN and its idle-tick timers
  # die with it (an enable failure likewise just exits the helper and is auto-pruned).
  defp run_network_idle(page, idle_time, max_inflight, deadline) do
    methods = watched(page, [@target_crashed | @idle_events])

    with :ok <- subscribe_each(page.conn, methods, remaining(deadline), page.session_id),
         :ok <- enable_network_within(page, deadline) do
      Enum.each(@idle_events, &drain_events(page.conn, &1))

      # Subscribed is not yet counting: the drain above discards whatever arrived
      # while enabling, so a request that started before this point is invisible
      # to the wait. Announce the boundary — it is the only way a caller (or a
      # test) can know the helper is watching rather than still setting up.
      Telemetry.network_idle_watching(page.session_id)

      ref = Process.monitor(page.conn)

      ctx = %{
        conn: page.conn,
        sid: page.session_id,
        max_inflight: max_inflight,
        idle_time: idle_time,
        mon: ref,
        deadline: deadline
      }

      # Idle from the call onward: arm immediately (0 in-flight <= max_inflight).
      case await_network_idle(ctx, %{}, arm_idle(idle_time)) do
        :idle -> :ok
        :timeout -> {:error, :timeout}
        {:down, reason} -> {:error, down_reason(reason)}
      end
    end
  end

  # Track in-flight requests in a map keyed by request id, used as a set (`inflight`), not
  # a counter: requestWillBeSent adds, loadingFinished/Failed removes; responseReceived is
  # ignored. A set (vs a +1/−1 delta) is robust to the two ways CDP breaks a naive counter:
  #   * a redirect re-emits requestWillBeSent for the SAME id (a no-op re-add) yet fires
  #     only one terminal event, and
  #   * a request that started BEFORE this call (its requestWillBeSent never seen) fires a
  #     terminal event whose id isn't tracked (a no-op remove) — so it can't clear a live
  #     request's slot and trigger a false idle.
  # The idle timer is armed while the size is at/below the threshold and cancelled above;
  # when the live timer fires, the network stayed idle the whole window. Scoped to this
  # page's session (`^sid`); the connection dying or the overall deadline ends it. (A plain
  # map, not MapSet, keeps Dialyzer happy with this unspecced recursive helper.)
  defp await_network_idle(
         %{conn: conn, sid: sid, max_inflight: max_inflight, mon: mon, deadline: deadline} = ctx,
         inflight,
         {timer, tag} = idle
       ) do
    receive do
      {:cdp_event, ^conn, @request_will_be_sent, %{"requestId" => id}, ^sid} ->
        inflight = Map.put(inflight, id, true)
        idle = if map_size(inflight) > max_inflight, do: disarm_idle(idle), else: idle
        await_network_idle(ctx, inflight, idle)

      {:cdp_event, ^conn, method, %{"requestId" => id}, ^sid}
      when method in [@loading_finished, @loading_failed] ->
        inflight = Map.delete(inflight, id)

        idle =
          if map_size(inflight) <= max_inflight and timer == nil,
            do: arm_idle(ctx.idle_time),
            else: idle

        await_network_idle(ctx, inflight, idle)

      {:cdp_event, ^conn, @target_detached, %{"sessionId" => ^sid}, _parent} ->
        _ = disarm_idle(idle)
        {:down, {:session_closed, sid}}

      {:cdp_event, ^conn, @target_crashed, _params, ^sid} ->
        _ = disarm_idle(idle)
        {:down, :target_crashed}

      {:cdp_event, ^conn, _method, _params, _other_sid} ->
        # Another session's event on a shared :session connection — ignore.
        await_network_idle(ctx, inflight, idle)

      {:idle_tick, ^tag} ->
        :idle

      {:idle_tick, _stale} ->
        # A cancelled timer that had already fired — ignore.
        await_network_idle(ctx, inflight, idle)

      {:DOWN, ^mon, :process, ^conn, reason} ->
        _ = disarm_idle(idle)
        {:down, reason}
    after
      remaining(deadline) ->
        # Exact deadline-vs-DOWN tie: prefer a just-landed {:DOWN} or detach over a
        # stale timeout.
        receive do
          {:DOWN, ^mon, :process, ^conn, reason} ->
            _ = disarm_idle(idle)
            {:down, reason}

          {:cdp_event, ^conn, @target_detached, %{"sessionId" => ^sid}, _parent} ->
            _ = disarm_idle(idle)
            {:down, {:session_closed, sid}}

          {:cdp_event, ^conn, @target_crashed, _params, ^sid} ->
            _ = disarm_idle(idle)
            {:down, :target_crashed}
        after
          0 ->
            _ = disarm_idle(idle)
            :timeout
        end
    end
  end

  # A ref-tagged one-shot timer; the tag identifies *this* arming, so a stale fire from a
  # cancelled-but-already-delivered timer is ignored by the receive. A non-positive
  # idle_time is clamped to 0 (Process.send_after would raise on a negative).
  defp arm_idle(idle_time) do
    tag = make_ref()
    {Process.send_after(self(), {:idle_tick, tag}, max(idle_time, 0)), tag}
  end

  # Cancel the idle timer and return the disarmed state ({nil, nil}); idempotent, so it is
  # safe on a teardown path or when already disarmed.
  defp disarm_idle({nil, _tag}), do: {nil, nil}

  defp disarm_idle({timer, _tag}) do
    _ = Process.cancel_timer(timer)
    {nil, nil}
  end

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  @doc """
  Enables request interception: pauses matching requests and delivers a
  `Fetch.requestPaused` event to the calling process for each one. You must then
  resolve **every** paused request with `continue_request/3`, `fulfill_request/3`,
  or `fail_request/3` (keyed by its `"requestId"`) — an unresolved request stalls
  the page.

  Each pause arrives as `{:cdp_event, conn, "Fetch.requestPaused", params, session_id}`;
  handle it in a `handle_info`. The caller is subscribed **before** the domain is
  enabled, so no paused request is missed.

  > #### Drive interception from one long-lived process {: .info}
  >
  > Use the **same process** for `enable_request_interception/2`, the pause handling,
  > and `disable_request_interception/2` — the subscription is keyed to its pid. That
  > process is registered with the browser as the interception owner: if it exits
  > without disabling, the browser auto-`Fetch.disable`s the page, so a crashed or
  > forgetful caller can't leave it bricked (every request paused with no resolver).
  > While interception is enabled you must still resolve every pause.

  Only `:dedicated` pages are supported; a `:session`-transport page is rejected with
  `{:error, {:unsupported_transport, :session}}` (mirroring `authenticate/4`) — its
  subscription and owner-monitor would outlive `close_page`, which never stops the
  shared browser connection.

  Mutually exclusive with `authenticate/4` on the same page — both drive the `Fetch`
  domain. The conflict is **enforced**: enabling interception on an authenticated page
  returns `{:error, {:conflict, :authenticated}}`, and `authenticate/4` on an
  intercepting page returns `{:error, {:conflict, :intercepting}}`. Re-enabling
  interception on a page that already has it returns `{:error, :already_intercepting}`.

  Options:
    * `:patterns` — CDP `RequestPattern`s (default `[%{"urlPattern" => "*"}]`, all requests)
    * `:timeout` — ms for the enable call (default 10_000)
  """
  @spec enable_request_interception(t(), keyword()) :: :ok | {:error, term()}
  def enable_request_interception(%__MODULE__{} = page, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @command_timeout)
    patterns = Keyword.get(opts, :patterns, [%{"urlPattern" => "*"}])

    # Reserve the page's Fetch domain with the browser first: it enforces mutual
    # exclusion with authenticate/4 and monitors this process so the domain is
    # auto-disabled if we die. Only on a successful reservation do we subscribe +
    # enable (on this process, mirroring observe_network/2); roll both back on failure.
    case Browser.reserve_interception(page.browser, page) do
      :ok ->
        with :ok <- subscribe_each(page.conn, [@fetch_paused], timeout),
             {:ok, _} <- do_call(page, "Fetch.enable", %{"patterns" => patterns}, timeout) do
          :ok
        else
          {:error, _} = error ->
            unsubscribe_each(page.conn, [@fetch_paused])
            # A client-side timeout can mean Chrome actually enabled Fetch; disable it
            # best-effort before releasing, so a timed-out enable can't leave the page
            # bricked (Fetch on, no resolver) with the reservation/monitor already gone.
            _ = ok_call(page, "Fetch.disable", %{}, timeout)
            Browser.release_interception(page.browser, page)
            error
        end

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Disables request interception — unsubscribes the caller from `Fetch.requestPaused`
  and disables the `Fetch` domain. Resolve any still-paused requests first.

  Call this from the **same process** that called `enable_request_interception/2`:
  the unsubscribe is keyed to `self()`, so a disable from a different process leaves
  the original subscriber still receiving (now-unresolvable) pauses.
  """
  @spec disable_request_interception(t(), keyword()) :: :ok | {:error, term()}
  def disable_request_interception(%__MODULE__{} = page, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @command_timeout)
    unsubscribe_each(page.conn, [@fetch_paused])
    result = ok_call(page, "Fetch.disable", %{}, timeout)
    # Release the browser-side reservation (demonitors this process) regardless of the
    # disable result, so the eventual owner :DOWN can't re-issue a spurious disable.
    Browser.release_interception(page.browser, page)
    result
  end

  @doc """
  Lets a paused request proceed (`Fetch.continueRequest`), optionally rewriting it.

  `:url`, `:method`, and `:headers` are **verbatim overrides, not merges**. In
  particular `:headers` *replaces the entire request header set*, so passing it to
  set one header drops everything Chrome would otherwise send (`User-Agent`,
  `Accept`, `Cookie`, …). Omit `:headers` to leave the original request headers
  intact (the same gotcha as Puppeteer's `continueRequest({headers})`).

  Options (all optional): `:url`, `:method`, `:headers` (a name => value map or
  keyword list), `:post_data` (a binary or iodata, base64-encoded for you), `:timeout`.
  """
  @spec continue_request(t(), String.t(), keyword()) :: :ok | {:error, term()}
  def continue_request(%__MODULE__{} = page, request_id, opts \\ []) when is_binary(request_id) do
    timeout = Keyword.get(opts, :timeout, @command_timeout)

    params =
      %{"requestId" => request_id}
      |> put_present("url", Keyword.get(opts, :url))
      |> put_present("method", Keyword.get(opts, :method))
      |> put_present("headers", header_entries(Keyword.get(opts, :headers)))
      |> put_present("postData", encode64(Keyword.get(opts, :post_data)))

    ok_call(page, "Fetch.continueRequest", params, timeout)
  end

  @doc """
  Answers a paused request with a synthetic response (`Fetch.fulfillRequest`) — the
  page never hits the network for it.

  Options: `:status` (response code, default 200), `:headers` (a name => value map or
  keyword list), `:body` (a binary or iodata, base64-encoded for you), `:timeout`.
  """
  @spec fulfill_request(t(), String.t(), keyword()) :: :ok | {:error, term()}
  def fulfill_request(%__MODULE__{} = page, request_id, opts \\ []) when is_binary(request_id) do
    timeout = Keyword.get(opts, :timeout, @command_timeout)

    params =
      %{"requestId" => request_id, "responseCode" => Keyword.get(opts, :status, 200)}
      |> put_present("responseHeaders", header_entries(Keyword.get(opts, :headers)))
      |> put_present("body", encode64(Keyword.get(opts, :body)))

    ok_call(page, "Fetch.fulfillRequest", params, timeout)
  end

  @doc """
  Fails a paused request (`Fetch.failRequest`).

  `:reason` (default `:failed`) is one of `:failed`, `:aborted`, `:timed_out`,
  `:access_denied`, `:connection_closed`, `:connection_reset`, `:connection_refused`,
  `:name_not_resolved`, `:internet_disconnected`, `:address_unreachable`,
  `:blocked_by_client`, `:blocked_by_response`. An unknown value returns
  `{:error, {:invalid_error_reason, value}}`.
  """
  @spec fail_request(t(), String.t(), keyword()) :: :ok | {:error, term()}
  def fail_request(%__MODULE__{} = page, request_id, opts \\ []) when is_binary(request_id) do
    timeout = Keyword.get(opts, :timeout, @command_timeout)

    case error_reason(Keyword.get(opts, :reason, :failed)) do
      {:ok, reason} ->
        ok_call(
          page,
          "Fetch.failRequest",
          %{"requestId" => request_id, "errorReason" => reason},
          timeout
        )

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Sets extra HTTP headers sent with every subsequent request on this page.

  `headers` is a map of header name => value; set them before navigating for
  them to apply to that navigation. Lazily enables `Network`. Options: `:timeout`.
  """
  @spec set_extra_headers(t(), %{optional(String.t()) => String.t()}, keyword()) ::
          :ok | {:error, term()}
  def set_extra_headers(%__MODULE__{} = page, headers, opts \\ []) when is_map(headers) do
    timeout = Keyword.get(opts, :timeout, @command_timeout)

    with :ok <- ensure_network(page, timeout),
         {:ok, _} <-
           do_call(
             page,
             "Network.setExtraHTTPHeaders",
             %{"headers" => headers},
             timeout
           ) do
      :ok
    end
  end

  @doc """
  Overrides the page's User-Agent (`Emulation.setUserAgentOverride`).

  Options:
    * `:user_agent_metadata` — a CDP `Emulation.UserAgentMetadata` map (string keys,
      e.g. `%{"platform" => "macOS", "mobile" => false, "brands" => [...]}`). Sets the
      UA Client Hints surface (`navigator.userAgentData`, the `Sec-CH-UA*` headers) so
      it stays consistent with the UA string. Overriding only the string leaves Client
      Hints at Chrome's defaults — a visible `navigator.userAgent` ↔ Client-Hints
      mismatch. Passed through verbatim, so it must match the CDP shape: a partial or
      empty map is **not** dropped — it's sent as-is and Chrome rejects the whole
      `setUserAgentOverride` call. Omit the option entirely to leave Client Hints at
      Chrome's default.
    * `:accept_language` — value for the `Accept-Language` header and `navigator.language`
      (e.g. `"en-US"`).
    * `:timeout` (default 10_000).

  ## Example

      Page.set_user_agent(page, "Mozilla/5.0 (Macintosh…) Chrome/120.0.0.0 Safari/537.36",
        user_agent_metadata: %{
          "platform" => "macOS",
          "platformVersion" => "14.0.0",
          "architecture" => "arm",
          "model" => "",
          "mobile" => false,
          "brands" => [
            %{"brand" => "Chromium", "version" => "120"},
            %{"brand" => "Not=A?Brand", "version" => "24"}
          ]
        },
        accept_language: "en-US"
      )
  """
  @spec set_user_agent(t(), String.t(), keyword()) :: :ok | {:error, term()}
  def set_user_agent(%__MODULE__{} = page, user_agent, opts \\ []) when is_binary(user_agent) do
    timeout = Keyword.get(opts, :timeout, @command_timeout)

    params =
      %{"userAgent" => user_agent}
      |> put_present("userAgentMetadata", Keyword.get(opts, :user_agent_metadata))
      |> put_present("acceptLanguage", Keyword.get(opts, :accept_language))

    case do_call(page, "Emulation.setUserAgentOverride", params, timeout) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  @doc """
  Overrides the viewport via `Emulation.setDeviceMetricsOverride`.

  `width`/`height` are CSS pixels. Options: `:device_scale_factor` (default 1),
  `:mobile` (default `false`), `:timeout`. Returns `:ok`.
  """
  @spec set_viewport(t(), pos_integer(), pos_integer(), keyword()) :: :ok | {:error, term()}
  def set_viewport(%__MODULE__{} = page, width, height, opts \\ [])
      when is_integer(width) and width > 0 and is_integer(height) and height > 0 do
    timeout = Keyword.get(opts, :timeout, @command_timeout)

    params = %{
      "width" => width,
      "height" => height,
      "deviceScaleFactor" => Keyword.get(opts, :device_scale_factor, 1),
      "mobile" => Keyword.get(opts, :mobile, false)
    }

    case do_call(page, "Emulation.setDeviceMetricsOverride", params, timeout) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  @doc """
  Renders the page to PDF (`Page.printToPDF`).

  Returns `{:ok, data}` where `data` is the PDF bytes — or, when `:path` is
  given, the written file path (also a binary). Options: `:path`, `:landscape`
  (default `false`), `:print_background` (default `true`), `:timeout` (default 30_000).
  """
  @spec pdf(t(), keyword()) :: {:ok, binary()} | {:error, term()}
  def pdf(%__MODULE__{} = page, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @screenshot_timeout)

    params = %{
      "landscape" => Keyword.get(opts, :landscape, false),
      "printBackground" => Keyword.get(opts, :print_background, true)
    }

    with {:ok, %{"data" => base64}} <-
           do_call(page, "Page.printToPDF", params, timeout),
         {:ok, bytes} <- decode_base64(base64, :invalid_pdf_data) do
      write_or_return(bytes, Keyword.get(opts, :path))
    end
  end

  defp maybe_full_page(params, true), do: Map.put(params, "captureBeyondViewport", true)
  defp maybe_full_page(params, false), do: params

  defp decode_base64(base64, error_tag) do
    case Base.decode64(base64) do
      {:ok, bytes} -> {:ok, bytes}
      :error -> {:error, {error_tag, String.slice(base64, 0, 500)}}
    end
  end

  defp write_or_return(bytes, nil), do: {:ok, bytes}

  defp write_or_return(bytes, path) do
    case File.write(path, bytes) do
      :ok -> {:ok, path}
      {:error, reason} -> {:error, {:write_failed, reason}}
    end
  end

  # For a wait whose :timeout spans the lazy enable: running out of budget there is
  # the wait's own {:error, :timeout}, not the enable call's.
  defp enable_network_within(page, deadline) do
    case ensure_network(page, remaining(deadline)) do
      {:error, {:timeout, "Network.enable"}} -> {:error, :timeout}
      other -> other
    end
  end

  # Lazily enable the Network domain (idempotent in CDP) so cookie/header ops
  # work without callers opting in at page creation — keeps Page stateless.
  defp ensure_network(page, timeout) do
    case do_call(page, "Network.enable", %{}, timeout) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  # Subscribe the caller to a list of event methods, stopping at the first failure.
  # `timeout` lets a caller fold the registration into an overall deadline; a snapshot is
  # fine — if one subscribe exhausts it the rest are skipped. A budget-exhausted call
  # surfaces as :timeout (the conn is alive, the deadline elapsed) vs :noproc for a
  # genuinely dead conn.
  defp subscribe_each(conn, methods, timeout, session_id \\ nil) do
    Enum.reduce_while(methods, :ok, fn method, :ok ->
      case Connection.subscribe(conn, method, timeout, session_id: session_id) do
        :ok -> {:cont, :ok}
        {:error, {:timeout, :subscribe}} -> {:halt, {:error, :timeout}}
        {:error, :noproc} -> {:halt, {:error, :noproc}}
        {:error, {:ws_closed, _}} = error -> {:halt, error}
      end
    end)
  end

  defp unsubscribe_each(conn, methods) do
    Enum.each(methods, &Connection.unsubscribe(conn, &1))
  end

  defp ok_call(page, method, params, timeout) do
    case do_call(page, method, params, timeout) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp header_entries(nil), do: nil

  # Accept a map or a keyword list (both are natural for headers); Enum.map handles
  # either's {name, value} pairs. A genuinely-wrong shape still raises.
  defp header_entries(headers) when is_map(headers) or is_list(headers) do
    Enum.map(headers, fn {name, value} ->
      %{"name" => to_string(name), "value" => to_string(value)}
    end)
  end

  defp encode64(nil), do: nil
  # Accept a binary or iodata — IO.iodata_to_binary/1 flattens either (and a
  # genuinely-wrong type, e.g. an integer, still raises).
  defp encode64(data), do: Base.encode64(IO.iodata_to_binary(data))

  @error_reasons %{
    failed: "Failed",
    aborted: "Aborted",
    timed_out: "TimedOut",
    access_denied: "AccessDenied",
    connection_closed: "ConnectionClosed",
    connection_reset: "ConnectionReset",
    connection_refused: "ConnectionRefused",
    name_not_resolved: "NameNotResolved",
    internet_disconnected: "InternetDisconnected",
    address_unreachable: "AddressUnreachable",
    blocked_by_client: "BlockedByClient",
    blocked_by_response: "BlockedByResponse"
  }

  defp error_reason(reason) do
    case Map.fetch(@error_reasons, reason) do
      {:ok, cdp} -> {:ok, cdp}
      :error -> {:error, {:invalid_error_reason, reason}}
    end
  end

  @doc false
  @spec keymap(String.t()) :: {:ok, map()} | {:error, {:unknown_key, String.t()}}
  def keymap(key) do
    case Map.fetch(@keymap, key) do
      {:ok, fields} -> {:ok, fields}
      :error -> {:error, {:unknown_key, key}}
    end
  end

  # Page ops thread the page's session id (`nil` for a dedicated page) so the same
  # code path serves both the one-socket-per-page and the multiplexed transports.
  defp do_call(%__MODULE__{conn: conn, session_id: session_id}, method, params, timeout) do
    Connection.call(conn, method, params, timeout, session_id: session_id)
  end
end
