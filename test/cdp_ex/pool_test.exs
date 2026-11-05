defmodule CDPEx.PoolTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias CDPEx.Pool

  # A stand-in for CDPEx.Browser: a trivial GenServer (so Pool's Browser.stop/1 —
  # a GenServer.stop — works) injected via the :start_fun option, letting us drive
  # the whole pool without launching Chrome.
  defmodule FakeBrowser do
    @moduledoc false
    use GenServer

    def start_link(_opts \\ []), do: GenServer.start_link(__MODULE__, :ok)
    @impl true
    def init(:ok), do: {:ok, :ok}
  end

  setup do
    # The pool is start_linked to the test process; trap exits so a pool stop in
    # teardown can't take the test down.
    Process.flag(:trap_exit, true)
    :ok
  end

  test "checkout lazily launches up to size, then reuses warm browsers" do
    pool = start_pool(size: 2)

    {:ok, b1} = Pool.checkout(pool)
    {:ok, b2} = Pool.checkout(pool)
    assert b1 != b2
    assert :sys.get_state(pool).count == 2

    :ok = Pool.checkin(pool, b1)
    # Reuses the freed browser instead of launching a third.
    assert {:ok, ^b1} = Pool.checkout(pool)
    assert :sys.get_state(pool).count == 2
  end

  test "checkout blocks when the pool is exhausted and is served on checkin" do
    pool = start_pool(size: 1)
    {:ok, b1} = Pool.checkout(pool)

    task = Task.async(fn -> Pool.checkout(pool, 1_000) end)
    refute Task.yield(task, 100), "checkout should block while the pool is exhausted"

    :ok = Pool.checkin(pool, b1)
    assert {:ok, ^b1} = Task.await(task)
  end

  test "checkout times out when no browser frees up in time" do
    pool = start_pool(size: 1)
    {:ok, _b1} = Pool.checkout(pool)
    assert {:error, :timeout} = Pool.checkout(pool, 100)
  end

  test "an invalid checkout timeout raises in the caller and leaves the pool alive" do
    pool = start_pool(size: 1)

    for bad <- [1.5, -5, 4_294_967_296, :soon, nil] do
      assert_raise ArgumentError, ~r/invalid :checkout_timeout/, fn -> Pool.checkout(pool, bad) end

      assert_raise ArgumentError, ~r/invalid :checkout_timeout/, fn ->
        Pool.with_browser(pool, fn _ -> :ran end, bad)
      end

      assert_raise ArgumentError, ~r/invalid :checkout_timeout/, fn ->
        Pool.with_page(pool, fn _ -> :ran end, checkout_timeout: bad)
      end
    end

    assert Process.alive?(pool)
    # Warm the browser first: launches are lazy, and a 0 ms timer races a launch.
    assert {:ok, browser} = Pool.checkout(pool, 1_000)
    :ok = Pool.checkin(pool, browser)
    assert {:ok, _browser} = Pool.checkout(pool, 0)
    assert {:error, :timeout} = Pool.checkout(pool, 0)
  end

  test "with_browser returns the fun's value and checks the browser back in" do
    pool = start_pool(size: 1)
    assert :hello = Pool.with_browser(pool, fn _b -> :hello end)
    assert {:ok, _b} = Pool.checkout(pool, 500)
  end

  test "with_browser checks the browser back in even when the fun raises" do
    pool = start_pool(size: 1)
    assert_raise RuntimeError, fn -> Pool.with_browser(pool, fn _b -> raise "boom" end) end
    assert {:ok, _b} = Pool.checkout(pool, 500)
  end

  test "with_browser checks the browser back in even when the fun exits" do
    pool = start_pool(size: 1)
    # `after` runs on an exit too, so the browser is still returned.
    catch_exit(Pool.with_browser(pool, fn _b -> exit(:boom) end))
    assert {:ok, _b} = Pool.checkout(pool, 500)
  end

  test "a checkout owner that crashes has its browser reclaimed" do
    pool = start_pool(size: 1)
    parent = self()

    {owner, _ref} =
      spawn_monitor(fn ->
        {:ok, b} = Pool.checkout(pool)
        send(parent, {:checked_out, b})
        Process.sleep(:infinity)
      end)

    assert_receive {:checked_out, b1}, 1_000
    # Pool exhausted (size 1; the owner holds b1). Kill the owner.
    Process.exit(owner, :kill)
    # The pool reclaims b1 via the owner monitor, so it can be checked out again.
    assert {:ok, ^b1} = Pool.checkout(pool, 1_000)
  end

  test "a checkin from a process that doesn't hold the browser is ignored" do
    pool = start_pool(size: 1)
    {:ok, b1} = Pool.checkout(pool)

    log =
      capture_log(fn ->
        Task.await(Task.async(fn -> Pool.checkin(pool, b1) end))
        # A call after the cast: the pool has handled the stray checkin by now.
        assert {:error, :timeout} = Pool.checkout(pool, 0)
      end)

    assert log =~ "checkin"
    assert %{busy: %{^b1 => {owner, _ref}}} = :sys.get_state(pool)
    assert owner == self()

    # The holder can still check it in.
    :ok = Pool.checkin(pool, b1)
    assert {:ok, ^b1} = Pool.checkout(pool, 0)
  end

  test "a crashed browser is dropped and replaced on the next checkout" do
    pool = start_pool(size: 1)
    {:ok, b1} = Pool.checkout(pool)
    :ok = Pool.checkin(pool, b1)

    Process.exit(b1, :kill)
    assert eventually(fn -> :sys.get_state(pool).count == 0 end)

    assert {:ok, b2} = Pool.checkout(pool, 1_000)
    assert b2 != b1
  end

  test "stopping the pool replies to blocked waiters instead of crashing them" do
    pool = start_pool(size: 1)
    {:ok, _b1} = Pool.checkout(pool)

    task = Task.async(fn -> Pool.checkout(pool, 5_000) end)
    refute Task.yield(task, 100), "the second checkout should be blocked"

    Pool.stop(pool)
    assert {:error, :noproc} = Task.await(task)
  end

  test "child_spec derives its id from :id or :name so multiple pools can be supervised" do
    assert Pool.child_spec([]).id == Pool
    assert Pool.child_spec(name: :fast).id == :fast
    assert Pool.child_spec(id: :custom, name: :fast).id == :custom
  end

  test "a launch failure surfaces to the checkout caller" do
    pool = start_pool(size: 1, start_fun: fn _ -> {:error, :launch_boom} end)
    assert {:error, :launch_boom} = Pool.checkout(pool, 1_000)
    # The failed launch freed its slot, so a retry attempts a fresh launch (not stuck).
    assert {:error, :launch_boom} = Pool.checkout(pool, 1_000)
    assert Process.alive?(pool)
  end

  test "a launch task crash surfaces its reason as an error and the pool survives" do
    pool = start_pool(size: 1, start_fun: fn _ -> raise "launch crash" end)

    # The launch task crash logs a (expected) SASL report — capture it so it isn't noise.
    {result, _log} = with_log(fn -> Pool.checkout(pool, 1_000) end)

    # The task's :DOWN reason (the raised exception) is propagated inside a tagged,
    # classified reason rather than as a bare crash term.
    assert {:error, {:launch_crashed, {%RuntimeError{message: "launch crash"}, _stacktrace}}} =
             result

    assert CDPEx.classify_error(elem(result, 1)) == :transient
    assert Process.alive?(pool)
  end

  test "a start_fun returning neither {:ok, _} nor {:error, _} surfaces as a launch failure" do
    pool = start_pool(size: 1, start_fun: fn _ -> :ignore end)

    assert {:error, {:launch_crashed, {:unexpected_launch_result, :ignore}} = reason} =
             Pool.checkout(pool, 1_000)

    assert CDPEx.classify_error(reason) == :transient
    assert Process.alive?(pool)
  end

  test "the pool stays responsive while a launch is in flight (#22)" do
    # A launch that parks until the test releases it (deterministic, no wall-clock). In the
    # old synchronous pool the GenServer was blocked inside start_fun, so it couldn't process
    # any other message — the second checkout below would hang rather than time out.
    test = self()

    parked_start = fn opts ->
      send(test, {:launching, self()})
      receive do: (:proceed -> :ok)
      FakeBrowser.start_link(opts)
    end

    pool = start_pool(size: 1, start_fun: parked_start)

    slow = Task.async(fn -> Pool.checkout(pool, 5_000) end)
    assert_receive {:launching, launcher}, 1_000

    # The launch is provably still parked (we haven't sent :proceed), yet a second checkout
    # is served its :timeout — the pool is responsive. A synchronous pool would be stuck.
    assert {:error, :timeout} = Pool.checkout(pool, 50)

    # Release the launch; the original caller is served.
    send(launcher, :proceed)
    assert {:ok, _b} = Task.await(slow, 2_000)
  end

  test "launches browsers concurrently for simultaneous waiters (#22)" do
    # Each launch announces itself then parks. If launches were serial, only one would be in
    # flight at a time; we assert all three are parked at once, proving concurrency.
    test = self()

    parked_start = fn opts ->
      send(test, {:launching, self()})
      receive do: (:proceed -> :ok)
      FakeBrowser.start_link(opts)
    end

    pool = start_pool(size: 3, start_fun: parked_start)

    # Holders keep their browsers checked out (a Task that exits right after checkout would
    # let the pool reclaim its browser on the owner's death and re-hand it to the next
    # waiter — so we'd see fewer than three distinct browsers).
    holders =
      for _ <- 1..3 do
        spawn(fn ->
          {:ok, b} = Pool.checkout(pool, 3_000)
          send(test, {:got, b})
          receive do: (:release -> :ok), after: (5_000 -> :ok)
        end)
      end

    launchers =
      for _ <- 1..3 do
        assert_receive {:launching, pid}, 1_000
        pid
      end

    assert length(Enum.uniq(launchers)) == 3, "expected three concurrent launches"

    Enum.each(launchers, &send(&1, :proceed))

    browsers =
      for _ <- 1..3 do
        assert_receive {:got, b}, 2_000
        b
      end

    assert length(Enum.uniq(browsers)) == 3
    assert :sys.get_state(pool).count == 3

    Enum.each(holders, &send(&1, :release))
  end

  test "the pool stops with an attributable reason if its launch supervisor dies (#22)" do
    pool = start_pool(size: 1)
    ref = Process.monitor(pool)
    task_sup = :sys.get_state(pool).task_sup

    # The pool's stop logs an (expected) termination report — capture it so it isn't noise.
    capture_log(fn ->
      Process.exit(task_sup, :kill)

      # Rather than limping on unable to launch, the pool stops so its own supervisor can
      # restart it with a fresh task_sup.
      assert_receive {:DOWN, ^ref, :process, ^pool, {:task_sup_down, :killed}}, 1_000
    end)
  end

  test "a launch that outlives its timed-out waiter becomes a warm spare (#22)" do
    test = self()

    parked_start = fn opts ->
      send(test, {:launching, self()})
      receive do: (:proceed -> :ok)
      FakeBrowser.start_link(opts)
    end

    pool = start_pool(size: 1, start_fun: parked_start)

    # The waiter triggers a launch then times out before it resolves.
    assert {:error, :timeout} = Pool.checkout(pool, 50)
    assert_receive {:launching, launcher}, 1_000

    # The launch completes with no waiter left — its browser is kept as a warm spare, not
    # leaked, and a later checkout reuses it (count stays 1, no second launch).
    send(launcher, :proceed)
    assert {:ok, _b} = Pool.checkout(pool, 1_000)
    assert :sys.get_state(pool).count == 1
  end

  test "a launch that fails after its waiter timed out is handled without crashing (#22)" do
    test = self()

    parked_fail = fn _opts ->
      send(test, {:launching, self()})
      receive do: (:proceed -> :ok)
      {:error, :late_boom}
    end

    pool = start_pool(size: 1, start_fun: parked_fail)

    assert {:error, :timeout} = Pool.checkout(pool, 50)
    assert_receive {:launching, launcher}, 1_000

    # The failure arrives with no waiter in the queue — the pool absorbs it (no crash) and
    # frees the slot (launching drains back to empty).
    send(launcher, :proceed)
    assert eventually(fn -> :sys.get_state(pool).launching == %{} end)
    assert Process.alive?(pool)
  end

  test "the pool passes itself as :owner so an adopted browser self-reaps against it (#22)" do
    test = self()

    capturing_start = fn opts ->
      send(test, {:launch_opts, opts})
      FakeBrowser.start_link(opts)
    end

    pool = start_pool(size: 1, start_fun: capturing_start)

    {:ok, _b} = Pool.checkout(pool, 1_000)
    assert_receive {:launch_opts, opts}
    assert opts[:owner] == pool
  end

  test "launch_opts that aren't a keyword list raise without echoing them" do
    error =
      assert_raise ArgumentError, fn ->
        Pool.start_link(launch_opts: %{proxy: "http://u:pool-lo-s3cret@host:1"})
      end

    assert error.message =~ "expected a keyword list, got type map"
    refute error.message =~ "pool-lo-s3cret"
  end

  test "pool options that aren't a keyword list raise without echoing them" do
    launch_opts = [proxy: "http://u:pool-opts-s3cret@host:1"]

    for {opts, got} <- [
          {%{launch_opts: launch_opts}, "type map"},
          {[{"launch_opts", launch_opts}], "a list with non-keyword entries"}
        ],
        fun <- [&Pool.start_link/1, &Pool.child_spec/1] do
      {error, stacktrace} =
        try do
          fun.(opts)
          flunk("expected an ArgumentError")
        rescue
          error in ArgumentError -> {error, __STACKTRACE__}
        end

      assert error.message == "invalid pool options (expected a keyword list, got #{got})"
      refute Exception.format(:error, error, stacktrace) =~ "pool-opts-s3cret"
    end
  end

  test "a :proxy in launch_opts stays out of the pool's state and crash report" do
    test = self()
    proxy = "http://pool-user:pool-s3cret@127.0.0.1:9"

    capturing_start = fn opts ->
      send(test, {:launch_opts, opts})
      FakeBrowser.start_link(opts)
    end

    pool = start_pool(size: 1, start_fun: capturing_start, launch_opts: [proxy: proxy])
    {:ok, _b} = Pool.checkout(pool, 1_000)
    assert_receive {:launch_opts, opts}
    assert opts[:proxy] == proxy

    for term <- [:sys.get_status(pool), :sys.get_state(pool)] do
      text = inspect(term, limit: :infinity, printable_limit: :infinity)
      refute text =~ "pool-s3cret"
      refute text =~ "pool-user"
    end

    log =
      capture_log(fn ->
        ref = Process.monitor(pool)
        catch_exit(GenServer.call(pool, :not_a_request))
        assert_receive {:DOWN, ^ref, :process, ^pool, _}, 2_000
      end)

    assert log =~ "CDPEx.Pool"
    refute log =~ "pool-s3cret"
    refute log =~ "pool-user"
  end

  test "a launch failure doesn't fail a waiter still covered by another in-flight launch (#22)" do
    test = self()

    controlled = fn opts ->
      send(test, {:launch, self()})

      receive do
        :proceed_ok -> FakeBrowser.start_link(opts)
        {:proceed_error, reason} -> {:error, reason}
      end
    end

    pool = start_pool(size: 2, start_fun: controlled)

    # w2 first (long timeout) — its launch is confirmed in flight before w1 exists, so w1's
    # short timeout can't race ahead of it. w1 then checks out (its launch fires too) and
    # times out, leaving one waiter (w2) but BOTH launches still in flight.
    w2 =
      spawn(fn ->
        send(test, {:w2, Pool.checkout(pool, 3_000)})
        receive do: (:stop -> :ok), after: (5_000 -> :ok)
      end)

    assert_receive {:launch, lb}, 1_000

    w1 =
      spawn(fn ->
        send(test, {:w1, Pool.checkout(pool, 100)})
        receive do: (:stop -> :ok), after: (5_000 -> :ok)
      end)

    assert_receive {:launch, la}, 1_000
    assert_receive {:w1, {:error, :timeout}}, 1_000

    # One launch fails; the other succeeds. w2 must be served by the survivor, not failed by
    # the casualty (pre-refinement it would have been failed to the head of the queue).
    send(la, {:proceed_error, :boom})
    send(lb, :proceed_ok)

    assert_receive {:w2, {:ok, _browser}}, 2_000
    send(w1, :stop)
    send(w2, :stop)
  end

  defp start_pool(opts) do
    {:ok, pool} =
      opts |> Keyword.put_new(:start_fun, &FakeBrowser.start_link/1) |> Pool.start_link()

    on_exit(fn -> stop_quietly(pool) end)
    pool
  end

  defp stop_quietly(pool) do
    if Process.alive?(pool), do: Pool.stop(pool)
  catch
    :exit, _ -> :ok
  end

  defp eventually(fun, retries \\ 100) do
    cond do
      fun.() ->
        true

      retries == 0 ->
        false

      true ->
        Process.sleep(10)
        eventually(fun, retries - 1)
    end
  end
end
