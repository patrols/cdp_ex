# Changelog

All notable changes to this project are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres
to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.15.0] - 2026-12-22

### Changed
- `t:CDPEx.error_reason/0` gains two members, both classified `:transient`: `:target_crashed` (a page whose renderer crashed; #156) and `{:launch_crashed, reason}` (a `CDPEx.Pool` launch task that crashed or returned something unexpected; #159). An exhaustive `case` over error reasons needs clauses for them.
- The process that watches a navigation wait is labelled `{:cdp_page_helper, :target_watch, target_id}` (was `:detach_watch`) and now runs for `:dedicated` pages too, to catch a renderer crash (#156).
- `:proxy` rejects two inputs that used to put credentials on Chrome's command line or drop them: a URL with a path, query or fragment (usually an unencoded `/`, `?` or `#` in the password, which made it misparse and launch without auth) returns `{:invalid_proxy, {:malformed_url, _}}`, and a keyword or map `:server` containing `@` returns `{:invalid_proxy, :userinfo_in_server}`. A trailing `/` is still accepted (#157).
- A keyword or map `:proxy` with only one of `:username` and `:password` returns `{:invalid_proxy, :incomplete_credentials}`, and one whose `:username` or `:password` isn't a string `{:invalid_proxy, {:invalid_credentials, :username | :password}}`, instead of launching through the proxy without auth. Neither echoes the values. Both absent, `nil` or `""` is still an open proxy (#158).
- `{:invalid_proxy, {:malformed_url, _}}` carries `:redacted` instead of the URL with its userinfo stripped: a malformed URL can hold its password outside the userinfo, so it is never echoed (#157).
- The internal state of `CDPEx.Browser`, `CDPEx.Fetch` and `CDPEx.Pool` changes shape with no `code_change/3`: restart running browsers and pools across this upgrade rather than hot-upgrading them (#157).
- `CDPEx.Pool.checkin/2` from a process other than the one that checked the browser out is ignored with a warning, so a browser still in use can't be handed to another caller. Its cast message changes shape: restart running pools across this upgrade rather than hot-upgrading them. Ported from someson/cdp_ex (#159).
- `CDPEx.Pool.checkout/2` (and the `with_browser/3` timeout or `with_page/3` `:checkout_timeout`) raises `ArgumentError` for a negative timeout, which used to be treated as `0`, as it does for a float, an atom or anything above `4_294_967_295`. Ported from someson/cdp_ex (#159).
- A `CDPEx.Pool` `start_fun` returning neither `{:ok, _}` nor `{:error, _}` fails the waiter with `{:launch_crashed, {:unexpected_launch_result, term}}` (was `{:unexpected_launch_result, term}`). Ported from someson/cdp_ex (#159).

### Fixed
- A CDP frame whose JSON carries a lone UTF-16 surrogate escape (e.g. page JS slicing an emoji in half, then `Page.html/2` or `Page.evaluate/3`) is no longer dropped, leaving its caller to wait out the whole timeout: each lone surrogate becomes U+FFFD and the frame is decoded again. Ported from someson/cdp_ex (#156).
- A trusted `Page.click/3` or `Page.click_text/3` on a page with CSS `scroll-behavior: smooth` clicked where the target was before the scroll (often off screen) and still returned `:ok`. The target is now scrolled into view instantly, including inside a smooth-scrolling container. Ported from someson/cdp_ex (#156).
- A page whose renderer crashed (out of memory, `chrome://crash`) left every call on it, and a `navigate/3`, `wait_for_navigation/2` or `wait_for_network_idle/2` in flight, waiting out its full timeout. On `Inspector.targetCrashed` the page's in-flight calls, `CDPEx.Connection.await_event/4` waiters and those waits now return `{:error, :target_crashed}` at once, and so does every later call or wait until a `Page.navigate`, `Page.reload` or `Page.navigateToHistoryEntry` succeeds or Chrome reports `Inspector.targetReloadedAfterCrash`. `Target.*` and `Fetch.*` calls, which the browser serves, still go through, and one in flight at the crash still gets Chrome's reply, so a page using `authenticate/4` or request interception can recover too. `:target_crashed` joins `t:CDPEx.error_reason/0` and classifies as `:transient`. Ported from someson/cdp_ex (#156, #158).
- On a page whose renderer crashed, `Page.navigate(page, url, response: true)` navigates to `about:blank` first to bring up a new renderer (the lazy `Network.enable` it needs is refused until then), then navigates to `url` and returns its response, so retrying it on the same page recovers. Both steps share `:timeout`, and a failed recovery navigation returns its own error (#158).
- Proxy and `Page.authenticate/4` credentials no longer show up in crash reports, `:sys.get_status/1` or `:sys.get_state/1`. `CDPEx.Browser`, the page's `CDPEx.Fetch` handler and `CDPEx.Pool` (for a `:proxy` in `launch_opts`) hold them in a closure instead of plain fields, and `CDPEx.Connection` masks the params of a `Fetch.continueWithAuth` call in its crash report and formatted `:sys` debug log (OTP 25+; not a call still queued in its mailbox, nor the raw debug term `:sys.get_status/1` returns when debug logging is on). A malformed `:proxy` URL no longer echoes its password in the `{:invalid_proxy, {:malformed_url, _}}` error (a scheme-less `"user:pass@host:8080"` used to come back whole), and an unsupported `:proxy` value is reported by type (`{:invalid_proxy, {:unsupported, :tuple}}`) instead of echoed. A charlist `:proxy` returns `{:invalid_proxy, {:unsupported, :list}}` instead of a `badarg` error carrying the whole URL. A supervisor's child spec still holds `:proxy` in plain text; see the Proxy section of `CDPEx.launch/1`. Ported from someson/cdp_ex#27 (#157).
- Launch options that aren't a keyword list (`CDPEx.launch/1`, `CDPEx.Browser.start_link/1`, a `CDPEx.Pool`'s `:launch_opts`) raise an `ArgumentError` that names only their type. The message used to `inspect` them whole, `:proxy` password included, and a map passed to `Browser.start_link/1` raised a `FunctionClauseError` carrying it. Pool options passed to `CDPEx.Pool.start_link/1` or a child spec (`{CDPEx.Pool, opts}`) as a map (or a list with non-keyword entries) likewise raise a type-only `ArgumentError` instead of a `FunctionClauseError` carrying them (#157, #158).
- Chrome no longer outlives a VM that exits without running `terminate/2` (`kill -9`, the OOM killer, `System.halt/1`): on Unix it runs under a `/bin/sh` watchdog that kills it when the Port's stdin closes, and keeps the Port's OS pid. On Linux the watchdog kills only while Chrome is still its parent, so a reused pid is left alone. An exec failure under the wrapper returns `{:launch_failed, {:spawn, :eacces | :enoent}}`; a Chrome wrapper script that exits 126 or 127 by itself still returns `{:chrome_exited, status, stderr}`. Ported from someson/cdp_ex (#159).
- Temp profile dirs are named `cdp_ex-<os_pid>-<n>` and never reused, so two VMs on one host no longer collide on one (Chrome's `SingletonLock` exit 21, or `stop/1` deleting another VM's profile). After 10 taken names `launch/1` returns `{:launch_failed, {:user_data_dir, :eexist}}`. Ported from someson/cdp_ex (#159).
- Temp profile dirs left by a VM that died without cleanup are removed by the next launch on the host: only dirs that belong to this user, whose OS pid is gone and whose owner marker (a small regular file) names this host and pid namespace. Ported from someson/cdp_ex (#159).
- A `CDPEx.Connection.await_event/4` waiter or a `Page.wait_for_response/3` `:trigger` wait is dropped as soon as its caller dies instead of matching every event until its timeout (#132). Ported from someson/cdp_ex (#159).
- An invalid `CDPEx.Pool.checkout/2` timeout raises `ArgumentError` in the caller instead of crashing the pool and its warm browsers, and a crashed pool launch task returns `{:launch_crashed, reason}`, now part of `t:CDPEx.error_reason/0` and classified `:transient`. Ported from someson/cdp_ex (#159).

## [0.14.0] - 2026-10-22

### Changed
- A caller that doesn't trap exits and used to survive a linked process crashing, or an `exit/2` (such as Oban's job timeout), during a throwaway-browser `with_page/3` now terminates with that signal's reason once the call returns or unwinds (see Fixed). The signal still doesn't interrupt `fun`, so pass `:deadline` to bound the call itself (#139, #140).

### Fixed
- `with_page/3` with a throwaway browser no longer lets a caller outlive an exit signal that arrived during the call. The call traps exits, so a foreign signal (a linked process crashing, or an `exit/2` such as Oban's job timeout) used to become a message left in the mailbox, and a caller that doesn't trap exits ran on. It is now re-sent as a signal when `with_page` returns or unwinds, so the caller terminates with that reason; a `:normal` one is dropped, and a caller that traps exits still gets the message (#139). An EXIT from the throwaway browser itself is never re-delivered (#140).

## [0.13.0] - 2026-10-22

### Added
- `CDPEx.Page.wait_for_response/3` takes a `:trigger` function (e.g. `fn -> Page.click(page, "#btn") end`). The wait is registered, and `Network` enabled, before `trigger` runs, so a response (or, on a `:session` page, a detach) that arrives while it runs is no longer missed; the docs cover the error and `:timeout` rules, and a trigger never fires once `:timeout` is spent. Calls without `:trigger` behave as before (#131, #133).

### Changed
- `Page.wait_for_response/3` and `Page.wait_for_network_idle/2` return `{:error, :timeout}` where an enable that ran out of budget used to return `{:error, {:timeout, "Network.enable"}}` (#135).
- Under `with_page/3`'s `:deadline`, an invalid `:discovery_timeout` (e.g. `"5000"`) raises `ArgumentError` instead of being replaced by the deadline (#130).

### Fixed
- `Page.wait_for_response/3` and `Page.wait_for_network_idle/2` return their documented `{:error, :timeout}` when the lazy `Network.enable` uses up `:timeout`, instead of `{:error, {:timeout, "Network.enable"}}`; with `:trigger`, an outcome that already arrived (a match, a detach, a dropped connection) is returned instead (#135, #136).
- `connect/2` with `discovery_timeout: :infinity` raised `ArithmeticError` from inside discovery; `:infinity` now means no limit on the `/json/version` exchange. Any other value that isn't `nil` or an integer in `0..4_294_967_295` (e.g. `"5000"`, `-1`, `1.5`) raises `ArgumentError` in the caller (#130).

## [0.12.0] - 2026-10-22

### Changed
- Return values change for callers that matched the old failure shapes (details under Fixed):
  - `with_page/3` raises `ArgumentError` for an invalid launch option instead of returning `{:error, {%ArgumentError{}, _}}` (#127).
  - Under a `:deadline`, `with_page/3` raises for `launch_timeout: nil` or `:infinity`, which the deadline used to replace (#127).
  - A `:session` page's waits on a closed socket return `{:error, {:ws_closed, _}}` instead of `{:error, :noproc}` (#124).
  - A `:session` page whose target closed or detached fails its calls and waits with `{:error, {:session_closed, session_id}}` instead of running to `{:error, {:timeout, _}}` (#123).
  - Calls that used to exit or raise on a gone or dying process now return `{:error, _}` or `:ok`, so a `rescue`/`catch :exit` around them no longer fires (#124).

### Fixed
- Runtime failures now come back as `{:error, reason}` instead of a raise or an exit in the caller, so `with_page/3` no longer needs a `rescue`/`catch :exit` around it. Invalid arguments still raise, and a raise, throw or exit from `with_page/3`'s own `fun` still propagates. The guarantee covers return values, not links: a browser started with `launch/1` or `connect/2` stays linked to the process that started it, so a browser that stops on its own (Chrome died) still sends that process an exit signal (#124).
  - A failed `CDPEx.launch/1`, `connect/2` or `Connection.start_link/2` returns its error to a caller that doesn't trap exits instead of killing it, and on OTP 24/25 no longer leaves a stray `{:EXIT, pid, reason}` in the caller's mailbox (it did after #120).
  - A Chrome that can't be spawned, or whose profile dir can't be created, returns the new `{:error, {:launch_failed, {:spawn | :user_data_dir, reason}}}` (classified `:unknown`).
  - `new_page/2`, `close_page/2` and `Page.authenticate/4` on a browser that is gone or dies mid-call return `{:error, :noproc}`, and a request it can't serve in time returns `{:error, {:timeout, :new_page | :close_page | :authenticate}}`. An abandoned `authenticate/4` still releases its half-armed handler. `with_page/3` and `Pool.with_page/3` on such a browser return the same.
  - `Connection.call/5` params that JSON can't encode (e.g. a non-UTF-8 binary) return `{:error, {:invalid_args, _}}` instead of crashing the connection and every page on it.
  - `Connection.subscribe/4` returns `{:error, :noproc}`, `{:error, {:timeout, :subscribe}}` or `{:error, {:ws_closed, reason}}` instead of exiting, so a `:session` page's `observe_network/2` and similar waits on a closed socket now return `{:error, {:ws_closed, reason}}` where they returned `{:error, :noproc}` (still `:transient`); `unsubscribe/2` is `:ok` on a gone connection; `call/5`, `await_event/4` and `Pool.checkout/2` return `{:error, :noproc}` for a process killed mid-call.
  - `CDPEx.stop/1`, `Pool.stop/1` and `Connection.close/1` are `:ok` on a process that is already gone, and log a warning when it stopped with anything other than a clean or already-gone reason.
  - The relay behind `Page.authenticate/4` is labelled `{:cdp_authenticate, target_id}`.
- An invalid launch option (e.g. `extra_args: [123]`, `window_size: {0, 600}`, `headless: nil`) raises `ArgumentError` in the caller of `CDPEx.launch/1`, `with_page/3`, `Browser.start_link/1`, `Pool.start_link/1` and `Chrome.launch/1`. It used to raise inside the browser process during startup, which killed a caller that doesn't trap exits; `with_page/3` returned it as `{:error, {%ArgumentError{}, stacktrace}}` instead, so match on the raise now. Under a `:deadline`, `launch_timeout: nil` or `:infinity` used to be replaced by the deadline and now raises too (#127).
- A `transport: :session` page whose target closed or detached no longer leaves its calls and waits running to their own timeouts. Calls fail with the new `{:error, {:session_closed, session_id}}` (classified `:transient`, like a dedicated page's `:noproc`): one in flight when the session detaches fails at once, and a later one fails on Chrome's "session not found" reply, which used to be dropped because it carries no `sessionId`. `navigate/3`, `wait_for_navigation/2`, `wait_for_network_idle/2`, `wait_for_response/3` and session-scoped `CDPEx.Connection.await_event/4` waiters end with the same error on the detach, and `wait_for_selector/3`, `wait_for_function/3` and `click/3 :wait` stop retrying. `with_page/3`'s `:deadline` (and `CDPEx.Pool.with_page/3`'s) now returns near the deadline on session pages too. A `Connection.subscribe/4` to `"Target.detachedFromTarget"` (or `:all`) scoped to a session now also receives that session's own detach (#123).

## [0.11.0] - 2026-10-21

### Added
- `CDPEx.Page.click/3` `:wait` option: a total budget (ms) for the element to appear and get a clickable box. The whole locate + click is retried, 100ms apart, while the element is missing, has no box, or the page has no execution context mid-navigation; any other error returns at once, and nothing is retried after the mouse events are dispatched, so a click never fires twice. Defaults to `0` (one attempt, as before); `:timeout` is still the per-call timeout (#119).
- `CDPEx.Page.click_text/3`: click an element by its text content (`textContent`, whitespace-normalized like XPath `normalize-space()`, exact match). Clicks the innermost match, resolving a boxless one (an SVG `<title>`, a `display: contents` span) to its clickable HTML ancestor, and prefers a visible target so a hidden duplicate (`display: none`, `visibility: hidden`, `opacity: 0`) doesn't win. Takes `:selector`, `:wait` and `:trusted`. Returns the new `{:error, {:text_not_found, text}}` (`:terminal`) when nothing matches (#119).
- `CDPEx.Page.scroll/3`: scroll the window to `:top`, `:bottom` or `{x, y}`, instantly even under `scroll-behavior: smooth` (#119).
- `CDPEx.with_page/3` takes a `:deadline` (ms) bounding the whole call, launch included. If `fun` hasn't returned by then, the browser resource is torn down underneath it (a throwaway browser is stopped; with a browser pid only the page is closed) and `with_page` returns `{:error, :deadline_exceeded}`, a new `:transient` reason. `fun` keeps running in the calling process. Emits `[:cdp_ex, :with_page, :deadline_exceeded]`. See the `with_page/3` docs for what it can't interrupt (#120).

### Fixed
- `CDPEx.with_page/3` with launch options no longer kills a caller that doesn't trap exits when the launch fails; it returns `{:error, reason}`. On OTP 24/25 the failed start's `{:EXIT, pid, reason}` is left in the caller's mailbox instead (#120).

### Changed
- CDPEx's own lockfile now uses `mint` 1.11.0 (and `hpax` 1.1.0), which fix EEF-CVE-2026-91043 (HPACK-indexed cookie fields bypass `max_header_list_size`), EEF-CVE-2026-92103 (HTTP/2 oversized frames buffered before the `max_frame_size` check), and EEF-CVE-2026-94194 (HTTP/1 chunked framing applied when chunked is not the final transfer coding). This release doesn't raise the version floor, so run `mix deps.update mint hpax` in your project to pick up the fixes (#112).

## [0.10.0] - 2026-09-21

### Added
- Process labels on every GenServer and task CDPEx starts, so a pid in a crash report, `:observer`, or Phoenix LiveDashboard identifies itself: `{:cdp_browser, os_pid}` (the Chrome OS pid; `:starting` before it is known, `:connected` in connect-mode, `:launched` when the OS pid is unavailable), `{:cdp_connection, target}` (the DevTools path, which distinguishes the browser socket from a dedicated page socket; the query string is stripped since it can carry an auth token), `{:cdp_page_helper, :idle_wait | :capture, target_id}` for the helpers behind `wait_for_network_idle/2` and `navigate/3` with `response: true`, `{:cdp_fetch_auth, source}`, `{:cdp_fetch_disable, conn}`, and `{:cdp_pool, size}` / `{:cdp_pool_launch, pool}`. The `Task.Supervisor` inside `CDPEx.Pool` stays unlabelled — OTP offers no way to label a supervisor from outside it. Labels are set on Elixir 1.17+ and compile to a no-op on 1.15/1.16; see the README's "Process labels" section (#103).
- `[:cdp_ex, :network_idle, :watching]` telemetry event — fires when `CDPEx.Page.wait_for_network_idle/2`'s helper has finished setting up (subscribed, `Network` enabled, events that arrived during enable discarded) and starts counting in-flight requests. Everything before it is setup, so a request that starts earlier is deliberately not counted. Measurements `%{system_time}`, metadata `%{session_id}` (`nil` for a dedicated page connection). Silent by default like every other CDPEx event; see `CDPEx.Telemetry` (#101).

### Changed
- Bumped `mint` to 1.10.1 for EEF-CVE-2026-82672 (HTTP/1 chunk-size tail response smuggling), which `mix hex.audit` had started failing CI on (#107).

### Fixed
- `CDPEx.Page.navigate/3` no longer ends its readiness wait on a lifecycle milestone that belongs to a *previous* document. A fresh page's `about:blank` emits `networkAlmostIdle` ~500ms after the target is created (with the old `loaderId`), and Chrome replays lifecycle events on `Page.setLifecycleEventsEnabled`; either could land mid-navigation and be matched on name alone. With `response: true` (#31) that closed the capture window before the main-document response and surfaced as an intermittent `{:error, {:no_document_response, url}}` instead of the real status (seen in CI on a loaded runner); on the default path it could return `{:ok, page}` before the real document had loaded. The milestone is now pinned to the navigation's `loaderId` (+ `frameId`) on both paths, and re-pinned to a successor document when one replaces ours after it commits (a `<meta http-equiv="refresh">`, a JS `location` change, a waiting-room bounce — the original document never reaches network-quiet, so without the re-pin such pages would only return at the deadline; Puppeteer's `LifecycleWatcher` reaches the same outcome by accepting any loader other than the pre-navigation one). With `response: true` the reported `%{status, url}` stays that of the document you navigated to, as before. Correlation only rejects when both sides carry an id and they differ, so an absent `loaderId` (optional on the `Page.navigate` result) never makes the milestone unmatchable. `wait_for_navigation/2` has no `loaderId` to pin to (the caller triggered the navigation) and keeps its name-only match (#106).

## [0.9.0] - 2026-06-14

### Breaking
- `CDPEx.Page.click/3` now dispatches a **trusted** `Input` mouse event by default
  (real `event.isTrusted`, hit-tested at the element's center after scroll-into-view)
  instead of a synthetic `el.click()`. Pass `trusted: false` for the old synthetic
  behavior. A trusted click can newly fail with `{:error, {:not_clickable, css}}`
  for an element with no usable box (zero-size / off-screen even after scroll) (#72).
- `CDPEx.Protocol.parse_ws_url/1` now returns a 4-tuple `{scheme, host, port, target}`
  (was `{host, port, path}`) and accepts `wss://` again (reversing the 0.8.0
  rejection), enabling TLS DevTools endpoints / cloud browser providers behind
  `connect/2`. The added leading `scheme` element is a breaking change for any caller
  destructuring the old 3-tuple — update `{host, port, path} = parse_ws_url(url)` to
  `{_scheme, host, port, target} = parse_ws_url(url)`. The fourth element is now the
  WebSocket request target (path **plus any `?query`**), so a token-bearing cloud
  endpoint (`wss://host/cdp?token=…`) keeps its query through the upgrade (#73).

### Added
- `CDPEx.connect/2` — drive an already-running Chrome instead of launching one.
  Accepts a `ws://`/`wss://` browser URL or an `http://`/`https://` base URL
  (discovered via `GET /json/version`). Returns the same handle as `launch/1`;
  `stop/1` closes only the pages cdp_ex opened and never reaps the remote Chrome.
  Pages default to `:session` transport (`:dedicated` over a connected browser is
  not yet supported — returns `{:error, {:unsupported_transport, :dedicated}}`).
  `wss://` is verified against the OS trust store (`:public_key.cacerts_get()`),
  with `:insecure` / `:cacertfile` / `:cacerts` escape hatches; `:discovery_timeout`
  bounds a slow remote `/json/version`. A failed endpoint
  discovery returns `{:error, {:connect_discovery_failed, reason}}` (classified
  `:unknown`). Combining `:proxy` with `:connect` is rejected with
  `{:error, {:unsupported_with_connect, :proxy}}` (a `--proxy-server` flag can't
  apply to a Chrome cdp_ex didn't launch). `with_page([connect: endpoint], fun)` is
  the one-shot form (#73).
- `CDPEx.Page.type/4` — focus an element and enter text via `Input.insertText` (#72).
- `CDPEx.Page.press/4` — press a named key (`Enter`, `Tab`, `Escape`, `Backspace`,
  `Delete`, the arrows, `Home`, `End`) with real `keyDown`/`keyUp` events; a `nil`
  selector targets the currently-focused element. An unsupported key returns
  `{:error, {:unknown_key, key}}` (#72).

### Fixed
- The page WebSocket URL now brackets an IPv6 host (`ws://[::1]:9222/…`) instead
  of producing a malformed `ws://::1:9222/…`, so a `:dedicated` page can be opened
  against a Chrome bound to an IPv6 address (#73).
- `CDPEx.Page.observe_network/2` now scopes its subscription to the page's
  session, so on a `:session`-transport connection a caller receives only that
  page's `Network` events instead of every session's on the shared socket.
  `wait_for_network_idle/2` — which already filtered other sessions out in its
  own receive loop — is now scoped at the source too, so it no longer receives
  siblings' events at all. `CDPEx.Connection.subscribe/4` gains a `session_id:`
  option (default `nil` = all sessions, the prior behaviour) (#27).

## [0.8.0] - 2026-06-14

### Breaking
- `CDPEx.Page.evaluate/3` (and `call_function/3`, which delegates to it) now
  return `{:error, {:unserializable_value, uv}}` for a result Chrome can only
  express as an `unserializableValue` (`NaN` / `Infinity` / `-0` / `BigInt`),
  carrying the raw string. These previously fell through to
  `{:error, {:unexpected_evaluate, _}}` — which now means only an *unrecognized*
  result envelope. Update any matcher; the new reason classifies as `:terminal`.
  This lets callers tell a recoverable unserializable value from a malformed
  result (#75).

### Changed
- `CDPEx.Protocol.parse_ws_url/1` now rejects `wss://` (and any non-`ws://`
  scheme) with an `ArgumentError`. CDPEx launches a local Chrome and speaks
  plaintext `ws://` to its `DevToolsActivePort`, and there is no public
  connect-to-remote API, so the connect path was always plaintext — accepting
  `wss://` only to fail at connect was a latent contract mismatch. Connecting to
  a remote/TLS DevTools endpoint is tracked in #73.
- `CDPEx.Page.click/3` doc now states it dispatches a **synthetic** DOM `.click()`
  (not a trusted OS-level input event); real `Input`-domain dispatch is tracked
  in #72.
- `CDPEx.Page.evaluate/3` / `CDPEx.Protocol.evaluate_result/1` docs now describe
  the real `returnByValue` outcomes (verified against live Chrome): a DOM node or
  function serializes lossily to `{:ok, %{}}`; an unserializable number (`NaN` /
  `Infinity` / `-0` / `BigInt`) surfaces as `{:error, {:unserializable_value, _}}`
  (see Breaking, above); a value Chrome can't serialize (`window`, a circular
  object, a `Symbol`) fails the call as `{:error, {:cdp_error, "Runtime.evaluate", _}}`.
  Covered by unit, doctest, and integration tests.

## [0.7.0] - 2026-06-06

### Added
- `CDPEx.launch/1` (and `with_page/3`, `CDPEx.Pool`) accept a `:proxy` option — a URL (`"http://user:pass@host:8080"`) or keyword list (`[server:, scheme:, username:, password:]`). It sets Chrome's `--proxy-server` and, for an authenticated proxy, **automatically answers the auth challenge on each `:dedicated` page**, so callers just `new_page` + `navigate` (no manual `authenticate/4`). A credentialed proxy requires `:dedicated` transport (`:session` returns `{:error, {:unsupported_transport, :session}}`) and can't combine with `enable_request_interception/2` on the same page (both drive `Fetch`); a malformed value — or combining `:proxy` with a full `:args` override (which would discard the injected `--proxy-server`) — fails the launch with `{:error, {:invalid_proxy, _}}`. Parsing lives in the new `CDPEx.Proxy` module (#62).
- `CDPEx.Page.set_user_agent/3` accepts `:user_agent_metadata` (a CDP `Emulation.UserAgentMetadata` map) and `:accept_language`, passed through to `Emulation.setUserAgentOverride`. Overriding only the UA string leaves the UA Client Hints surface (`navigator.userAgentData`, the `Sec-CH-UA*` headers) at Chrome's defaults — a visible `navigator.userAgent` ↔ Client-Hints mismatch; `:user_agent_metadata` keeps them consistent (#34).

## [0.6.0] - 2026-06-04

### Added
- `CDPEx.classify_error/1` and `CDPEx.transient?/1` — classify any `{:error, reason}` CDPEx returns as `:transient` (a fresh attempt may succeed — connection dropped or couldn't be established, timeout, Chrome died or was slow to start, an internal helper crashed, or a connection-layer `net::ERR_*` navigation failure such as `ERR_CONNECTION_REFUSED` / `ERR_TIMED_OUT`), `:terminal` (deterministic — selector miss, JS exception, usage/validation error, missing Chrome binary), or `:unknown` (payload- or timing-dependent — an ambiguous `net::ERR_*` navigation error such as DNS / blocked / aborted, a CDP error code, or a no-document navigation — you decide). The library owns the transient/terminal decision and tracks the error surface as it evolves, so retry logic isn't reimplemented (and re-drifted) in every caller. The return type is the named `t:CDPEx.error_classification/0`. See the "Error handling" section of the `CDPEx` docs (#56). **Consumer note:** `transient?/1` treats `:unknown` as **not** transient (conservative); retries remain the caller's responsibility (bound attempts, back off, and re-establish the resource — don't retry a dead handle).
- `t:CDPEx.error_reason/0` reconciled with what the public ops actually return: added `{:capture_failed, _}` / `{:idle_wait_failed, _}` (helper crashes from `navigate/3` `response: true` and `wait_for_network_idle/2`, returned since 0.5.0) and `{:ws_connect, _}` / `{:ws_upgrade, _}` (browser-socket connect/upgrade failures from `launch/1` and `new_page/2`) — all previously missing from the aggregate type. No runtime change. A compile-time coverage test now fails if any `error_reason/0` member lacks a `classify_error/1` exemplar, so a documented member can't be added to the type without being classified (the reverse direction — an error the code produces but never adds to the type — stays a review responsibility) (#56).

## [0.5.0] - 2026-06-04

### Changed
- `CDPEx.Pool` now launches browsers **asynchronously**. A cold Chrome start used to run synchronously inside the pool process, blocking every other checkout, checkin, and timeout for its duration (a few seconds), so a short `:checkout_timeout` was unreliable while the pool grew to `:size`. Each launch now runs in its own task: the pool stays responsive during warmup, launches for simultaneous waiters run concurrently, and `:checkout_timeout` is honored even mid-launch. Behavior is otherwise unchanged — `count + in-flight launches` never exceeds `:size`, a launch failure surfaces to the caller, and a launched browser is adopted (re-linked) by the pool so its crash handling and `terminate` reaping are preserved (#22).

### Fixed
- `CDPEx.Page.navigate/3` with `response: true` no longer disturbs a same-process `observe_network/2` subscription. The document-response capture now runs in a short-lived, isolated helper process with its own `Network.responseReceived` subscription and mailbox, so a caller that is also observing the network on the same page keeps its subscription and its buffered events intact (previously the navigation unsubscribed the caller and drained those events). Cross-process observation was already unaffected (#42).
- `CDPEx.Page.wait_for_network_idle/2` no longer disturbs a same-process `observe_network/2` subscription — the same fix as #42 applied to the idle wait. The in-flight tracking now runs in an isolated helper process, so a caller observing the network on the same page keeps its subscription and buffered events intact (previously the idle wait tore down the overlapping request-lifecycle subscriptions and drained those events). An abnormal crash of the internal helper surfaces as `{:error, {:idle_wait_failed, reason}}` (#48).
- `CDPEx.Page.authenticate/4` no longer leaves a page stuck on `{:error, :already_authenticated}` when its caller times out. If the 15s call deadline elapses during a slow arm (severe scheduler starvation), the caller used to depart while the page stayed armed with no way to recover but closing it. The `CDPEx.Browser` now monitors the authenticating caller and, on its departure, cancels the orphaned `Fetch` handler — which disables `Fetch` (releasing any paused request) and stops, clearing the page's auth entry so it can be authenticated again (#40).
- `CDPEx.Page.navigate/3` and `wait_for_navigation/2` now treat `:timeout` as a true overall ceiling. Previously the lazy `Network.enable` and the event subscription each drew from a fresh budget *on top of* the navigation wait, so a slow connection could block well past `:timeout` (worst case ~2×). One absolute deadline now spans enable + subscribe + navigate + the readiness/capture wait — matching `wait_for_response/3` and `wait_for_network_idle/2`. `CDPEx.Connection.subscribe/3` gained an optional `timeout` so the subscription can be folded into that deadline, and the internal capture/idle helper enforces the deadline with a force-kill backstop (#49).

## [0.4.0] - 2026-06-04

### Added
- `CDPEx.Page.navigate/3` accepts `response: true` to return `{:ok, page, %{status, url}}` — the main document's HTTP status and final (post-redirect) URL, correlated to the navigation by its `loaderId`. Lets callers detect a 403 wall / 404 / login-redirect instead of treating every navigation as success. Lazily enables the `Network` domain; returns `{:error, {:no_document_response, url}}` when no document response arrives (#31).
- `CDPEx.Page.wait_for_response/3` blocks until a network response whose URL matches a function / `Regex` / substring arrives, returning the `Network.responseReceived` params (HTTP status + `requestId` for a follow-up `response_body/3`) — for an XHR/`fetch` kicked off by a `click/3` (#32).
- `CDPEx.Page.wait_for_network_idle/2` blocks until the network is idle (≤ `:max_inflight` in-flight requests for `:idle_time` ms continuously) — the Puppeteer "networkidle" primitive for waiting out SPA hydration (#32).
- `:telemetry` instrumentation — CDPEx emits launch + navigate spans, page open/close events, and error events (Chrome exit, browser-connection down, WebSocket close). Silent by default (no handlers attached); see `CDPEx.Telemetry` for the event taxonomy. Adds a `{:telemetry, "~> 1.2"}` dependency (#33).

### Breaking
- `CDPEx.Connection.await_event/4` now returns `{:ok, params}` (the matched event's params) on a match, instead of a bare `:ok` (#32).
- Request interception ↔ `authenticate/4` mutual exclusion is now **enforced** (it previously failed silently — returning a misleading `:ok` while breaking the page, since both drive the `Fetch` domain). On the same page: `enable_request_interception/2` returns `{:error, {:conflict, :authenticated}}` when the page is authenticated, `authenticate/4` returns `{:error, {:conflict, :intercepting}}` when it's intercepting, and re-enabling interception returns `{:error, :already_intercepting}` (was `:ok`). Interception also now rejects a `:session`-transport page with `{:error, {:unsupported_transport, :session}}`, matching `authenticate/4`. Update any caller that only matched `:ok` on these paths (#30).

### Fixed
- `CDPEx.Page` request interception no longer bricks the page when its owner dies: `CDPEx.Browser` now monitors the process that called `enable_request_interception/2` and auto-`Fetch.disable`s the page (off the Browser process, so a hung connection can't stall other pages) if that process exits without disabling — a crashed or forgetful caller can't leave every request paused with no resolver (#30).
- `CDPEx.Page.authenticate/4` no longer blocks the `CDPEx.Browser` GenServer for the duration of `Fetch.enable`: the per-page Fetch handler now arms asynchronously and signals readiness, so the browser keeps serving other pages while a page authenticates. `authenticate/4` still returns only once interception is armed, preserving the "armed before `navigate/3`" guarantee (#36).
- Compiles cleanly on **Elixir 1.20** under `--warnings-as-errors` (dropped an unused `require`; pinned bitstring sizes in the test WebSocket parser). CI now covers Elixir 1.15 / 1.19 / 1.20.

## [0.3.0] - 2026-06-03

### Added
- `CDPEx.Pool` — a fixed-size pool of reusable browsers (`checkout/2`, `checkin/2`, `with_browser/3`, `with_page/3`) that keeps Chrome warm so a per-job fetch avoids a cold launch. Lazy launch up to `:size`, blocking checkout with timeout, automatic reclaim of a crashed caller's browser, and on-demand relaunch of a crashed one.
- `CDPEx.Page.observe_network/2`, `stop_observing_network/2`, and `response_body/3` — observe a page's network traffic (subscribe the caller to `Network.requestWillBeSent` / `responseReceived` events) and fetch a response body by requestId. Builds on the existing event-subscription machinery and the lazy `Network.enable`.
- `CDPEx.Page.authenticate/4` — answer proxy (`--proxy-server`) or HTTP Basic auth challenges with credentials, so authenticated proxies and Basic-auth-gated origins work. Backed by a per-page `CDPEx.Fetch` handler that enables the `Fetch` domain, auto-continues paused requests, and answers `authRequired` (with a `:source` filter and a bad-credentials loop guard). Supported on `:dedicated` pages only — a `:session` page returns `{:error, {:unsupported_transport, :session}}` (its handler would outlive the shared connection); an unknown `:source` returns `{:error, {:invalid_source, value}}`. Authenticating a page from another browser (or an already-closed one) returns `{:error, :unknown_page}`, and re-arming an already-authenticated page returns `{:error, :already_authenticated}`.
- `CDPEx.Page` request interception — `enable_request_interception/2` / `disable_request_interception/2` pause matching requests (delivering `Fetch.requestPaused` to the calling process), each resolved with `continue_request/3` (optionally rewriting url/method/headers/post-data), `fulfill_request/3` (a synthetic response), or `fail_request/3` (an error reason; unknown reasons return `{:error, {:invalid_error_reason, value}}`). Event-driven like `observe_network/2`; mutually exclusive with `authenticate/4` per page (both drive the `Fetch` domain).
- `t:CDPEx.error_reason/0` — a documented (best-effort) type of the `{:error, reason}` shapes CDPEx returns, so consumers know which tagged kinds to match. Not closed/exhaustive — kinds like `{:cdp_error, method, payload}` wrap open data.

### Breaking
- **Error-reason shapes normalized toward tagged tuples** (#20). A reason shape is a public contract — a matcher on the old bare atom silently falls through its catch-all with no compile/Dialyzer warning, so update any matchers:
  - `CDPEx.Connection.await_event/4` timeout: `{:error, :timeout}` → `{:error, {:timeout, :await_event}}`, sharing the `{:timeout, _}` shape with `call/5`'s `{:timeout, method}`.
  - A malformed `DevToolsActivePort` at launch: `{:error, :devtools_file_malformed}` → `{:error, {:devtools_file_malformed, excerpt}}`, carrying the file's contents excerpt like its sibling `{:debug_url_not_found, _}`.
  - Base64 validation failures now carry the offending data: `CDPEx.Page.response_body/3` returns `{:error, {:invalid_response_body, excerpt}}` (was `:invalid_response_body`), `CDPEx.Page.pdf/2` returns `{:error, {:invalid_pdf_data, excerpt}}` (was `:invalid_pdf_data`), and `CDPEx.Page.screenshot/2` returns `{:error, {:invalid_screenshot_data, excerpt}}` (was `:invalid_screenshot_data`) when Chrome sends a body / PDF / screenshot that isn't decodable base64.
  - **Unchanged (still bare, intentional):** `:noproc`; the high-level "didn't happen in time" `:timeout` from `CDPEx.Page` `wait_for_*` and `CDPEx.Pool.checkout/2`; and the control-flow outcomes `:unknown_page` / `:already_authenticated` — self-describing states with no payload to carry.

### Changed
- `CDPEx.Page.navigate/3` and `wait_for_navigation/2` raise `ArgumentError` on an unknown `:wait_until` value instead of silently treating it as `:network_almost_idle`.

### Fixed
- `CDPEx.Page.wait_for_navigation/2` now waits via the same lifecycle machinery as `navigate/3` (subscribe-before-wait, scoped to the page's session and the `Page.lifecycleEvent` method) rather than a generic event matcher — so it can no longer be falsely resolved by another event method whose params happen to carry a matching `"name"`.

## [0.2.2] - 2026-06-02

### Added
- Documented `:launch_timeout` as a ceiling (not a fixed wait) on `CDPEx.launch/1` and `CDPEx.with_page/3`, plus a "Running in containers" README section (timeout tuning, the fresh-profile cold-start cost, `/dev/shm` sizing, `--remote-allow-origins`).

### Changed
- Chrome readiness is now **polled**: `CDPEx.Chrome` checks the `DevToolsActivePort` file throughout the wait (not only at the deadline), so launch returns as soon as Chrome is reachable and `:launch_timeout` acts as a ceiling rather than a fixed cost — robust to Chrome builds that don't print the `DevTools listening on ws://…` stderr line.
- A launch that never exposes the DevTools endpoint now returns `{:error, {:debug_url_not_found, stderr_excerpt}}` (was the bare atom `:debug_url_not_found`), carrying Chrome's captured stderr so the failure is self-diagnosing. **Migration:** code matching the bare `:debug_url_not_found` atom (e.g. a retry classifier) must match `{:debug_url_not_found, _}` instead, or that error silently stops matching.
- `CDPEx.with_page/3`, given launch options, now contains a throwaway-browser crash: it returns `{:error, reason}` instead of letting the browser's linked exit propagate to and kill the caller. It briefly traps exits in the calling process for the duration of the call (see the `with_page/3` docs for the foreign-EXIT caveat and escape hatch).

### Fixed
- `CDPEx.Connection` no longer ignores an owning-process exit that arrives during the WebSocket upgrade — it aborts the connect at once instead of lingering until the upgrade timeout.
- `CDPEx.Connection` now stops when a WebSocket **pong** write fails (mirroring a failed command write), rather than continuing on a dead socket until the next command notices.
- `CDPEx.Page.navigate/3` prefers a just-arrived connection `:DOWN` over a best-effort readiness timeout when the two tie at the deadline, so a connection death surfaces as an error rather than a stale `{:ok, page}`.
- `CDPEx.Browser` no longer leaks Chrome if the browser connection drops in the window between connecting and its first subscribe — the init-time exit is caught and Chrome is reaped.
- `CDPEx.Chrome` launch-failure cleanup waits for the OS process to exit before removing the temp profile (matching `stop/1`), closing a `kill`/`rm` race.
- `CDPEx.Connection.call/5` and `await_event/4` return the documented timeout tuple instead of crashing the caller if the outer `GenServer.call` deadline fires first under scheduler starvation.
- `CDPEx.Connection` accumulates WebSocket upgrade headers across response chunks instead of replacing them (defensive; dormant for single-response `101` upgrades).

## [0.2.1] - 2026-06-02

### Changed
- `CDPEx.Browser` sets `shutdown: 10_000` in `child_spec/1` so a supervisor gives `terminate/2` enough time to reap Chrome.

### Fixed
- `CDPEx.Protocol.parse_ws_url/1` parses IPv6 hosts and raises a clear `ArgumentError` on a malformed URL (previously a `MatchError`).
- `CDPEx.Connection` no longer crashes when `call/5` / `await_event/4` is given a negative timeout (it fires immediately).
- `CDPEx.Connection` teardown fails in-flight callers with `{:error, {:ws_closed, _}}` instead of `{:error, :noproc}` on `close/1`.
- `CDPEx.Page.navigate/3` subscribes to lifecycle events before issuing the navigate, so a fast readiness event (e.g. `load` on a cached/local page) can no longer be dropped — a register-after-navigate race.

## [0.2.0] - 2026-06-02

### Added
- Opt-in `sessionId` multiplexing: `CDPEx.new_page(browser, transport: :session)` drives many pages over the one browser WebSocket (default `:dedicated` = one socket per page). `CDPEx.Connection.call/5` and `await_event/4` gain a `:session_id` option.
- `CDPEx.Page.wait_for_navigation/2` — await a navigation lifecycle milestone without issuing a navigation (e.g. after a click that navigates).
- `CDPEx.Page.wait_for_function/3` — poll a JavaScript expression until it is truthy.
- `CDPEx.Page.text/3`, `attribute/4`, `visible?/3` — element text / attribute / visibility helpers.
- `CDPEx.Page.cookies/2`, `set_cookies/3`, `clear_cookies/2` — cookie get / set / clear (lazily enables the `Network` domain).
- `CDPEx.Page.set_extra_headers/3`, `set_user_agent/3` — extra HTTP headers and User-Agent override.
- `CDPEx.Page.set_viewport/4` — viewport / device-metrics emulation.
- `CDPEx.Page.pdf/2` — render the page to PDF (`Page.printToPDF`); returns bytes or writes to `:path`.
- `CDPEx.Page.call_function/4` — call a JS function with JSON-serialized arguments.

### Changed
- A clean browser-connection close (its socket dropping, e.g. Chrome exiting) now stops `CDPEx.Browser` with a `:shutdown` reason rather than a crash reason — no spurious error report on expected teardown. Abnormal connection failures still surface loudly.

### Fixed
- `CDPEx.Connection.call/5` and `await_event/4` no longer crash the connection when given an `:infinity` timeout (which is valid per the `timeout()` spec).
- `CDPEx.Connection` now stops when its owning process exits, closing the socket even if the owner skipped its own teardown (e.g. a `:brutal_kill`).

## [0.1.0] - 2026-06-01

### Added
- Initial OTP-native Chrome DevTools Protocol client.
- `CDPEx.launch/1` and `CDPEx.stop/1` — supervised headless Chrome lifecycle.
- `CDPEx.new_page/2`, `CDPEx.close_page/2`, `CDPEx.with_page/3`.
- `CDPEx.Page`: `navigate/3`, `wait_for_selector/3`, `evaluate/3`, `click/3`,
  `html/2`, `screenshot/2`.

[Unreleased]: https://github.com/patrols/cdp_ex/compare/v0.15.0...HEAD
[0.15.0]: https://github.com/patrols/cdp_ex/compare/v0.14.0...v0.15.0
[0.14.0]: https://github.com/patrols/cdp_ex/compare/v0.13.0...v0.14.0
[0.13.0]: https://github.com/patrols/cdp_ex/compare/v0.12.0...v0.13.0
[0.12.0]: https://github.com/patrols/cdp_ex/compare/v0.11.0...v0.12.0
[0.11.0]: https://github.com/patrols/cdp_ex/compare/v0.10.0...v0.11.0
[0.10.0]: https://github.com/patrols/cdp_ex/compare/v0.9.0...v0.10.0
[0.9.0]: https://github.com/patrols/cdp_ex/compare/v0.8.0...v0.9.0
[0.8.0]: https://github.com/patrols/cdp_ex/compare/v0.7.0...v0.8.0
[0.7.0]: https://github.com/patrols/cdp_ex/compare/v0.6.0...v0.7.0
[0.6.0]: https://github.com/patrols/cdp_ex/compare/v0.5.0...v0.6.0
[0.5.0]: https://github.com/patrols/cdp_ex/compare/v0.4.0...v0.5.0
[0.4.0]: https://github.com/patrols/cdp_ex/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/patrols/cdp_ex/compare/v0.2.2...v0.3.0
[0.2.2]: https://github.com/patrols/cdp_ex/compare/v0.2.1...v0.2.2
[0.2.1]: https://github.com/patrols/cdp_ex/compare/v0.2.0...v0.2.1
[0.2.0]: https://github.com/patrols/cdp_ex/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/patrols/cdp_ex/releases/tag/v0.1.0
