defmodule CDPEx.ConnectionTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias CDPEx.Connection
  alias CDPEx.FakeCDP

  setup do
    # The test process owns linked connections (via start_link), so it must trap
    # exits — exactly as a supervisor would. Without this, a test that drops a
    # socket sends its {:shutdown, {:ws_closed, _}} exit down the link and kills
    # whatever async sibling test is running, producing flaky, misattributed
    # failures.
    Process.flag(:trap_exit, true)

    {:ok, server} = FakeCDP.start()
    {:ok, conn} = Connection.start_link(server.url)
    assert_receive {:fake_cdp_connected, fake}, 2_000

    on_exit(fn ->
      # The conn is linked to the test process; ExUnit exits that process with
      # :shutdown, which can be racing this teardown. Tolerate an already-dying
      # process rather than letting the stop exit propagate as a test failure.
      try do
        if Process.alive?(conn), do: Connection.close(conn)
      catch
        :exit, _ -> :ok
      end
    end)

    %{conn: conn, fake: fake}
  end

  test "matches a reply to its caller", %{conn: conn, fake: fake} do
    task = Task.async(fn -> Connection.call(conn, "Page.enable", %{}) end)
    assert_receive {:fake_cdp_recv, ^fake, %{"id" => id, "method" => "Page.enable"}}, 2_000
    FakeCDP.send_text(fake, ~s({"id":#{id},"result":{"ok":true}}))
    assert {:ok, %{"ok" => true}} = Task.await(task)
  end

  test "call/5 with an :infinity timeout doesn't crash the connection", %{conn: conn, fake: fake} do
    ref = Process.monitor(conn)
    task = Task.async(fn -> Connection.call(conn, "Slow.op", %{}, :infinity) end)
    assert_receive {:fake_cdp_recv, ^fake, %{"id" => id, "method" => "Slow.op"}}, 2_000
    # Arming the timer is where Process.send_after(:infinity) would have raised.
    refute_received {:DOWN, ^ref, :process, ^conn, _}
    FakeCDP.send_text(fake, ~s({"id":#{id},"result":{"ok":true}}))
    assert {:ok, %{"ok" => true}} = Task.await(task)
  end

  test "await_event/4 with an :infinity timeout doesn't crash the connection", %{conn: conn} do
    ref = Process.monitor(conn)
    spawn(fn -> Connection.await_event(conn, fn _ -> false end, :infinity) end)
    Process.sleep(50)
    refute_received {:DOWN, ^ref, :process, ^conn, _}
    assert Process.alive?(conn)
  end

  test "stops when a linked owner exits (so terminate/2 closes the socket)" do
    # Connection traps exits; an owner's death must stop it rather than leave an
    # orphaned open socket. Driven directly — the handler doesn't read state.
    assert {:stop, :boom, %Connection{}} =
             Connection.handle_info({:EXIT, self(), :boom}, %Connection{})
  end

  test "an owner exit with :normal stops the connection quietly" do
    assert {:stop, :normal, %Connection{}} =
             Connection.handle_info({:EXIT, self(), :normal}, %Connection{})
  end

  test "call/5 with a negative (elapsed) timeout fires immediately, not a crash", %{conn: conn} do
    ref = Process.monitor(conn)
    # Process.send_after rejects negatives; arm_timeout clamps to an immediate 0.
    assert {:error, {:timeout, "Late.op"}} = Connection.call(conn, "Late.op", %{}, -1)
    refute_received {:DOWN, ^ref, :process, ^conn, _}
  end

  test "close/1 fails an in-flight caller with {:ws_closed, _}, not :noproc", %{
    conn: conn,
    fake: fake
  } do
    # terminate/2 drains pending callers with the precise {:ws_closed, _} shape
    # rather than letting them fall back to :noproc from the dying process.
    task = Task.async(fn -> Connection.call(conn, "Hang.forever", %{}) end)
    assert_receive {:fake_cdp_recv, ^fake, %{"method" => "Hang.forever"}}, 2_000
    Connection.close(conn)
    assert {:error, {:ws_closed, _}} = Task.await(task)
  end

  test "demultiplexes concurrent callers, even when replies arrive out of order", %{
    conn: conn,
    fake: fake
  } do
    a = Task.async(fn -> Connection.call(conn, "A", %{}) end)
    b = Task.async(fn -> Connection.call(conn, "B", %{}) end)
    c = Task.async(fn -> Connection.call(conn, "C", %{}) end)

    ids =
      for _ <- 1..3, into: %{} do
        assert_receive {:fake_cdp_recv, ^fake, %{"id" => id, "method" => m}}, 2_000
        {m, id}
      end

    # Reply in a deliberately scrambled order.
    FakeCDP.send_text(fake, ~s({"id":#{ids["C"]},"result":{"who":"C"}}))
    FakeCDP.send_text(fake, ~s({"id":#{ids["A"]},"result":{"who":"A"}}))
    FakeCDP.send_text(fake, ~s({"id":#{ids["B"]},"result":{"who":"B"}}))

    assert {:ok, %{"who" => "A"}} = Task.await(a)
    assert {:ok, %{"who" => "B"}} = Task.await(b)
    assert {:ok, %{"who" => "C"}} = Task.await(c)
  end

  test "wraps a CDP error reply with the originating method", %{conn: conn, fake: fake} do
    task = Task.async(fn -> Connection.call(conn, "Bad.method", %{}) end)
    assert_receive {:fake_cdp_recv, ^fake, %{"id" => id}}, 2_000
    FakeCDP.send_text(fake, ~s({"id":#{id},"error":{"code":-32601,"message":"not found"}}))

    assert {:error, {:cdp_error, "Bad.method", %{"code" => -32_601, "message" => "not found"}}} =
             Task.await(task)
  end

  test "times out a call that never gets a reply", %{conn: conn, fake: fake} do
    task = Task.async(fn -> Connection.call(conn, "Slow", %{}, 100) end)
    assert_receive {:fake_cdp_recv, ^fake, %{"method" => "Slow"}}, 2_000
    assert {:error, {:timeout, "Slow"}} = Task.await(task)
  end

  test "routes an event to a subscriber", %{conn: conn, fake: fake} do
    :ok = Connection.subscribe(conn, "Page.lifecycleEvent")
    FakeCDP.send_text(fake, ~s({"method":"Page.lifecycleEvent","params":{"name":"load"}}))

    assert_receive {:cdp_event, ^conn, "Page.lifecycleEvent", %{"name" => "load"}, nil}, 2_000
  end

  describe "tls_opts/1" do
    test "verifies the peer via the OS trust store by default" do
      opts = Connection.tls_opts([])
      assert opts[:verify] == :verify_peer
      assert is_list(opts[:cacerts]) and opts[:cacerts] != []
    end

    test "insecure: true disables verification" do
      assert Connection.tls_opts(insecure: true)[:verify] == :verify_none
    end

    test "cacertfile overrides the CA source" do
      opts = Connection.tls_opts(cacertfile: "/tmp/ca.pem")
      assert opts[:cacertfile] == "/tmp/ca.pem"
      assert opts[:verify] == :verify_peer
    end

    test "cacerts pins explicit DER-encoded CA certs" do
      opts = Connection.tls_opts(cacerts: [<<1, 2, 3>>])
      assert opts[:cacerts] == [<<1, 2, 3>>]
      assert opts[:verify] == :verify_peer
      refute Keyword.has_key?(opts, :cacertfile)
    end
  end

  test "subscribe/3 honours an explicit timeout and still registers (#49)", %{
    conn: conn,
    fake: fake
  } do
    # Callers fold the registration into an overall deadline by passing remaining(deadline).
    :ok = Connection.subscribe(conn, "Page.lifecycleEvent", 2_000)
    FakeCDP.send_text(fake, ~s({"method":"Page.lifecycleEvent","params":{"name":"load"}}))

    assert_receive {:cdp_event, ^conn, "Page.lifecycleEvent", %{"name" => "load"}, nil}, 2_000
  end

  test ":all subscribers receive every event", %{conn: conn, fake: fake} do
    :ok = Connection.subscribe(conn, :all)
    FakeCDP.send_text(fake, ~s({"method":"Network.requestWillBeSent","params":{"x":1}}))

    assert_receive {:cdp_event, ^conn, "Network.requestWillBeSent", %{"x" => 1}, nil}, 2_000
  end

  test "demultiplexes two sessions' replies on one connection", %{conn: conn, fake: fake} do
    a = Task.async(fn -> Connection.call(conn, "Page.enable", %{}, 2_000, session_id: "A") end)
    b = Task.async(fn -> Connection.call(conn, "Page.enable", %{}, 2_000, session_id: "B") end)

    ids =
      for _ <- 1..2, into: %{} do
        assert_receive {:fake_cdp_recv, ^fake, %{"id" => id, "sessionId" => sid}}, 2_000
        {sid, id}
      end

    # Reply scrambled, each tagged with its own session.
    FakeCDP.send_text(fake, ~s({"id":#{ids["B"]},"sessionId":"B","result":{"who":"B"}}))
    FakeCDP.send_text(fake, ~s({"id":#{ids["A"]},"sessionId":"A","result":{"who":"A"}}))

    assert {:ok, %{"who" => "A"}} = Task.await(a)
    assert {:ok, %{"who" => "B"}} = Task.await(b)
  end

  describe "a crashed target" do
    test "Inspector.targetCrashed fails that session's in-flight calls and waiters only", %{
      conn: conn,
      fake: fake
    } do
      gone =
        Task.async(fn ->
          Connection.call(conn, "Runtime.evaluate", %{}, 5_000, session_id: "S1")
        end)

      kept =
        Task.async(fn ->
          Connection.call(conn, "Runtime.evaluate", %{}, 5_000, session_id: "S2")
        end)

      ids =
        for _ <- 1..2, into: %{} do
          assert_receive {:fake_cdp_recv, ^fake, %{"id" => id, "sessionId" => sid}}, 2_000
          {sid, id}
        end

      registered = waiter_count(conn)

      waiter =
        Task.async(fn ->
          Connection.await_event(conn, fn _ -> false end, 5_000, session_id: "S1")
        end)

      await_waiter(conn, registered)
      FakeCDP.send_text(fake, ~s({"method":"Inspector.targetCrashed","sessionId":"S1","params":{}}))

      assert {:error, :target_crashed} = Task.await(gone, 1_000)
      assert {:error, :target_crashed} = Task.await(waiter, 1_000)

      FakeCDP.send_text(fake, ~s({"id":#{ids["S2"]},"sessionId":"S2","result":{"who":"S2"}}))
      assert {:ok, %{"who" => "S2"}} = Task.await(kept, 1_000)
    end

    test "Target.* and Fetch.* calls in flight at the crash still get Chrome's reply", %{
      conn: conn,
      fake: fake
    } do
      methods = ["Fetch.enable", "Target.getTargetInfo", "Page.navigate", "Runtime.evaluate"]

      tasks =
        for method <- methods, into: %{} do
          task = Task.async(fn -> Connection.call(conn, method, %{}, 5_000, session_id: "S1") end)
          assert_receive {:fake_cdp_recv, ^fake, %{"id" => id, "method" => ^method}}, 2_000
          {method, {task, id}}
        end

      FakeCDP.send_text(fake, ~s({"method":"Inspector.targetCrashed","sessionId":"S1","params":{}}))

      for method <- ["Page.navigate", "Runtime.evaluate"] do
        {task, _id} = tasks[method]
        assert {:error, :target_crashed} = Task.await(task, 1_000)
      end

      for method <- ["Fetch.enable", "Target.getTargetInfo"] do
        {task, id} = tasks[method]
        refute Task.yield(task, 0)
        FakeCDP.send_text(fake, ~s({"id":#{id},"sessionId":"S1","result":{"method":"#{method}"}}))
        assert {:ok, %{"method" => ^method}} = Task.await(task, 1_000)
      end
    end

    test "a later call fails at once, unsent, until a navigation goes through", %{
      conn: conn,
      fake: fake
    } do
      FakeCDP.send_text(fake, ~s({"method":"Inspector.targetCrashed","sessionId":"S1","params":{}}))
      await_crashed(conn, "S1")

      assert {:error, :target_crashed} =
               Connection.call(conn, "Runtime.evaluate", %{}, 5_000, session_id: "S1")

      refute_received {:fake_cdp_recv, ^fake, _}

      nav =
        Task.async(fn -> Connection.call(conn, "Page.navigate", %{}, 5_000, session_id: "S1") end)

      assert_receive {:fake_cdp_recv, ^fake, %{"id" => id, "method" => "Page.navigate"}}, 2_000
      FakeCDP.send_text(fake, ~s({"id":#{id},"sessionId":"S1","result":{}}))
      assert {:ok, _} = Task.await(nav, 1_000)

      call =
        Task.async(fn ->
          Connection.call(conn, "Runtime.evaluate", %{}, 5_000, session_id: "S1")
        end)

      assert_receive {:fake_cdp_recv, ^fake, %{"id" => id, "method" => "Runtime.evaluate"}}, 2_000
      FakeCDP.send_text(fake, ~s({"id":#{id},"sessionId":"S1","result":{}}))
      assert {:ok, _} = Task.await(call, 1_000)
    end

    test "a navigation Chrome rejects leaves the session crashed", %{conn: conn, fake: fake} do
      FakeCDP.send_text(fake, ~s({"method":"Inspector.targetCrashed","sessionId":"S1","params":{}}))
      await_crashed(conn, "S1")

      replies = [
        ~s("error":{"code":-32000,"message":"Cannot navigate to invalid URL"}),
        ~s("result":{"frameId":"F","errorText":"net::ERR_NAME_NOT_RESOLVED"})
      ]

      for reply <- replies do
        nav =
          Task.async(fn -> Connection.call(conn, "Page.navigate", %{}, 5_000, session_id: "S1") end)

        assert_receive {:fake_cdp_recv, ^fake, %{"id" => id, "method" => "Page.navigate"}}, 2_000
        FakeCDP.send_text(fake, ~s({"id":#{id},"sessionId":"S1",#{reply}}))
        assert {:ok, _} = Task.yield(nav, 1_000)

        assert {:error, :target_crashed} =
                 Connection.call(conn, "Runtime.evaluate", %{}, 5_000, session_id: "S1")
      end
    end

    test "Target.*, Fetch.* and Page.navigateToHistoryEntry are still sent", %{
      conn: conn,
      fake: fake
    } do
      FakeCDP.send_text(fake, ~s({"method":"Inspector.targetCrashed","sessionId":"S1","params":{}}))
      await_crashed(conn, "S1")

      for method <- ["Target.getTargetInfo", "Fetch.continueRequest", "Page.navigateToHistoryEntry"] do
        call = Task.async(fn -> Connection.call(conn, method, %{}, 5_000, session_id: "S1") end)
        assert_receive {:fake_cdp_recv, ^fake, %{"id" => id, "method" => ^method}}, 2_000
        FakeCDP.send_text(fake, ~s({"id":#{id},"sessionId":"S1","result":{}}))
        assert {:ok, _} = Task.await(call, 1_000)
      end

      refute Connection.crashed?(conn, "S1", 1_000)
    end

    test "a waiter registered while crashed is kept for the recovering navigation's event", %{
      conn: conn,
      fake: fake
    } do
      FakeCDP.send_text(fake, ~s({"method":"Inspector.targetCrashed","sessionId":"S1","params":{}}))
      await_crashed(conn, "S1")

      registered = waiter_count(conn)

      waiter =
        Task.async(fn ->
          Connection.await_event(conn, &(&1["name"] == "load"), 5_000, session_id: "S1")
        end)

      await_waiter(conn, registered)

      nav =
        Task.async(fn -> Connection.call(conn, "Page.navigate", %{}, 5_000, session_id: "S1") end)

      assert_receive {:fake_cdp_recv, ^fake, %{"id" => id, "method" => "Page.navigate"}}, 2_000
      FakeCDP.send_text(fake, ~s({"id":#{id},"sessionId":"S1","result":{"frameId":"F"}}))
      assert {:ok, _} = Task.await(nav, 1_000)

      FakeCDP.send_text(
        fake,
        ~s({"method":"Page.lifecycleEvent","sessionId":"S1","params":{"name":"load"}})
      )

      assert {:ok, %{"name" => "load"}} = Task.await(waiter, 1_000)
    end

    test "crashed?/3 is false for a connection that doesn't answer" do
      {:ok, server} = FakeCDP.start()
      {:ok, conn} = Connection.start_link(server.url)
      assert_receive {:fake_cdp_connected, _fake}, 2_000
      Process.exit(conn, :kill)
      assert_receive {:EXIT, ^conn, :killed}, 1_000

      refute Connection.crashed?(conn, nil, 1_000)
      refute Connection.crashed?(conn, "S1", 1_000)
    end

    test "Inspector.targetReloadedAfterCrash ends the crashed state", %{conn: conn, fake: fake} do
      FakeCDP.send_text(fake, ~s({"method":"Inspector.targetCrashed","sessionId":"S1","params":{}}))
      await_crashed(conn, "S1")

      FakeCDP.send_text(
        fake,
        ~s({"method":"Inspector.targetReloadedAfterCrash","sessionId":"S1","params":{}})
      )

      assert eventually(fn -> not Connection.crashed?(conn, "S1", 1_000) end)
    end

    test "a crash without a session id on a browser socket changes nothing", %{
      conn: conn,
      fake: fake
    } do
      task = Task.async(fn -> Connection.call(conn, "Target.getTargets", %{}, 5_000) end)
      assert_receive {:fake_cdp_recv, ^fake, %{"id" => id, "method" => "Target.getTargets"}}, 2_000
      FakeCDP.send_text(fake, ~s({"method":"Inspector.targetCrashed","params":{}}))
      FakeCDP.send_text(fake, ~s({"id":#{id},"result":{"targetInfos":[]}}))

      assert {:ok, %{"targetInfos" => []}} = Task.await(task, 1_000)
      refute Connection.crashed?(conn, nil, 1_000)
    end

    test "Page.reload also goes through", %{conn: conn, fake: fake} do
      FakeCDP.send_text(fake, ~s({"method":"Inspector.targetCrashed","sessionId":"S1","params":{}}))
      await_crashed(conn, "S1")

      reload =
        Task.async(fn -> Connection.call(conn, "Page.reload", %{}, 5_000, session_id: "S1") end)

      assert_receive {:fake_cdp_recv, ^fake, %{"id" => id, "method" => "Page.reload"}}, 2_000
      FakeCDP.send_text(fake, ~s({"id":#{id},"sessionId":"S1","result":{}}))
      assert {:ok, _} = Task.await(reload, 1_000)
      refute is_map_key(:sys.get_state(conn).crashed, "S1")
    end

    test "on a page's own connection the crash carries no session id" do
      {:ok, server} = FakeCDP.start()
      page_url = String.replace(server.url, "/devtools/browser/fake", "/devtools/page/T")
      {:ok, conn} = Connection.start_link(page_url)
      assert_receive {:fake_cdp_connected, fake}, 2_000
      on_exit(fn -> close_quietly(conn) end)

      task = Task.async(fn -> Connection.call(conn, "Runtime.evaluate", %{}, 5_000) end)
      assert_receive {:fake_cdp_recv, ^fake, %{"method" => "Runtime.evaluate"}}, 2_000
      FakeCDP.send_text(fake, ~s({"method":"Inspector.targetCrashed","params":{}}))
      assert {:error, :target_crashed} = Task.await(task, 1_000)
      assert {:error, :target_crashed} = Connection.call(conn, "DOM.getDocument", %{}, 5_000)
    end

    test "a session that detaches is forgotten as crashed", %{conn: conn, fake: fake} do
      FakeCDP.send_text(fake, ~s({"method":"Inspector.targetCrashed","sessionId":"S1","params":{}}))
      await_crashed(conn, "S1")

      FakeCDP.send_text(
        fake,
        ~s({"method":"Target.detachedFromTarget","params":{"sessionId":"S1","targetId":"T1"}})
      )

      assert eventually(fn -> :sys.get_state(conn).crashed == %{} end)
    end

    defp await_crashed(conn, sid),
      do: assert(eventually(fn -> is_map_key(:sys.get_state(conn).crashed, sid) end))
  end

  describe "a detached session (#121)" do
    test "Target.detachedFromTarget fails that session's in-flight calls and waiters only", %{
      conn: conn,
      fake: fake
    } do
      gone = Task.async(fn -> Connection.call(conn, "Slow.op", %{}, 5_000, session_id: "S1") end)
      kept = Task.async(fn -> Connection.call(conn, "Slow.op", %{}, 5_000, session_id: "S2") end)

      ids =
        for _ <- 1..2, into: %{} do
          assert_receive {:fake_cdp_recv, ^fake, %{"id" => id, "sessionId" => sid}}, 2_000
          {sid, id}
        end

      registered = waiter_count(conn)

      waiter =
        Task.async(fn ->
          Connection.await_event(conn, fn _ -> true end, 5_000, session_id: "S1")
        end)

      await_waiter(conn, registered)

      other =
        Task.async(fn ->
          Connection.await_event(conn, fn _ -> true end, 5_000, session_id: "S2")
        end)

      await_waiter(conn, registered + 1)

      wide =
        Task.async(fn -> Connection.await_event(conn, fn params -> params["n"] == 1 end, 5_000) end)

      await_waiter(conn, registered + 2)

      # Untagged: Chrome reports the detach on the browser session that attached it.
      FakeCDP.send_text(
        fake,
        ~s({"method":"Target.detachedFromTarget","params":{"sessionId":"S1","targetId":"T1"}})
      )

      assert {:error, {:session_closed, "S1"}} = Task.await(gone, 1_000)
      assert {:error, {:session_closed, "S1"}} = Task.await(waiter, 1_000)

      # Waiters on another session, or on none, outlive it.
      refute Task.yield(other, 100)
      refute Task.yield(wide, 0)

      FakeCDP.send_text(fake, ~s({"method":"Some.event","sessionId":"S2","params":{"n":1}}))
      assert {:ok, _} = Task.await(other, 1_000)
      assert {:ok, _} = Task.await(wide, 1_000)

      # A late reply for the failed call is dropped; the other session is untouched.
      FakeCDP.send_text(fake, ~s({"id":#{ids["S1"]},"sessionId":"S1","result":{}}))
      FakeCDP.send_text(fake, ~s({"id":#{ids["S2"]},"sessionId":"S2","result":{"who":"S2"}}))
      assert {:ok, %{"who" => "S2"}} = Task.await(kept, 1_000)
    end

    test "a call on it fails on Chrome's untagged session-not-found reply", %{
      conn: conn,
      fake: fake
    } do
      task =
        Task.async(fn ->
          Connection.call(conn, "Runtime.evaluate", %{}, 5_000, session_id: "S1")
        end)

      assert_receive {:fake_cdp_recv, ^fake, %{"id" => id, "sessionId" => "S1"}}, 2_000

      # Real Chrome's reply: from the browser root, so it carries no sessionId.
      FakeCDP.send_text(
        fake,
        ~s({"id":#{id},"error":{"code":-32001,"message":"Session with given id not found."}})
      )

      assert {:error, {:session_closed, "S1"}} = Task.await(task, 1_000)
    end

    test "a detach subscription scoped to a session receives that session's detach only", %{
      conn: conn,
      fake: fake
    } do
      :ok = Connection.subscribe(conn, "Target.detachedFromTarget", 5_000, session_id: "S1")

      for sid <- ["S2", "S1"] do
        FakeCDP.send_text(
          fake,
          ~s({"method":"Target.detachedFromTarget","params":{"sessionId":"#{sid}","targetId":"T"}})
        )
      end

      assert_receive {:cdp_event, ^conn, "Target.detachedFromTarget", %{"sessionId" => "S1"}, nil},
                     2_000

      refute_received {:cdp_event, ^conn, "Target.detachedFromTarget", %{"sessionId" => "S2"}, _}
    end

    test "an :all subscription scoped to a session also receives that session's detach only", %{
      conn: conn,
      fake: fake
    } do
      :ok = Connection.subscribe(conn, :all, 5_000, session_id: "S1")

      for sid <- ["S2", "S1"] do
        FakeCDP.send_text(
          fake,
          ~s({"method":"Target.detachedFromTarget","params":{"sessionId":"#{sid}","targetId":"T"}})
        )
      end

      assert_receive {:cdp_event, ^conn, "Target.detachedFromTarget", %{"sessionId" => "S1"}, nil},
                     2_000

      refute_received {:cdp_event, ^conn, "Target.detachedFromTarget", %{"sessionId" => "S2"}, _}
    end

    test "a -32001 error on a call without a session stays a cdp_error", %{conn: conn, fake: fake} do
      task = Task.async(fn -> Connection.call(conn, "Some.op", %{}, 5_000) end)
      assert_receive {:fake_cdp_recv, ^fake, %{"id" => id, "method" => "Some.op"}}, 2_000
      FakeCDP.send_text(fake, ~s({"id":#{id},"error":{"code":-32001,"message":"x"}}))
      assert {:error, {:cdp_error, "Some.op", %{"code" => -32_001}}} = Task.await(task, 1_000)
    end
  end

  test "events carry their sessionId to subscribers", %{conn: conn, fake: fake} do
    :ok = Connection.subscribe(conn, "Page.lifecycleEvent")

    FakeCDP.send_text(
      fake,
      ~s({"method":"Page.lifecycleEvent","sessionId":"A","params":{"name":"load"}})
    )

    assert_receive {:cdp_event, ^conn, "Page.lifecycleEvent", %{"name" => "load"}, "A"}, 2_000
  end

  test "a session-scoped subscriber only receives that session's events", %{conn: conn, fake: fake} do
    :ok = Connection.subscribe(conn, "Network.requestWillBeSent", 5_000, session_id: "S1")

    # Send the other session first: if the S1 event arrives, the S2 one was
    # already processed (in order) and correctly dropped.
    FakeCDP.send_text(
      fake,
      ~s({"method":"Network.requestWillBeSent","sessionId":"S2","params":{"n":2}})
    )

    FakeCDP.send_text(
      fake,
      ~s({"method":"Network.requestWillBeSent","sessionId":"S1","params":{"n":1}})
    )

    assert_receive {:cdp_event, ^conn, "Network.requestWillBeSent", %{"n" => 1}, "S1"}, 2_000
    refute_receive {:cdp_event, ^conn, "Network.requestWillBeSent", %{"n" => 2}, "S2"}, 200
  end

  test "a pid observing one method for two sessions receives both", %{conn: conn, fake: fake} do
    # Models one process observing two :session pages on the shared connection:
    # re-subscribe accumulates filters ({S1, S2}) rather than clobbering, so both
    # sessions' events arrive — while an unrelated session stays filtered out.
    :ok = Connection.subscribe(conn, "Network.requestWillBeSent", 5_000, session_id: "S1")
    :ok = Connection.subscribe(conn, "Network.requestWillBeSent", 5_000, session_id: "S2")

    FakeCDP.send_text(
      fake,
      ~s({"method":"Network.requestWillBeSent","sessionId":"S1","params":{"n":1}})
    )

    FakeCDP.send_text(
      fake,
      ~s({"method":"Network.requestWillBeSent","sessionId":"S2","params":{"n":2}})
    )

    assert_receive {:cdp_event, ^conn, "Network.requestWillBeSent", %{"n" => 1}, "S1"}, 2_000
    assert_receive {:cdp_event, ^conn, "Network.requestWillBeSent", %{"n" => 2}, "S2"}, 2_000

    FakeCDP.send_text(
      fake,
      ~s({"method":"Network.requestWillBeSent","sessionId":"S3","params":{"n":3}})
    )

    refute_receive {:cdp_event, ^conn, "Network.requestWillBeSent", %{"n" => 3}, "S3"}, 200
  end

  test "union is most-permissive: a nil-filter method sub still gets all sessions despite a narrower :all",
       %{conn: conn, fake: fake} do
    # Same pid: method M with a nil filter (wants every session) AND :all scoped to
    # S1. The union ({nil, S1}) must not be narrowed by the :all filter — an M event
    # from S2 is still delivered because the method subscription asked for all.
    :ok = Connection.subscribe(conn, "Network.requestWillBeSent", 5_000)
    :ok = Connection.subscribe(conn, :all, 5_000, session_id: "S1")

    FakeCDP.send_text(
      fake,
      ~s({"method":"Network.requestWillBeSent","sessionId":"S2","params":{"n":2}})
    )

    assert_receive {:cdp_event, ^conn, "Network.requestWillBeSent", %{"n" => 2}, "S2"}, 2_000
  end

  test "await_event with a session gate ignores other sessions", %{conn: conn, fake: fake} do
    # A waiter scoped to session A must NOT resolve on a matching event from B.
    registered = waiter_count(conn)

    task =
      Task.async(fn -> Connection.await_event(conn, &(&1["name"] == "x"), 300, session_id: "A") end)

    await_waiter(conn, registered)

    FakeCDP.send_text(
      fake,
      ~s({"method":"Page.lifecycleEvent","sessionId":"B","params":{"name":"x"}})
    )

    assert {:error, {:timeout, :await_event}} = Task.await(task)

    # The same matcher resolves when the event is from session A.
    registered = waiter_count(conn)

    task2 =
      Task.async(fn ->
        Connection.await_event(conn, &(&1["name"] == "x"), 2_000, session_id: "A")
      end)

    await_waiter(conn, registered)

    FakeCDP.send_text(
      fake,
      ~s({"method":"Page.lifecycleEvent","sessionId":"A","params":{"name":"x"}})
    )

    assert {:ok, %{"name" => "x"}} = Task.await(task2)
  end

  test "await_event resolves when a matching event arrives", %{conn: conn, fake: fake} do
    registered = waiter_count(conn)

    task =
      Task.async(fn ->
        Connection.await_event(conn, &(&1["name"] == "networkAlmostIdle"), 2_000)
      end)

    await_waiter(conn, registered)

    # A non-matching event first, then the match.
    FakeCDP.send_text(fake, ~s({"method":"Page.lifecycleEvent","params":{"name":"load"}}))

    FakeCDP.send_text(
      fake,
      ~s({"method":"Page.lifecycleEvent","params":{"name":"networkAlmostIdle"}})
    )

    assert {:ok, %{"name" => "networkAlmostIdle"}} = Task.await(task)
  end

  test "a blocking await_event whose caller dies is dropped before its timeout", %{conn: conn} do
    caller = spawn(fn -> Connection.await_event(conn, fn _ -> false end, 30_000) end)

    eventually(fn -> waiter_count(conn) == 1 end)
    Process.exit(caller, :kill)

    eventually(fn -> waiter_count(conn) == 0 end)
    assert waiter_monitors(conn) == 0
  end

  test "await_event times out when no event matches", %{conn: conn} do
    assert {:error, {:timeout, :await_event}} = Connection.await_event(conn, fn _ -> false end, 100)
  end

  describe "await_event_async/4" do
    test "registers before returning and delivers the outcome as a message", %{
      conn: conn,
      fake: fake
    } do
      {:ok, ref} = Connection.await_event_async(conn, &(&1["name"] == "x"), 2_000)
      assert waiter_count(conn) == 1

      FakeCDP.send_text(fake, ~s({"method":"Page.lifecycleEvent","params":{"name":"y"}}))
      FakeCDP.send_text(fake, ~s({"method":"Page.lifecycleEvent","params":{"name":"x"}}))

      assert_receive {:cdp_await, ^ref, {:ok, %{"name" => "x"}}}, 2_000
      assert waiter_count(conn) == 0
    end

    test "delivers a timeout as the outcome", %{conn: conn} do
      {:ok, ref} = Connection.await_event_async(conn, fn _ -> false end, 50)
      assert_receive {:cdp_await, ^ref, {:error, {:timeout, :await_event}}}, 2_000
    end

    test "fails a session waiter on that session's detach", %{conn: conn, fake: fake} do
      {:ok, ref} = Connection.await_event_async(conn, fn _ -> false end, 5_000, session_id: "S")

      FakeCDP.send_text(
        fake,
        ~s({"method":"Target.detachedFromTarget","params":{"sessionId":"S","targetId":"T"}})
      )

      assert_receive {:cdp_await, ^ref, {:error, {:session_closed, "S"}}}, 2_000
    end

    test "a closed connection sends a {:ws_closed, _} outcome", %{conn: conn} do
      {:ok, ref} = Connection.await_event_async(conn, fn _ -> false end, 5_000)
      Connection.close(conn)
      assert_receive {:cdp_await, ^ref, {:error, {:ws_closed, _}}}, 2_000
    end

    test "a timeout of 0 still registers on a healthy connection", %{conn: conn} do
      assert {:ok, ref} = Connection.await_event_async(conn, fn _ -> false end, 0)
      assert_receive {:cdp_await, ^ref, {:error, {:timeout, :await_event}}}, 1_000
      :ok = Connection.cancel_await(conn, ref)
    end

    test "returns {:error, :noproc} for a gone connection", %{conn: conn} do
      Connection.close(conn)
      assert {:error, :noproc} = Connection.await_event_async(conn, fn _ -> true end, 100)
    end

    test "returns a timeout against a stalled connection, and leaves no waiter after it resumes",
         %{conn: conn} do
      :ok = :sys.suspend(conn)

      assert {:error, {:timeout, :await_event}} =
               Connection.await_event_async(conn, fn _ -> false end, 50)

      # The queued registration still lands on resume; its own timer clears it,
      # and the unaliased ref drops the outcome.
      :ok = :sys.resume(conn)
      eventually(fn -> waiter_count(conn) == 0 end)
      refute_receive {:cdp_await, _, _}, 100
    end

    test "drops the waiter when its caller dies, before the timeout", %{conn: conn} do
      caller =
        spawn(fn ->
          {:ok, _ref} = Connection.await_event_async(conn, fn _ -> false end, 30_000)
          Process.sleep(:infinity)
        end)

      eventually(fn -> waiter_count(conn) == 1 end)
      Process.exit(caller, :kill)

      eventually(fn -> waiter_count(conn) == 0 end)
      assert waiter_monitors(conn) == 0
    end

    test "releases its caller monitor on every other way the waiter ends", %{
      conn: conn,
      fake: fake
    } do
      # Matched.
      {:ok, ref} = Connection.await_event_async(conn, &(&1["name"] == "x"), 5_000)
      FakeCDP.send_text(fake, ~s({"method":"Page.lifecycleEvent","params":{"name":"x"}}))
      assert_receive {:cdp_await, ^ref, {:ok, _}}, 2_000

      # Timed out.
      {:ok, ref} = Connection.await_event_async(conn, fn _ -> false end, 20)
      assert_receive {:cdp_await, ^ref, {:error, {:timeout, :await_event}}}, 2_000

      # Its session detached.
      {:ok, ref} = Connection.await_event_async(conn, fn _ -> false end, 5_000, session_id: "S")

      FakeCDP.send_text(
        fake,
        ~s({"method":"Target.detachedFromTarget","params":{"sessionId":"S","targetId":"T"}})
      )

      assert_receive {:cdp_await, ^ref, {:error, {:session_closed, "S"}}}, 2_000

      # Its renderer crashed.
      {:ok, ref} = Connection.await_event_async(conn, fn _ -> false end, 5_000, session_id: "C")
      FakeCDP.send_text(fake, ~s({"method":"Inspector.targetCrashed","sessionId":"C"}))
      assert_receive {:cdp_await, ^ref, {:error, :target_crashed}}, 2_000

      # Cancelled.
      {:ok, ref} = Connection.await_event_async(conn, fn _ -> false end, 5_000)
      :ok = Connection.cancel_await(conn, ref)

      eventually(fn -> waiter_count(conn) == 0 end)
      assert waiter_monitors(conn) == 0
      # The test process is the caller each time: no monitor on it is left behind.
      refute conn in monitored_by(self())
    end

    test "cancel_await/2 drops a pending waiter", %{conn: conn, fake: fake} do
      {:ok, ref} = Connection.await_event_async(conn, &(&1["name"] == "x"), 5_000)
      :ok = Connection.cancel_await(conn, ref)
      eventually(fn -> waiter_count(conn) == 0 end)

      FakeCDP.send_text(fake, ~s({"method":"Page.lifecycleEvent","params":{"name":"x"}}))
      refute_receive {:cdp_await, ^ref, _}, 100
    end

    test "cancel_await/2 drops an outcome the connection sends after it", %{
      conn: conn,
      fake: fake
    } do
      {:ok, ref} = Connection.await_event_async(conn, fn _ -> true end, 5_000)

      # The match is queued ahead of the cancel, so it is sent after the flush.
      :ok = :sys.suspend(conn)
      FakeCDP.send_text(fake, ~s({"method":"Page.lifecycleEvent","params":{"name":"x"}}))
      eventually(fn -> elem(Process.info(conn, :message_queue_len), 1) > 0 end)
      :ok = Connection.cancel_await(conn, ref)
      :ok = :sys.resume(conn)

      eventually(fn -> waiter_count(conn) == 0 end)
      refute_receive {:cdp_await, ^ref, _}, 100
    end

    test "cancel_await/2 flushes an outcome that already arrived", %{conn: conn, fake: fake} do
      {:ok, ref} = Connection.await_event_async(conn, fn _ -> true end, 5_000)
      FakeCDP.send_text(fake, ~s({"method":"Page.lifecycleEvent","params":{"name":"x"}}))
      eventually(fn -> waiter_count(conn) == 0 end)

      :ok = Connection.cancel_await(conn, ref)
      refute_received {:cdp_await, ^ref, _}
    end
  end

  test "answering a server ping leaves the connection usable", %{conn: conn, fake: fake} do
    FakeCDP.send_ping(fake, "ping-payload")

    # The connection must still serve a normal call after handling the ping.
    task = Task.async(fn -> Connection.call(conn, "Still.alive", %{}) end)
    assert_receive {:fake_cdp_recv, ^fake, %{"id" => id, "method" => "Still.alive"}}, 2_000
    FakeCDP.send_text(fake, ~s({"id":#{id},"result":{}}))
    assert {:ok, %{}} = Task.await(task)
  end

  test "an abrupt socket drop fails pending callers and stops the connection", %{
    conn: conn,
    fake: fake
  } do
    ref = Process.monitor(conn)
    task = Task.async(fn -> Connection.call(conn, "Hang", %{}, 5_000) end)
    assert_receive {:fake_cdp_recv, ^fake, %{"method" => "Hang"}}, 2_000

    FakeCDP.hard_close(fake)

    assert {:error, {:ws_closed, _}} = Task.await(task)
    assert_receive {:DOWN, ^ref, :process, ^conn, {:shutdown, {:ws_closed, _}}}, 2_000
  end

  test "calling an already-stopped connection returns :noproc", %{conn: conn} do
    Connection.close(conn)
    # Give the stop a beat to land.
    ref = Process.monitor(conn)
    assert_receive {:DOWN, ^ref, :process, ^conn, _}, 2_000
    assert {:error, :noproc} = Connection.call(conn, "Page.enable", %{})
  end

  test "a graceful peer close frame fails pending callers and stops the connection", %{
    conn: conn,
    fake: fake
  } do
    ref = Process.monitor(conn)
    task = Task.async(fn -> Connection.call(conn, "Hang", %{}, 5_000) end)
    assert_receive {:fake_cdp_recv, ^fake, %{"method" => "Hang"}}, 2_000

    # A graceful WebSocket close (opcode 0x8) — not a raw TCP drop — must still
    # tear the connection down rather than leaving callers to time out.
    FakeCDP.close(fake)

    assert {:error, {:ws_closed, _}} = Task.await(task)
    assert_receive {:DOWN, ^ref, :process, ^conn, {:shutdown, {:ws_closed, _}}}, 2_000
  end

  test "a misbehaving matcher (throw/exit) is isolated and cannot crash the connection", %{
    conn: conn,
    fake: fake
  } do
    ref = Process.monitor(conn)

    registered = waiter_count(conn)

    throwing = Task.async(fn -> Connection.await_event(conn, fn _ -> throw(:boom) end, 300) end)
    exiting = Task.async(fn -> Connection.await_event(conn, fn _ -> exit(:boom) end, 300) end)

    # Both matchers must be registered before the frame lands: this test asserts on
    # timeouts, so a frame that arrives first would leave the matchers unrun and
    # every assertion still true — passing green even with safe_match's catch
    # clauses deleted.
    await_waiter(conn, registered + 1)

    # Delivering an event runs both matchers inside the connection process. Without
    # safe_match catching throw/exit, the first one would take the socket owner down.
    FakeCDP.send_text(fake, ~s({"method":"Page.lifecycleEvent","params":{"name":"load"}}))

    assert {:error, {:timeout, :await_event}} = Task.await(throwing)
    assert {:error, {:timeout, :await_event}} = Task.await(exiting)
    refute_received {:DOWN, ^ref, :process, ^conn, _}

    # The connection survived both and still serves a normal call.
    task = Task.async(fn -> Connection.call(conn, "Still.alive", %{}) end)
    assert_receive {:fake_cdp_recv, ^fake, %{"id" => id, "method" => "Still.alive"}}, 2_000
    FakeCDP.send_text(fake, ~s({"id":#{id},"result":{}}))
    assert {:ok, %{}} = Task.await(task)
  end

  test "a subscriber that dies without unsubscribing is pruned, not leaked", %{conn: conn} do
    parent = self()

    sub =
      spawn(fn ->
        :ok = Connection.subscribe(conn, "Page.lifecycleEvent")
        :ok = Connection.subscribe(conn, :all)
        send(parent, :subscribed)

        receive do
          :die -> :ok
        end
      end)

    assert_receive :subscribed, 2_000

    # The connection monitors the subscriber and tracks it in both sets.
    state = :sys.get_state(conn)
    assert Map.has_key?(state.monitors, sub)
    assert Map.has_key?(state.all_subscribers, sub)
    assert Map.has_key?(Map.get(state.subscribers, "Page.lifecycleEvent", %{}), sub)

    # Kill it without unsubscribing; the connection's :DOWN handler must prune it
    # from every subscription set and drop the monitor.
    Process.exit(sub, :kill)

    eventually(fn ->
      s = :sys.get_state(conn)

      not Map.has_key?(s.monitors, sub) and
        not Map.has_key?(s.all_subscribers, sub) and
        not Map.has_key?(Map.get(s.subscribers, "Page.lifecycleEvent", %{}), sub)
    end)
  end

  test "unsubscribing from the last method releases the monitor", %{conn: conn} do
    :ok = Connection.subscribe(conn, "A")
    :ok = Connection.subscribe(conn, :all)
    assert Map.has_key?(:sys.get_state(conn).monitors, self())

    # Still subscribed to :all, so the monitor stays.
    :ok = Connection.unsubscribe(conn, "A")
    assert Map.has_key?(:sys.get_state(conn).monitors, self())

    # No subscriptions left: the monitor is released.
    :ok = Connection.unsubscribe(conn, :all)
    refute Map.has_key?(:sys.get_state(conn).monitors, self())
  end

  test "an owner death during the upgrade brings the connection down promptly" do
    # A stalling server accepts the socket but never finishes the upgrade, so the
    # connection sits in recv_upgrade. With trap_exit deferred past the handshake,
    # the owner's death (via the link) aborts the connect at once. The regressed
    # version trapped during the handshake and swallowed the {:EXIT}, lingering
    # until the (here generous) upgrade timeout.
    {:ok, server} = FakeCDP.start_stalling()

    owner =
      spawn(fn ->
        Connection.start_link(server.url, upgrade_timeout: 10_000)
        Process.sleep(:infinity)
      end)

    assert_receive {:fake_cdp_stalled, _fake}, 2_000
    Process.exit(owner, :kill)
    assert_receive {:fake_cdp_client_gone, _fake}, 2_000
  end

  test "a server ping then an abrupt drop stops the connection (never runs on a dead socket)", %{
    conn: conn,
    fake: fake
  } do
    # Exercises the ping → pong path on a failing socket. A failed pong write now
    # stops the connection (mirroring ws_send/2); and even if the write wins the
    # race before the drop, the close still tears it down. Either way it must not
    # be left running on a dead socket.
    ref = Process.monitor(conn)
    FakeCDP.send_ping(fake, "ka")
    FakeCDP.hard_close(fake)
    assert_receive {:DOWN, ^ref, :process, ^conn, {:shutdown, {:ws_closed, _}}}, 2_000
  end

  describe "format_status/1 redaction" do
    test "omits the params of a Fetch.continueWithAuth call it crashed handling", %{
      conn: conn
    } do
      Process.flag(:trap_exit, true)
      creds = %{"response" => "ProvideCredentials", "username" => "cu-x9", "password" => "cpw-x9"}
      params = %{"requestId" => "R1", "authChallengeResponse" => creds}

      log =
        capture_log(fn ->
          ref = Process.monitor(conn)
          # A non-integer timeout raises in arm_timeout, after the frame is sent.
          request = {:cdp_call, "Fetch.continueWithAuth", params, :not_a_timeout, nil}
          catch_exit(GenServer.call(conn, request, 2_000))
          assert_receive {:DOWN, ^ref, :process, ^conn, _}, 2_000
        end)

      assert log =~ "Fetch.continueWithAuth"
      assert log =~ ":redacted"
      refute log =~ "cpw-x9"
      refute log =~ "cu-x9"
    end

    test "with :sys debug logging on, a logged Fetch.continueWithAuth call omits its params", %{
      conn: conn,
      fake: fake
    } do
      :ok = :sys.log(conn, true)
      creds = %{"response" => "ProvideCredentials", "username" => "lu-x9", "password" => "lpw-x9"}
      params = %{"requestId" => "R1", "authChallengeResponse" => creds}
      call = Task.async(fn -> Connection.call(conn, "Fetch.continueWithAuth", params) end)

      assert_receive {:fake_cdp_recv, ^fake, %{"id" => id, "method" => "Fetch.continueWithAuth"}},
                     2_000

      FakeCDP.send_text(fake, ~s({"id":#{id},"result":{}}))
      assert {:ok, %{}} = Task.await(call)

      # The last element is the formatted status; the raw sys debug term ahead of it is
      # OTP's and can't be redacted.
      {:status, _pid, _module, items} = :sys.get_status(conn)
      formatted = inspect(List.last(items), limit: :infinity, printable_limit: :infinity)
      assert formatted =~ ":redacted"
      refute formatted =~ "lpw-x9"
      refute formatted =~ "lu-x9"
    end
  end

  # Poll until `fun` returns true, or fail — for asserting an async state change
  # (here: the connection processing a subscriber's :DOWN) without a fixed sleep.
  # `await_event/4` registers its matcher inside a GenServer.call, so spawning the
  # task does not mean the waiter exists yet. An event the connection processes
  # before that registration lands is delivered to nobody and the awaiter blocks
  # until its own timeout — which is how these tests failed on a loaded CI runner
  # while passing everywhere else. Push frames only once the waiter count grew.
  defp await_waiter(conn, previous_count) do
    eventually(fn -> waiter_count(conn) > previous_count end)
  end

  defp waiter_count(conn), do: length(:sys.get_state(conn).waiters)

  defp close_quietly(conn) do
    if Process.alive?(conn), do: Connection.close(conn)
  catch
    :exit, _ -> :ok
  end

  defp waiter_monitors(conn), do: map_size(:sys.get_state(conn).waiter_monitors)

  defp monitored_by(pid) do
    {:monitored_by, pids} = Process.info(pid, :monitored_by)
    pids
  end

  defp eventually(fun, retries \\ 100) do
    cond do
      fun.() ->
        :ok

      retries > 0 ->
        Process.sleep(10)
        eventually(fun, retries - 1)

      true ->
        flunk("condition not met in time")
    end
  end
end
