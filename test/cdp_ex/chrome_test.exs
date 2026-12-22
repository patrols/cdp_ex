defmodule CDPEx.ChromeTest do
  # async: false — these touch process env vars and (in the integration case)
  # launch a real OS process.
  use ExUnit.Case, async: false

  alias CDPEx.Chrome

  @root? System.cmd("id", ["-u"]) == {"0\n", 0}
  @linux? match?({:unix, :linux}, :os.type())

  # argv is the watchdog command for /bin/true; the second run swaps in `sleep 30`.
  @subreaper_harness ~S"""
  import ctypes, os, signal, subprocess, sys
  signal.alarm(20)
  assert ctypes.CDLL(None, use_errno=True).prctl(36, 1, 0, 0, 0) == 0

  def watchdog_exit():
      _, status = os.wait()
      return os.WEXITSTATUS(status) if os.WIFEXITED(status) else -os.WTERMSIG(status)

  p = subprocess.Popen(sys.argv[1:], stdin=subprocess.PIPE)
  p.wait()
  p.stdin.close()
  print("exited-alone watchdog=%d" % watchdog_exit())

  p = subprocess.Popen(sys.argv[1:-1] + ["/bin/sleep", "30"], stdin=subprocess.PIPE)
  p.stdin.close()
  try:
      rc = p.wait(timeout=5)
  except subprocess.TimeoutExpired:
      p.kill()
      rc = "alive"
  print("killed target=%s watchdog=%d" % (rc, watchdog_exit()))
  """

  describe "resolve_binary/1" do
    setup do
      # Snapshot and clear the env vars so each test controls them explicitly.
      saved = {System.get_env("CDP_EX_CHROME_BINARY"), System.get_env("CHROME_BINARY")}
      System.delete_env("CDP_EX_CHROME_BINARY")
      System.delete_env("CHROME_BINARY")

      on_exit(fn ->
        {a, b} = saved

        if a,
          do: System.put_env("CDP_EX_CHROME_BINARY", a),
          else: System.delete_env("CDP_EX_CHROME_BINARY")

        if b, do: System.put_env("CHROME_BINARY", b), else: System.delete_env("CHROME_BINARY")
      end)
    end

    test "the :chrome_binary option wins over everything" do
      System.put_env("CDP_EX_CHROME_BINARY", "/from/env")
      assert Chrome.resolve_binary(chrome_binary: "/explicit/chrome") == "/explicit/chrome"
    end

    test "CDP_EX_CHROME_BINARY wins over CHROME_BINARY" do
      System.put_env("CDP_EX_CHROME_BINARY", "/cdp/ex/chrome")
      System.put_env("CHROME_BINARY", "/generic/chrome")
      assert Chrome.resolve_binary([]) == "/cdp/ex/chrome"
    end

    test "falls back to CHROME_BINARY" do
      System.put_env("CHROME_BINARY", "/generic/chrome")
      assert Chrome.resolve_binary([]) == "/generic/chrome"
    end

    test "falls back to an OS default when nothing is set" do
      # We don't assert the exact path (OS-dependent) — just that it's a non-empty
      # absolute path, not nil.
      path = Chrome.resolve_binary([])
      assert is_binary(path) and path != ""
    end
  end

  describe "default_args/2" do
    test "includes --headless by default" do
      assert "--headless" in Chrome.default_args("/tmp/p")
    end

    test "omits --headless when headless: false" do
      refute "--headless" in Chrome.default_args("/tmp/p", headless: false)
    end

    test "wires the profile dir and remote debugging port" do
      args = Chrome.default_args("/tmp/profile")
      assert "--user-data-dir=/tmp/profile" in args
      assert "--remote-debugging-port=0" in args
    end

    test "applies a custom window size" do
      assert "--window-size=800,600" in Chrome.default_args("/tmp/p", window_size: {800, 600})
    end

    test "ends with the about:blank initial target" do
      assert List.last(Chrome.default_args("/tmp/p")) == "about:blank"
    end

    test "ships no anti-bot defaults" do
      args = Chrome.default_args("/tmp/p")
      refute Enum.any?(args, &String.contains?(&1, "AutomationControlled"))
      refute "--disable-web-security" in args
      refute Enum.any?(args, &String.starts_with?(&1, "--user-agent"))
    end
  end

  describe "spawn_command/2" do
    @tag skip: match?({:win32, _}, :os.type()) && "no /bin/sh watchdog on Windows"
    test "runs Chrome under the /bin/sh watchdog, with its args passed through" do
      assert {"/bin/sh",
              ["-c", script, "cdp_ex-watchdog", "/opt/chrome", "--headless", "about:blank"]} =
               Chrome.spawn_command("/opt/chrome", ["--headless", "about:blank"])

      assert script =~ ~s(exec "$b" "$@")
    end

    @tag skip: match?({:win32, _}, :os.type()) && "no /bin/sh watchdog on Windows"
    test "expands a relative binary against the cwd, as a direct spawn would" do
      assert {"/bin/sh", ["-c", _script, "cdp_ex-watchdog", binary]} =
               Chrome.spawn_command("chrome", [])

      assert binary == Path.join(File.cwd!(), "chrome")
    end

    @tag skip: match?({:win32, _}, :os.type()) && "no /bin/sh watchdog on Windows"
    test "the child keeps the Port's OS pid and dies when the Port closes" do
      {sh, argv} = Chrome.spawn_command("/bin/sleep", ["300"])
      port = Port.open({:spawn_executable, sh}, [:binary, :exit_status, args: argv])
      {:os_pid, os_pid} = Port.info(port, :os_pid)
      on_exit(fn -> System.cmd("kill", ["-9", to_string(os_pid)], stderr_to_stdout: true) end)

      assert eventually(fn -> ps_comm(os_pid) =~ "sleep" end)

      # Closing the Port closes the child's stdin, as the VM exiting does; no kill here.
      Port.close(port)
      assert eventually(fn -> not os_alive?(os_pid) end)
    end

    # python3 makes itself a child subreaper, so the orphaned watchdog's exit status
    # is visible: 0 when it skips the kill, 1 when `kill -9 $$` hits the reaped pid.
    @tag skip: (not @linux? or is_nil(System.find_executable("python3"))) && "Linux + python3"
    test "on Linux the watchdog kills only while Chrome is still its parent" do
      {sh, argv} = Chrome.spawn_command("/bin/true", [])
      {out, 0} = System.cmd("python3", ["-c", @subreaper_harness, sh | argv])
      assert out == "exited-alone watchdog=0\nkilled target=-9 watchdog=0\n"
    end
  end

  describe "exit_reason/2" do
    @describetag skip: match?({:win32, _}, :os.type()) && "no /bin/sh watchdog on Windows"
    @describetag :tmp_dir

    test "a binary the shell can't find is a spawn failure" do
      assert {:launch_failed, {:spawn, :enoent}} = run_watchdog("/no/such/chrome")
    end

    test "a binary whose interpreter is missing is a spawn failure", %{tmp_dir: tmp} do
      stub = write_stub!(tmp, "bad-shebang", "#!/no/such/interp\n")
      assert {:launch_failed, {:spawn, :enoent}} = run_watchdog(stub)
      assert Chrome.launch(chrome_binary: stub) == {:error, {:launch_failed, {:spawn, :enoent}}}
    end

    test "a wrapper script exiting 127 by itself keeps its exit and stderr", %{tmp_dir: tmp} do
      stub = write_stub!(tmp, "chromium", "#!/bin/sh\nno-such-cmd --headless\n")

      assert {:chrome_exited, 127, excerpt} = run_watchdog(stub)
      assert excerpt =~ "no-such-cmd"

      assert {:error, {:chrome_exited, 127, excerpt}} = Chrome.launch(chrome_binary: stub)
      assert excerpt =~ "no-such-cmd"
    end

    test "the shell's own permission error is :eacces" do
      assert Chrome.exit_reason(126, "cdp_ex-watchdog: 1: exec: /x: Permission denied\n") ==
               {:launch_failed, {:spawn, :eacces}}
    end

    test "a wrapper script exiting 126 by itself keeps its exit and stderr", %{tmp_dir: tmp} do
      stub = write_stub!(tmp, "chrome", "#!/bin/sh\necho 'cannot run chrome' >&2\nexit 126\n")
      assert {:chrome_exited, 126, "cannot run chrome\n"} = run_watchdog(stub)
    end
  end

  describe "build_args/2" do
    test "appends :extra_args to the defaults" do
      args = Chrome.build_args("/tmp/p", extra_args: ["--proxy-server=http://x:1"])
      assert "--proxy-server=http://x:1" in args
      assert "--headless" in args
    end

    test ":args fully replaces the defaults" do
      args = Chrome.build_args("/tmp/p", args: ["--only", "--these"])
      assert args == ["--only", "--these"]
      refute "--headless" in args
    end
  end

  describe "create_temp_profile_dir/2" do
    @describetag :tmp_dir

    test "names the dir after this OS process and creates it", %{tmp_dir: tmp} do
      assert {:ok, dir, true} = Chrome.create_temp_profile_dir(tmp)
      assert Path.basename(dir) =~ ~r/^cdp_ex-#{System.pid()}-\d+$/
      assert File.dir?(dir)
    end

    test "marks the dir with its owner, so only a matching sweep removes it", %{tmp_dir: tmp} do
      assert {:ok, dir, true} = Chrome.create_temp_profile_dir(tmp)
      assert File.read!(Path.join(dir, ".cdp_ex_owner")) == Chrome.owner_id()
    end

    test "returns a different dir on each call", %{tmp_dir: tmp} do
      assert {:ok, a, true} = Chrome.create_temp_profile_dir(tmp)
      assert {:ok, b, true} = Chrome.create_temp_profile_dir(tmp)
      refute a == b
    end

    test "never reuses a dir that already exists", %{tmp_dir: tmp} do
      taken = Path.join(tmp, "taken")
      File.mkdir!(taken)
      File.write!(Path.join(taken, "SingletonLock"), "")

      {:ok, names} = Agent.start_link(fn -> ["taken", "free"] end)
      next = fn -> Agent.get_and_update(names, fn [n | rest] -> {n, rest} end) end

      assert Chrome.create_temp_profile_dir(tmp, next) == {:ok, Path.join(tmp, "free"), true}
      assert File.exists?(Path.join(taken, "SingletonLock"))
    end

    test "gives up with :eexist when every name is taken", %{tmp_dir: tmp} do
      File.mkdir!(Path.join(tmp, "taken"))

      assert Chrome.create_temp_profile_dir(tmp, fn -> "taken" end) ==
               {:error, {:launch_failed, {:user_data_dir, :eexist}}}
    end

    test "reports other mkdir failures as {:user_data_dir, posix}", %{tmp_dir: tmp} do
      file = Path.join(tmp, "a_file")
      File.write!(file, "")

      assert Chrome.create_temp_profile_dir(file, fn -> "p" end) ==
               {:error, {:launch_failed, {:user_data_dir, :enotdir}}}
    end
  end

  describe "sweep_stale_profile_dirs/1" do
    @describetag :tmp_dir

    test "removes the profile dirs of a dead OS pid", %{tmp_dir: tmp} do
      dead = dead_os_pid()
      dirs = for n <- [1, 42], do: owned_dir!(tmp, "cdp_ex-#{dead}-#{n}", Chrome.owner_id())
      File.write!(Path.join(hd(dirs), "SingletonLock"), "")

      assert sweep(tmp) == :ok
      refute Enum.any?(dirs, &File.exists?/1)
    end

    test "keeps a dead pid's dir made on another host or in another pid namespace", %{
      tmp_dir: tmp
    } do
      dead = dead_os_pid()
      foreign = owned_dir!(tmp, "cdp_ex-#{dead}-1", "other-host\npid:[1]\n")
      unmarked = mkdir!(tmp, "cdp_ex-#{dead}-2")

      assert sweep(tmp) == :ok
      assert File.dir?(foreign)
      assert File.dir?(unmarked)
    end

    test "trusts only the marker that matches the owner it is given", %{tmp_dir: tmp} do
      dead = dead_os_pid()
      dir = owned_dir!(tmp, "cdp_ex-#{dead}-1", "host-b\npid:[7]\n")

      assert sweep(tmp, owner: "host-a\npid:[7]\n") == :ok
      assert File.dir?(dir)
      assert sweep(tmp, owner: "host-b\npid:[7]\n") == :ok
      refute File.exists?(dir)
    end

    test "probes a pid only for a dir it would remove", %{tmp_dir: tmp} do
      test_pid = self()

      probe = fn pid ->
        send(test_pid, {:probed, pid})
        true
      end

      owner = "host-a\npid:[7]\n"

      owned_dir!(tmp, "cdp_ex-101-1", "other-host\npid:[1]\n")
      mkdir!(tmp, "cdp_ex-102-1")
      File.write!(Path.join(tmp, "cdp_ex-103-1"), "")
      File.ln_s!(owned_dir!(tmp, "target", owner), Path.join(tmp, "cdp_ex-104-1"))

      assert sweep(tmp, owner: owner, pid_gone?: probe) == :ok
      refute_received {:probed, _}

      owned = owned_dir!(tmp, "cdp_ex-105-1", owner)
      assert sweep(tmp, owner: owner, pid_gone?: probe) == :ok
      assert_received {:probed, "105"}
      refute_received {:probed, _}
      refute File.exists?(owned)
    end

    test "sweeps nothing when the owner is unknown", %{tmp_dir: tmp} do
      dir = owned_dir!(tmp, "cdp_ex-#{dead_os_pid()}-1", Chrome.owner_id())

      assert sweep(tmp, owner: nil) == :ok
      assert File.dir?(dir)
    end

    test "sweeps nothing without a uid to check ownership against", %{tmp_dir: tmp} do
      dir = owned_dir!(tmp, "cdp_ex-#{dead_os_pid()}-1", Chrome.owner_id())

      assert Chrome.sweep_stale_profile_dirs(tmp) == :ok
      assert File.dir?(dir)
    end

    test "keeps a dead pid's dir owned by another user", %{tmp_dir: tmp} do
      dir = owned_dir!(tmp, "cdp_ex-#{dead_os_pid()}-1", Chrome.owner_id())

      assert sweep(tmp, uid: own_uid() + 1) == :ok
      assert File.dir?(dir)
    end

    # pid 1 always exists, and a non-root `kill -0 1` fails with EPERM, not ESRCH.
    @tag skip: @root? && "root may signal pid 1"
    test "keeps the dir of a pid that exists under another user", %{tmp_dir: tmp} do
      dir = owned_dir!(tmp, "cdp_ex-1-1", Chrome.owner_id())

      assert sweep(tmp) == :ok
      assert File.dir?(dir)
    end

    test "skips a FIFO or symlinked marker without reading it", %{tmp_dir: tmp} do
      fifo_dir = mkdir!(tmp, "cdp_ex-101-1")
      {_, 0} = System.cmd("mkfifo", [Path.join(fifo_dir, ".cdp_ex_owner")])
      link_dir = mkdir!(tmp, "cdp_ex-102-1")
      File.ln_s!("/dev/zero", Path.join(link_dir, ".cdp_ex_owner"))
      gone = fn _pid -> true end

      task = Task.async(fn -> sweep(tmp, pid_gone?: gone) end)
      assert Task.yield(task, 2_000) == {:ok, :ok}
      assert File.dir?(fifo_dir) and File.dir?(link_dir)
    end

    test "keeps the profile dirs of this VM", %{tmp_dir: tmp} do
      dir = owned_dir!(tmp, "cdp_ex-#{System.pid()}-1", Chrome.owner_id())

      assert sweep(tmp) == :ok
      assert File.dir?(dir)
    end

    test "keeps the profile dirs of another live OS process", %{tmp_dir: tmp} do
      port = Port.open({:spawn_executable, "/bin/sleep"}, [:exit_status, args: ["30"]])
      {:os_pid, live} = Port.info(port, :os_pid)
      on_exit(fn -> System.cmd("kill", ["-9", to_string(live)]) end)
      dir = owned_dir!(tmp, "cdp_ex-#{live}-1", Chrome.owner_id())

      assert sweep(tmp) == :ok
      assert File.dir?(dir)
    end

    test "keeps anything not named exactly cdp_ex-<pid>-<n>", %{tmp_dir: tmp} do
      dead = dead_os_pid()

      names = [
        "cdp_ex-#{dead}",
        "cdp_ex-#{dead}-",
        "cdp_ex-#{dead}-1-x",
        "cdp_ex-#{dead}-01",
        "cdp_ex-0#{dead}-1",
        "cdp_ex-abc-1",
        "xcdp_ex-#{dead}-1",
        "cdp_ex-#{dead}-1.bak",
        "other"
      ]

      dirs = Enum.map(names, &owned_dir!(tmp, &1, Chrome.owner_id()))

      assert sweep(tmp) == :ok
      assert Enum.all?(dirs, &File.dir?/1)
    end

    test "keeps a regular file or a symlink with a matching name", %{tmp_dir: tmp} do
      dead = dead_os_pid()
      file = Path.join(tmp, "cdp_ex-#{dead}-1")
      File.write!(file, "")
      target = owned_dir!(tmp, "target", Chrome.owner_id())
      File.write!(Path.join(target, "keep"), "")
      link = Path.join(tmp, "cdp_ex-#{dead}-2")
      File.ln_s!(target, link)

      assert sweep(tmp) == :ok
      assert File.regular?(file)
      assert {:ok, %File.Stat{type: :symlink}} = File.lstat(link)
      assert File.exists?(Path.join(target, "keep"))
    end

    test "returns :ok when the temp dir can't be listed", %{tmp_dir: tmp} do
      assert sweep(Path.join(tmp, "missing")) == :ok
    end
  end

  describe "launch/1" do
    test "returns chrome_not_found for a missing binary" do
      assert {:error, {:chrome_not_found, "/no/such/chrome"}} =
               Chrome.launch(chrome_binary: "/no/such/chrome")
    end

    test "returns chrome_not_found for a directory" do
      dir = System.tmp_dir!()
      assert {:error, {:chrome_not_found, ^dir}} = Chrome.launch(chrome_binary: dir)
    end

    @tag :tmp_dir
    test "returns chrome_not_found for a non-executable file", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "not-chrome")
      File.write!(path, "#!/bin/sh\n")
      File.chmod!(path, 0o644)

      assert {:error, {:chrome_not_found, ^path}} = Chrome.launch(chrome_binary: path)
    end

    @tag :tmp_dir
    test "times out to {:debug_url_not_found, stderr} when the endpoint never appears", %{
      tmp_dir: tmp_dir
    } do
      # A stand-in binary that prints to stderr and stays alive without ever
      # exposing a DevTools endpoint (no ws:// line, no DevToolsActivePort file).
      stub =
        write_stub!(tmp_dir, "stub-no-endpoint", """
        #!/bin/sh
        # exec, so the shell flushes the buffered stderr line to the pipe before
        # sleeping (a plain `sleep` would hold it unflushed past the timeout).
        echo 'stub-chrome: no devtools endpoint here' 1>&2
        exec sleep 30
        """)

      # A generous timeout: this path always waits it out (no endpoint ever
      # appears), and the captured stderr must arrive before the deadline even
      # under concurrent test load — a tight window races the port data delivery.
      assert {:error, {:debug_url_not_found, excerpt}} =
               Chrome.launch(chrome_binary: stub, launch_timeout: 2_000)

      # The captured stderr is threaded into the error, so the failure is
      # self-diagnosing rather than a context-free atom.
      assert excerpt =~ "no devtools endpoint"
    end

    @tag :tmp_dir
    test "returns as soon as DevToolsActivePort is readable, without the stderr line", %{
      tmp_dir: tmp_dir
    } do
      # Writes a valid DevToolsActivePort into its --user-data-dir but never prints
      # the "DevTools listening on ws://" line — the case that used to block for the
      # full timeout. The poll must pick the file up and return promptly.
      stub =
        write_stub!(tmp_dir, "stub-writes-port", """
        #!/bin/sh
        dir=""
        for arg in "$@"; do
          case "$arg" in
            --user-data-dir=*) dir="${arg#--user-data-dir=}" ;;
          esac
        done
        {
          echo '9222'
          echo '/devtools/browser/stub-uuid'
        } > "$dir/DevToolsActivePort"
        echo 'stub-chrome: started without a listening line' 1>&2
        sleep 30
        """)

      {elapsed_us, result} =
        :timer.tc(fn -> Chrome.launch(chrome_binary: stub, launch_timeout: 5_000) end)

      assert {:ok, handle} = result
      assert handle.debug_url == "ws://127.0.0.1:9222/devtools/browser/stub-uuid"
      # Returned on a poll tick, far under the 5s ceiling — not by waiting it out.
      assert elapsed_us < 2_000_000

      :ok = Chrome.stop(handle)
      refute File.dir?(handle.user_data_dir)
    end

    @tag :tmp_dir
    test "returns {:devtools_file_malformed, excerpt} for an unparseable DevToolsActivePort", %{
      tmp_dir: tmp_dir
    } do
      # Writes a DevToolsActivePort that exists but doesn't parse (no port/path
      # lines) — the terminal reason carries the contents excerpt, not a bare atom.
      stub =
        write_stub!(tmp_dir, "stub-malformed-port", """
        #!/bin/sh
        dir=""
        for arg in "$@"; do
          case "$arg" in
            --user-data-dir=*) dir="${arg#--user-data-dir=}" ;;
          esac
        done
        echo 'not-a-valid-devtools-port-file' > "$dir/DevToolsActivePort"
        echo 'stub-chrome: wrote a malformed port file' 1>&2
        sleep 30
        """)

      assert {:error, {:devtools_file_malformed, excerpt}} =
               Chrome.launch(chrome_binary: stub, launch_timeout: 2_000)

      assert excerpt =~ "not-a-valid-devtools-port-file"
    end

    @tag :integration
    test "launches real Chrome, exposes a browser ws URL, and cleans up on stop" do
      assert {:ok, handle} = Chrome.launch([])
      assert handle.debug_url =~ ~r{^ws://[^/]+/devtools/browser/}
      assert is_integer(handle.os_pid)
      assert File.dir?(handle.user_data_dir)

      :ok = Chrome.stop(handle)

      # Temp profile dir we created is gone after stop.
      refute File.dir?(handle.user_data_dir)
    end
  end

  # Write an executable stand-in "chrome" script into a tmp dir for launch/1 tests
  # that exercise the readiness path without a real browser.
  defp write_stub!(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, body)
    File.chmod!(path, 0o755)
    path
  end

  defp owned_dir!(tmp, name, owner) do
    dir = mkdir!(tmp, name)
    File.write!(Path.join(dir, ".cdp_ex_owner"), owner)
    dir
  end

  defp mkdir!(tmp, name) do
    dir = Path.join(tmp, name)
    File.mkdir!(dir)
    dir
  end

  defp sweep(tmp, opts \\ []),
    do: Chrome.sweep_stale_profile_dirs(tmp, Keyword.put_new(opts, :uid, own_uid()))

  defp own_uid do
    {uid, 0} = System.cmd("id", ["-u"])
    uid |> String.trim() |> String.to_integer()
  end

  # Runs `binary` under the watchdog with no args and returns exit_reason/2 of its exit.
  defp run_watchdog(binary) do
    {sh, argv} = Chrome.spawn_command(binary, [])

    port =
      Port.open({:spawn_executable, sh}, [:binary, :stderr_to_stdout, :exit_status, args: argv])

    collect_exit(port, "")
  end

  defp collect_exit(port, buffer) do
    receive do
      {^port, {:data, data}} -> collect_exit(port, buffer <> data)
      {^port, {:exit_status, status}} -> Chrome.exit_reason(status, buffer)
    after
      5_000 -> flunk("no exit status from the watchdog")
    end
  end

  defp ps_comm(os_pid) do
    {out, _} = System.cmd("ps", ["-o", "comm=", "-p", to_string(os_pid)], stderr_to_stdout: true)
    out
  end

  defp os_alive?(os_pid),
    do: match?({_, 0}, System.cmd("kill", ["-0", to_string(os_pid)], stderr_to_stdout: true))

  defp eventually(fun, retries \\ 100) do
    cond do
      fun.() ->
        true

      retries == 0 ->
        false

      true ->
        Process.sleep(50)
        eventually(fun, retries - 1)
    end
  end

  # The OS pid of a process that has run and exited (and been reaped), so `kill -0`
  # reports it gone until the OS reuses the pid.
  defp dead_os_pid do
    port = Port.open({:spawn_executable, System.find_executable("true")}, [:exit_status])
    {:os_pid, os_pid} = Port.info(port, :os_pid)
    assert_receive {^port, {:exit_status, 0}}, 5_000
    refute match?({_, 0}, System.cmd("kill", ["-0", to_string(os_pid)], stderr_to_stdout: true))
    os_pid
  end
end
