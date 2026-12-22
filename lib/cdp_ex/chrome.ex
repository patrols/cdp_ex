defmodule CDPEx.Chrome do
  @moduledoc """
  Launches, discovers, and stops the headless Chrome OS process.

  `launch/1` opens Chrome via a `Port` with `--remote-debugging-port=0`, reads
  the chosen DevTools WebSocket URL from Chrome's stderr (falling back to the
  `DevToolsActivePort` file), and returns a handle. `stop/1` kills the process
  and removes the temp profile.

  On Unix, Chrome runs under a small `/bin/sh` watchdog that kills it when the
  Port's stdin closes, so Chrome doesn't outlive the VM even when the VM exits
  without running `terminate/2` (`System.halt/1`, `kill -9`, the OOM killer).
  Chrome still has the Port's OS pid. Nothing in the dead VM removes the temp
  profile dir in that case; the next launch on the host sweeps it.

  On Linux the watchdog kills only while Chrome is still its parent. macOS has no
  `/proc` to check that, so there its `kill -9` also fires after a normal stop,
  when the pid it targets may already belong to another process. The window is
  small (`stop/1` kills Chrome before closing the Port, and macOS hands out pids
  in sequence), but it is not zero.

  The argument and discovery helpers (`build_args/2`, `default_args/2`,
  `resolve_binary/1`) are pure and unit-testable without launching anything.

  ## Launch options

    * `:headless` — run headless (default `true`); `false` drops `--headless`
    * `:chrome_binary` — path to the Chrome/Chromium executable
    * `:window_size` — `{width, height}` (default `{1280, 1024}`)
    * `:user_data_dir` — profile dir; a fresh temp dir is created (and removed on
      stop) when omitted. A caller-supplied dir is left in place.
    * `:extra_args` — extra flags appended to the defaults
    * `:args` — full flag list that **replaces** the defaults entirely
    * `:launch_timeout` — ms to wait for the DevTools endpoint (default
      `15_000`). A *ceiling*, not a fixed wait: readiness is polled and returns
      as soon as Chrome is reachable, so a generous value is free. Raise it for
      slow cold-start hosts (e.g. headless Chrome in a constrained container).

  An invalid value for any of these raises `ArgumentError` in the caller (except the
  options a full `:args` list replaces, which are never read).

  ## Default flags

  Defaults are deliberately neutral (stability + headless), not scraping-tuned.
  Anti-bot flags (spoofed user-agent, `--disable-web-security`,
  `--disable-blink-features=AutomationControlled`, …) are **not** included — add
  them via `:extra_args` if you need them.

  > #### Sandbox {: .warning}
  >
  > The defaults include `--no-sandbox` / `--disable-setuid-sandbox` so Chrome
  > starts in the common container/CI setup (running as root), where the sandbox
  > can't initialize. That is a security reduction when visiting untrusted pages —
  > to keep the sandbox, run as a non-root user and override the flag list via
  > `:args` (omitting the two sandbox flags).
  """

  import Bitwise, only: [band: 2]

  @launch_timeout 15_000

  # On Unix, Chrome is started through this /bin/sh script rather than directly, so
  # it can't outlive the VM. `terminate/2` reaps Chrome on every exit path inside a
  # running VM, but nothing runs when the VM itself goes away (`System.halt/1`, a
  # crashing script, `kill -9`, the OOM killer), and Chrome ignores its stdin, so the
  # Port closing doesn't stop it either. The script starts a background watchdog
  # that blocks reading the Port's stdin, then execs Chrome in its own place, so
  # Chrome keeps the Port's OS pid (`kill/1`, `await_exit/2` and the process label
  # are unchanged). The OS closes that pipe when the VM exits, however it exits;
  # the watchdog's read then returns and it kill -9s Chrome. On a normal stop it
  # fires after `stop/1` already killed Chrome, whose pid may have been reused by
  # then. So on Linux the watchdog kills only while its parent in /proc/self/stat is
  # still `$$` (Chrome); once Chrome is gone it has been reparented and exits.
  # Without /proc (macOS) it kills unconditionally.
  #
  # fd 3 carries stdin into the watchdog because POSIX shells give a background
  # job /dev/null as stdin. The watchdog drops stdout/stderr so it doesn't hold the
  # Port open after Chrome exits (the exit status only arrives once they close), and
  # Chrome gets fd 3 closed. Nothing may ever write to Chrome's Port: a newline
  # would end the watchdog's read. The shell's $0 is @watchdog_name, which prefixes
  # its own error if the exec fails, so exit_reason/2 can tell that apart from
  # Chrome (or a wrapper script) exiting 126/127 by itself.
  @watchdog ~S{exec 3<&0; (read -r _ <&3; if [ -r /proc/self/stat ]; then read -r _ _ _ p _ </proc/self/stat; [ "$p" = $$ ] || exit 0; fi; kill -9 $$) >/dev/null 2>&1 & b=$1; shift; exec "$b" "$@" 3<&-}
  @watchdog_name "cdp_ex-watchdog"

  # Fresh names to try when a temp profile dir already exists (see create_temp_profile_dir/2).
  @temp_dir_attempts 10

  # The file in a temp profile dir that names its creator (see owner_id/0).
  @owner_marker ".cdp_ex_owner"

  # How often to poll the DevToolsActivePort file while waiting for readiness, so
  # a fast-ready Chrome returns promptly and @launch_timeout acts as a ceiling.
  @devtools_poll_interval 150
  @stop_exit_timeout 3_000
  @default_window_size {1280, 1024}

  @type handle :: %{
          port: port(),
          os_pid: non_neg_integer() | nil,
          debug_url: String.t(),
          user_data_dir: String.t(),
          owns_data_dir: boolean()
        }

  @doc """
  Launches headless Chrome and returns `{:ok, handle}` once its DevTools
  endpoint is reachable, or `{:error, reason}`.

  The `Port` is owned by the calling process, which therefore receives the
  `{port, {:exit_status, _}}` message if Chrome dies.
  """
  @typedoc """
  Error reasons from `launch/1`. Precisely specced (not `term()`) so Dialyzer flags
  drift at the source.
  """
  @type launch_error ::
          {:chrome_not_found, String.t()}
          | {:debug_url_not_found, String.t()}
          | {:devtools_file_malformed, String.t()}
          | {:chrome_exited, integer(), String.t()}
          | {:launch_failed, {:user_data_dir | :spawn, term()}}

  @spec launch(keyword()) :: {:ok, handle()} | {:error, launch_error()}
  def launch(opts \\ []) do
    validate_opts!(opts)
    binary = resolve_binary(opts)

    if executable?(binary) do
      do_launch(binary, opts)
    else
      {:error, {:chrome_not_found, binary}}
    end
  end

  @doc false
  @spec validate_opts!(keyword()) :: :ok
  def validate_opts!(opts) do
    # A full :args override means build_args/2 never reads these, so they launched fine.
    ignored =
      if is_list(Keyword.get(opts, :args)), do: [:headless, :window_size, :extra_args], else: []

    # Keyword.get/3 reads only a key's first occurrence, so a shadowed duplicate never mattered.
    opts
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.each(fn {key, value} ->
      if key not in ignored and !valid_opt?(key, value) do
        raise ArgumentError, "invalid #{inspect(key)} #{inspect(value)} (expected #{expected(key)})"
      end
    end)
  end

  defp valid_opt?(:headless, value), do: is_boolean(value)
  defp valid_opt?(:chrome_binary, value), do: value in [nil, false] or string?(value)
  defp valid_opt?(:user_data_dir, value), do: is_nil(value) or string?(value)
  defp valid_opt?(:launch_timeout, value), do: is_integer(value) and value >= 0
  defp valid_opt?(:extra_args, value), do: strings?(value)
  defp valid_opt?(:args, value), do: is_nil(value) or strings?(value)

  defp valid_opt?(:window_size, {width, height}),
    do: is_integer(width) and width > 0 and is_integer(height) and height > 0

  defp valid_opt?(:window_size, _value), do: false
  defp valid_opt?(_key, _value), do: true

  defp strings?(value), do: is_list(value) and Enum.all?(value, &string?/1)

  # File, Path and Port.open/2 all take a charlist as readily as a binary.
  defp string?(value), do: is_binary(value) or (is_list(value) and :io_lib.char_list(value))

  defp expected(:headless), do: "a boolean"
  defp expected(key) when key in [:chrome_binary, :user_data_dir], do: "a string"
  defp expected(:launch_timeout), do: "a non-negative integer"
  defp expected(key) when key in [:extra_args, :args], do: "a list of strings"
  defp expected(:window_size), do: "{width, height} as positive integers"

  @doc false
  @spec default_launch_timeout() :: pos_integer()
  def default_launch_timeout, do: @launch_timeout

  defp do_launch(binary, opts) do
    with {:ok, user_data_dir, owns?} <- prepare_user_data_dir(opts),
         {:ok, port} <- open_port(binary, build_args(user_data_dir, opts), user_data_dir, owns?) do
      await_launch(port, user_data_dir, owns?, Keyword.get(opts, :launch_timeout, @launch_timeout))
    end
  end

  defp make_profile_dir(dir) do
    case File.mkdir_p(dir) do
      :ok -> :ok
      {:error, posix} -> {:error, {:launch_failed, {:user_data_dir, posix}}}
    end
  end

  # Port.open raises (e.g. :eacces, :emfile) rather than returning an error when the
  # spawn itself fails; nothing has started yet, so only the profile dir needs removing.
  # badarg and system_limit arrive as ArgumentError and SystemLimitError, which have no
  # `:original`. badarg is a caller bug that validate_opts!/1 normally stops first, so it
  # keeps raising as a safety net; a full port table is a runtime failure like a refused spawn.
  defp open_port(binary, args, user_data_dir, owns?) do
    {executable, argv} = spawn_command(binary, args)

    {:ok,
     Port.open({:spawn_executable, executable}, [
       :binary,
       :stderr_to_stdout,
       :exit_status,
       args: argv
     ])}
  rescue
    error ->
      if owns?, do: remove_dir(user_data_dir)

      case error do
        %SystemLimitError{} -> {:error, {:launch_failed, {:spawn, :system_limit}}}
        %ErlangError{original: reason} -> {:error, {:launch_failed, {:spawn, reason}}}
        _ -> reraise error, __STACKTRACE__
      end
  end

  @doc false
  # The executable and argv the Port spawns for `binary` + `args`: Chrome under the
  # @watchdog script on Unix, Chrome itself on Windows (no /bin/sh there). The binary
  # is expanded because sh's exec looks a slash-less name up on PATH, where
  # spawn_executable (and executable?/1) resolve it against the cwd.
  @spec spawn_command(String.t(), [String.t()]) :: {String.t(), [String.t()]}
  def spawn_command(binary, args) do
    case :os.type() do
      {:win32, _} -> {binary, args}
      _ -> {"/bin/sh", ["-c", @watchdog, @watchdog_name, Path.expand(binary) | args]}
    end
  end

  defp await_launch(port, user_data_dir, owns?, timeout) do
    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> pid
        _ -> nil
      end

    case await_debug_url(port, user_data_dir, "", deadline(timeout)) do
      {:ok, debug_url} ->
        {:ok,
         %{
           port: port,
           os_pid: os_pid,
           debug_url: debug_url,
           user_data_dir: user_data_dir,
           owns_data_dir: owns?
         }}

      {:error, reason} ->
        # Align with stop/1: kill -9 is async, so wait for the OS process to exit
        # before removing the temp profile (a still-alive Chrome can recreate files
        # between the rm and the reap), and use remove_dir/1's retry loop.
        kill(os_pid)
        close_port(port)
        await_exit(os_pid, deadline(@stop_exit_timeout))
        if owns?, do: remove_dir(user_data_dir)
        {:error, reason}
    end
  end

  @doc """
  Stops Chrome: kills the OS process, closes the port, and removes the temp
  profile dir (only when `cdp_ex` created it). Idempotent and crash-safe — it is
  the cleanup run from `CDPEx.Browser`'s `terminate/2` callback.
  """
  @spec stop(handle()) :: :ok
  def stop(%{os_pid: os_pid, port: port} = handle) do
    kill(os_pid)
    close_port(port)
    # `kill -9` is asynchronous: it returns before the OS has reaped Chrome, and
    # a still-alive Chrome (or a child) can recreate files in the profile dir
    # right after we delete it — which is exactly how the temp dir "reappeared"
    # and failed cleanup on Linux CI. Wait for the process to actually exit, then
    # remove the dir, retrying until it's gone (covers a child's final flush).
    await_exit(os_pid, deadline(@stop_exit_timeout))
    if Map.get(handle, :owns_data_dir, false), do: remove_dir(handle.user_data_dir)
    :ok
  end

  @doc """
  Resolves the Chrome binary path from (in order) the `:chrome_binary` option,
  the `CDP_EX_CHROME_BINARY` env var, the `CHROME_BINARY` env var, then an
  OS-specific default.
  """
  @spec resolve_binary(keyword()) :: String.t()
  def resolve_binary(opts) do
    opts[:chrome_binary] ||
      System.get_env("CDP_EX_CHROME_BINARY") ||
      System.get_env("CHROME_BINARY") ||
      default_binary()
  end

  @doc """
  Builds the full Chrome argument list for a profile dir.

  Returns `opts[:args]` verbatim when given (full override); otherwise the
  neutral defaults plus `opts[:extra_args]`.
  """
  @spec build_args(String.t(), keyword()) :: [String.t()]
  def build_args(user_data_dir, opts \\ []) do
    case Keyword.get(opts, :args) do
      nil -> default_args(user_data_dir, opts) ++ Keyword.get(opts, :extra_args, [])
      args when is_list(args) -> args
    end
  end

  @doc """
  The neutral default flag list (stability + headless), with `--user-data-dir`,
  `--window-size`, and the conditional `--headless` applied from `opts`.
  """
  @spec default_args(String.t(), keyword()) :: [String.t()]
  def default_args(user_data_dir, opts \\ []) do
    {width, height} = Keyword.get(opts, :window_size, @default_window_size)
    headless? = Keyword.get(opts, :headless, true)

    base = [
      "--no-sandbox",
      "--disable-gpu",
      "--disable-dev-shm-usage",
      "--disable-setuid-sandbox",
      "--no-first-run",
      "--no-default-browser-check",
      "--disable-extensions",
      "--disable-background-networking",
      "--disable-component-update",
      "--window-size=#{width},#{height}",
      "--user-data-dir=#{user_data_dir}",
      "--remote-debugging-port=0"
    ]

    headless_flag(headless?) ++ base ++ ["about:blank"]
  end

  defp headless_flag(true), do: ["--headless"]
  defp headless_flag(false), do: []

  # ── Chrome discovery ────────────────────────────────────────────────────────

  defp default_binary do
    case :os.type() do
      {:unix, :darwin} ->
        "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"

      {:win32, _} ->
        "C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe"

      {:unix, _} ->
        first_existing_linux() || "/usr/bin/google-chrome"
    end
  end

  defp first_existing_linux do
    Enum.find(
      [
        "/usr/bin/google-chrome",
        "/usr/bin/google-chrome-stable",
        "/usr/bin/chromium",
        "/usr/bin/chromium-browser",
        "/snap/bin/chromium"
      ],
      &File.exists?/1
    )
  end

  # A bare File.exists? would let a directory or a non-executable file through to
  # Port.open, which raises instead of returning {:error, {:chrome_not_found, _}}.
  # Require a regular file, and on unix the executable bit.
  defp executable?(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular} = stat} -> regular_executable?(stat)
      _ -> false
    end
  end

  defp regular_executable?(stat) do
    case :os.type() do
      # Windows has no unix exec bit; a regular file is enough.
      {:win32, _} -> true
      # Any of user/group/other execute bits (0o111) set.
      _ -> band(stat.mode, 0o111) != 0
    end
  end

  defp prepare_user_data_dir(opts) do
    case {Keyword.get(opts, :user_data_dir), System.tmp_dir()} do
      {nil, nil} ->
        {:error, {:launch_failed, {:user_data_dir, :no_tmp_dir}}}

      {nil, tmp} ->
        owner = owner_id()

        with {:ok, dir, true} <- create_temp_profile_dir(tmp, &temp_profile_name/0, owner) do
          :ok = sweep_stale_profile_dirs(tmp, owner: owner, uid: dir_uid(dir))
          {:ok, dir, true}
        end

      {dir, _tmp} ->
        with :ok <- make_profile_dir(dir), do: {:ok, dir, false}
    end
  end

  @doc false
  # Creates a fresh profile dir under `tmp` and returns `{:ok, dir, true}`.
  #
  # `System.unique_integer/1` is unique only within one VM, and every VM starts
  # from the same small numbers, so the OS pid goes into the name too: two VMs on
  # one host, or a VM restarted after a crash, must not share a profile. The dir
  # is created with `File.mkdir/1`, not `mkdir_p`, so an existing dir (left by a
  # crashed VM whose OS pid was recycled) is never reused: Chrome would refuse
  # it with a `SingletonLock` error while its old owner still runs, and our
  # `stop/1` would delete a dir that isn't ours. `next_name` is injectable for tests.
  @spec create_temp_profile_dir(String.t(), (-> String.t()), String.t() | nil) ::
          {:ok, String.t(), true} | {:error, {:launch_failed, {:user_data_dir, term()}}}
  def create_temp_profile_dir(tmp, next_name \\ &temp_profile_name/0, owner \\ owner_id()),
    do: create_temp_profile_dir(tmp, next_name, owner, @temp_dir_attempts)

  defp create_temp_profile_dir(_tmp, _next_name, _owner, 0),
    do: {:error, {:launch_failed, {:user_data_dir, :eexist}}}

  defp create_temp_profile_dir(tmp, next_name, owner, attempts) do
    dir = Path.join(tmp, next_name.())

    case File.mkdir(dir) do
      :ok ->
        # Best-effort: a dir without the marker is never swept, which is safe.
        _ = if owner, do: File.write(Path.join(dir, @owner_marker), owner)
        {:ok, dir, true}

      {:error, :eexist} ->
        create_temp_profile_dir(tmp, next_name, owner, attempts - 1)

      {:error, posix} ->
        {:error, {:launch_failed, {:user_data_dir, posix}}}
    end
  end

  # Elixir has no getuid/0: the uid of the dir this VM just created stands in for ours.
  defp dir_uid(dir) do
    case File.lstat(dir) do
      {:ok, %File.Stat{uid: uid}} -> uid
      {:error, _} -> nil
    end
  end

  defp temp_profile_name, do: "cdp_ex-#{System.pid()}-#{System.unique_integer([:positive])}"

  @doc false
  # Who created a temp profile dir, as far as `kill -0` can see: host name and pid
  # namespace. VMs sharing a temp dir across containers or hosts can't judge each
  # other's pids, so the sweep only trusts a marker equal to its own. Without /proc
  # (macOS) the namespace is "none". `nil` if the host name can't be read: then no
  # marker is written and nothing is swept, rather than failing the launch.
  @spec owner_id() :: String.t() | nil
  def owner_id do
    {:ok, host} = :inet.gethostname()

    pidns =
      case File.read_link("/proc/self/ns/pid") do
        {:ok, ns} -> ns
        {:error, _} -> "none"
      end

    "#{host}\n#{pidns}\n"
  rescue
    _ -> nil
  end

  @doc false
  # Removes the temp profile dirs under `tmp` left by VMs that died without running
  # `terminate/2` (`kill -9`, the OOM killer): the watchdog kills their Chrome, but
  # nothing removes the dir. A dir is removed only if its name is exactly
  # `cdp_ex-<os_pid>-<n>` (see temp_profile_name/0), it is a real dir (not a
  # symlink), `kill -0` says no process `<os_pid>` exists, and its owner marker
  # (see owner_id/0) says it was made on this host in this pid namespace, where that
  # `kill -0` means something. A live pid, this VM's own, a missing or foreign marker,
  # or any doubt (`kill` missing, `EPERM`, Windows) keeps the dir. If the OS has reused
  # a dead VM's pid, its dir is kept too: safe, but incomplete. The dir and a small
  # regular-file marker must belong to `:uid` (this VM's user), so another user's
  # entries in a shared /tmp are never read or removed, and a FIFO or device marker
  # can't block the read. Without `:uid` nothing is swept. `:pid_gone?` is for tests.
  #
  # The free checks (name, lstat, marker) run first, so `kill -0` forks only for a
  # dir the sweep would remove; dirs it keeps cost no process spawn on each launch.
  #
  # Best-effort: always returns `:ok`, so a dir that can't be listed or removed
  # never fails the launch.
  @spec sweep_stale_profile_dirs(String.t(), keyword()) :: :ok
  def sweep_stale_profile_dirs(tmp, opts \\ []) do
    _ =
      with false <- match?({:win32, _}, :os.type()),
           owner when is_binary(owner) <- Keyword.get_lazy(opts, :owner, &owner_id/0),
           uid when is_integer(uid) <- Keyword.get(opts, :uid),
           {:ok, names} <- File.ls(tmp) do
        pid_gone? = Keyword.get(opts, :pid_gone?, &os_pid_gone?/1)
        own = System.pid()

        names
        |> Enum.flat_map(&stale_candidate(&1, own))
        |> Enum.filter(fn {_pid, name} -> owned_dir?(Path.join(tmp, name), owner, uid) end)
        |> Enum.group_by(fn {pid, _name} -> pid end, fn {_pid, name} -> name end)
        |> Enum.each(fn {pid, pid_names} -> remove_if_gone(tmp, pid, pid_names, pid_gone?) end)
      end

    :ok
  rescue
    _ -> :ok
  end

  defp stale_candidate(name, own) do
    case Regex.run(~r/\Acdp_ex-([1-9][0-9]*)-[1-9][0-9]*\z/, name) do
      [_, ^own] -> []
      [_, pid] -> [{pid, name}]
      nil -> []
    end
  end

  defp owned_dir?(dir, owner, uid) do
    marker = Path.join(dir, @owner_marker)

    with {:ok, %File.Stat{type: :directory, uid: ^uid}} <- File.lstat(dir),
         {:ok, %File.Stat{type: :regular, uid: ^uid, size: size}} when size <= 1024 <-
           File.lstat(marker),
         {:ok, ^owner} <- File.read(marker) do
      true
    else
      _ -> false
    end
  end

  # File.rm_rf/1 removes a symlink swapped in since owned_dir?/3, not its target.
  defp remove_if_gone(tmp, pid, names, pid_gone?) do
    if pid_gone?.(pid), do: Enum.each(names, &File.rm_rf(Path.join(tmp, &1))), else: :ok
  end

  # ── DevTools URL discovery ──────────────────────────────────────────────────

  # Chrome prints `DevTools listening on ws://127.0.0.1:<port>/devtools/browser/<uuid>`
  # to stderr, but on some builds/configs (notably new-headless, or under load)
  # that line is slow or never printed. So while waiting we also poll the
  # DevToolsActivePort file every @devtools_poll_interval and return the instant
  # it's readable — making @launch_timeout a ceiling rather than a fixed wait, and
  # readiness detection robust to Chrome variants that don't print the stderr line.
  defp await_debug_url(port, dir, buffer, deadline) do
    remaining = remaining_ms(deadline)

    if remaining <= 0 do
      read_devtools_file(dir, buffer)
    else
      receive do
        {^port, {:data, data}} ->
          buffer = buffer <> data

          case Regex.run(~r{(ws://[^\s]+/devtools/browser/[0-9a-fA-F-]+)}, buffer) do
            [_, url] -> {:ok, url}
            nil -> await_debug_url(port, dir, buffer, deadline)
          end

        {^port, {:exit_status, status}} ->
          {:error, exit_reason(status, buffer)}
      after
        # A bounded tick (never past the deadline): try the file, else keep
        # waiting and accumulating stderr. Only the `remaining <= 0` branch above
        # surfaces an error, so a not-yet-written file here just polls again.
        min(@devtools_poll_interval, remaining) ->
          case read_devtools_file(dir, buffer) do
            {:ok, url} -> {:ok, url}
            {:error, _} -> await_debug_url(port, dir, buffer, deadline)
          end
      end
    end
  end

  @doc false
  # A failed exec under the @watchdog script is the only output that starts with
  # @watchdog_name; report it as the spawn failure it is, the shape Port.open's
  # exception gives a direct spawn. Exit codes vary by shell (macOS's bash exits 126
  # for a missing file), so the posix comes from the message where it can.
  @spec exit_reason(integer(), String.t()) :: launch_error()
  def exit_reason(status, buffer) do
    cond do
      not String.starts_with?(buffer, @watchdog_name <> ":") ->
        {:chrome_exited, status, String.slice(buffer, 0, 500)}

      status == 127 or buffer =~ ~r/not found|No such file/ ->
        {:launch_failed, {:spawn, :enoent}}

      true ->
        {:launch_failed, {:spawn, :eacces}}
    end
  end

  # DevToolsActivePort: line 1 is the port, line 2 is the /devtools/browser/<uuid> path.
  # On a missing file, carry the captured stderr excerpt so a launch that never
  # exposed the endpoint is self-diagnosing instead of a context-free atom.
  defp read_devtools_file(dir, buffer) do
    case File.read(Path.join(dir, "DevToolsActivePort")) do
      {:ok, contents} -> parse_devtools_contents(contents)
      {:error, _} -> {:error, {:debug_url_not_found, String.slice(buffer, 0, 500)}}
    end
  end

  # Carry the malformed contents excerpt (mirroring debug_url_not_found's stderr
  # excerpt) so a bad DevToolsActivePort is self-diagnosing, not a context-free atom.
  defp parse_devtools_contents(contents) do
    with [port_str, browser_path | _] <- String.split(String.trim(contents), "\n"),
         {port_num, _} <- Integer.parse(port_str) do
      {:ok, "ws://127.0.0.1:#{port_num}#{browser_path}"}
    else
      _ -> {:error, {:devtools_file_malformed, String.slice(contents, 0, 500)}}
    end
  end

  # ── process control ─────────────────────────────────────────────────────────

  defp kill(nil), do: :ok

  defp kill(os_pid) do
    {cmd, args} =
      case :os.type() do
        {:win32, _} -> {"taskkill", ["/F", "/T", "/PID", to_string(os_pid)]}
        _ -> {"kill", ["-9", to_string(os_pid)]}
      end

    _ = System.cmd(cmd, args, stderr_to_stdout: true)
    :ok
  rescue
    _ -> :ok
  end

  defp close_port(port) do
    Port.close(port)
    :ok
  rescue
    _ -> :ok
  end

  defp await_exit(nil, _deadline), do: :ok

  defp await_exit(os_pid, deadline) do
    if os_alive?(os_pid) and remaining_ms(deadline) > 0 do
      Process.sleep(20)
      await_exit(os_pid, deadline)
    else
      :ok
    end
  end

  # `kill -0` signals nothing but returns success only if the process exists.
  # On Windows there's no equivalent here, so skip the wait (taskkill /F /T is
  # synchronous enough).
  defp os_alive?(os_pid) do
    case :os.type() do
      {:win32, _} ->
        false

      _ ->
        case System.cmd("kill", ["-0", to_string(os_pid)], stderr_to_stdout: true) do
          {_, 0} -> true
          _ -> false
        end
    end
  rescue
    _ -> false
  end

  # True only when `kill -0` fails with "No such process" (ESRCH). Unlike
  # os_alive?/1, any other outcome counts as alive: EPERM means the process exists
  # under another user, and a missing `kill` proves nothing. The locale is pinned
  # so the message can be matched.
  defp os_pid_gone?(os_pid) do
    case System.cmd("kill", ["-0", os_pid], stderr_to_stdout: true, env: [{"LC_ALL", "C"}]) do
      {_, 0} -> false
      {output, _} -> output =~ "No such process"
    end
  rescue
    _ -> false
  end

  # Remove the profile dir, retrying until it's actually gone (a child process
  # can recreate a file between the rm and the check). Best-effort: gives up
  # quietly after a few attempts — it's a temp dir the OS will reclaim anyway.
  defp remove_dir(dir), do: remove_dir(dir, 5)
  defp remove_dir(_dir, 0), do: :ok

  defp remove_dir(dir, attempts) do
    _ = File.rm_rf(dir)

    if File.dir?(dir) do
      Process.sleep(50)
      remove_dir(dir, attempts - 1)
    else
      :ok
    end
  end

  defp deadline(timeout), do: System.monotonic_time(:millisecond) + timeout
  defp remaining_ms(deadline), do: deadline - System.monotonic_time(:millisecond)
end
