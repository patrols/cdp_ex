defmodule CDPEx.FetchTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias CDPEx.Connection
  alias CDPEx.FakeCDP
  alias CDPEx.Fetch
  alias CDPEx.Secret

  describe "auth_decision/5" do
    test "provides credentials for a matching challenge and records the attempt" do
      {response, attempts} = Fetch.auth_decision(:any, %{}, "R1", %{"source" => "Server"}, creds())

      assert response == %{
               "response" => "ProvideCredentials",
               "username" => "u",
               "password" => "p"
             }

      assert attempts == %{"R1" => 1}
    end

    test "cancels on the second challenge for the same request (rejected credentials)" do
      {response, attempts} =
        Fetch.auth_decision(:any, %{"R1" => 1}, "R1", %{"source" => "Server"}, creds())

      assert response == %{"response" => "CancelAuth"}
      refute Map.has_key?(attempts, "R1")
    end

    test "the :proxy filter answers only Proxy challenges" do
      assert {%{"response" => "Default"}, %{}} =
               Fetch.auth_decision(:proxy, %{}, "R1", %{"source" => "Server"}, creds())

      assert {%{"response" => "ProvideCredentials"}, %{"R1" => 1}} =
               Fetch.auth_decision(:proxy, %{}, "R1", %{"source" => "Proxy"}, creds())
    end

    test "the :server filter answers only Server challenges" do
      assert {%{"response" => "ProvideCredentials"}, %{"R1" => 1}} =
               Fetch.auth_decision(:server, %{}, "R1", %{"source" => "Server"}, creds())

      assert {%{"response" => "Default"}, %{}} =
               Fetch.auth_decision(:server, %{}, "R1", %{"source" => "Proxy"}, creds())
    end

    test "caps the attempts map so answered-but-unpruned challenges can't grow it unbounded" do
      # Only the rejection path deletes; a successful answer leaves its entry. At the
      # cap a fresh challenge resets the map rather than growing it without bound.
      full = Map.new(1..1024, &{"R#{&1}", 1})
      assert map_size(full) == 1024

      assert {%{"response" => "ProvideCredentials"}, %{"NEW" => 1}} =
               Fetch.auth_decision(:any, full, "NEW", %{"source" => "Server"}, creds())
    end
  end

  describe "start_link/1" do
    test "arms asynchronously, then signals {:arm_failed, _, :noproc} on a dead connection" do
      # The handler is linked. init/1 now returns fast and defers arming to
      # handle_continue/2, so start_link succeeds; the dead-conn subscribe/enable then
      # fails there and is reported to the browser (here, the test process) as
      # {:arm_failed, pid, :noproc} before the handler stops quietly (:normal).
      Process.flag(:trap_exit, true)

      conn = spawn(fn -> :ok end)
      ref = Process.monitor(conn)
      assert_receive {:DOWN, ^ref, :process, ^conn, _}, 1_000

      assert {:ok, pid} =
               Fetch.start_link(conn: conn, browser: self(), credentials: creds())

      assert_receive {:arm_failed, ^pid, :noproc}, 1_000
    end
  end

  describe "handle_continue(:arm) (FakeCDP)" do
    setup do
      {:ok, server} = FakeCDP.start()
      {:ok, conn} = Connection.start_link(server.url)
      assert_receive {:fake_cdp_connected, fake}, 2_000

      on_exit(fn ->
        try do
          # Closing the conn makes the (conn-monitoring) Fetch handler self-stop.
          if Process.alive?(conn), do: Connection.close(conn)
        catch
          :exit, _ -> :ok
        end
      end)

      %{conn: conn, fake: fake}
    end

    test "subscribes, enables Fetch with handleAuthRequests, then signals {:armed}", %{
      conn: conn,
      fake: fake
    } do
      {:ok, pid} = Fetch.start_link(conn: conn, browser: self(), credentials: creds())

      assert_receive {:fake_cdp_recv, ^fake,
                      %{"id" => id, "method" => "Fetch.enable", "params" => params}},
                     2_000

      assert params["handleAuthRequests"] == true
      FakeCDP.send_text(fake, ~s({"id":#{id},"result":{}}))

      assert_receive {:armed, ^pid}, 2_000
    end

    test "cancel/1 disables Fetch then stops :normal (graceful orphan teardown, #40)", %{
      conn: conn,
      fake: fake
    } do
      # Trap exits so we can witness the handler's {:EXIT} (it is linked to this process,
      # which stands in for the Browser).
      Process.flag(:trap_exit, true)

      {:ok, pid} = Fetch.start_link(conn: conn, browser: self(), credentials: creds())

      assert_receive {:fake_cdp_recv, ^fake, %{"id" => id, "method" => "Fetch.enable"}}, 2_000
      FakeCDP.send_text(fake, ~s({"id":#{id},"result":{}}))
      assert_receive {:armed, ^pid}, 2_000

      # The authenticate/4 caller departed; the Browser cancels the orphaned handler. It
      # must disable Fetch (terminate/2 — releasing any paused request) and stop :normal,
      # so the Browser's {:EXIT} clears its auths entry.
      :ok = Fetch.cancel(pid)

      assert_receive {:fake_cdp_recv, ^fake, %{"id" => did, "method" => "Fetch.disable"}}, 2_000
      FakeCDP.send_text(fake, ~s({"id":#{did},"result":{}}))

      assert_receive {:EXIT, ^pid, :normal}, 2_000
    end

    test "answers a challenge with its credentials, yet its status and crash report omit them",
         %{conn: conn, fake: fake} do
      Process.flag(:trap_exit, true)
      credentials = Secret.hide({"fetch-user-x1", "fetch-s3cret-x1"})
      {:ok, pid} = Fetch.start_link(conn: conn, browser: self(), credentials: credentials)

      assert_receive {:fake_cdp_recv, ^fake, %{"id" => id, "method" => "Fetch.enable"}}, 2_000
      FakeCDP.send_text(fake, ~s({"id":#{id},"result":{}}))
      assert_receive {:armed, ^pid}, 2_000

      FakeCDP.send_text(
        fake,
        ~s({"method":"Fetch.authRequired","params":{"requestId":"R1","authChallenge":{"source":"Proxy"}}})
      )

      assert_receive {:fake_cdp_recv, ^fake,
                      %{"id" => aid, "method" => "Fetch.continueWithAuth", "params" => params}},
                     2_000

      assert params["authChallengeResponse"] == %{
               "response" => "ProvideCredentials",
               "username" => "fetch-user-x1",
               "password" => "fetch-s3cret-x1"
             }

      FakeCDP.send_text(fake, ~s({"id":#{aid},"result":{}}))

      for term <- [:sys.get_status(pid), :sys.get_state(pid)] do
        text = inspect(term, limit: :infinity, printable_limit: :infinity)
        refute text =~ "fetch-s3cret-x1"
        refute text =~ "fetch-user-x1"
      end

      log =
        capture_log(fn ->
          catch_exit(GenServer.call(pid, :not_a_request))
          # terminate/2 still disables the page's Fetch domain.
          assert_receive {:fake_cdp_recv, ^fake, %{"id" => did, "method" => "Fetch.disable"}}, 2_000
          FakeCDP.send_text(fake, ~s({"id":#{did},"result":{}}))
          assert_receive {:EXIT, ^pid, _}, 2_000
        end)

      assert log =~ "CDPEx.Fetch"
      refute log =~ "fetch-s3cret-x1"
      refute log =~ "fetch-user-x1"
    end
  end

  defp creds, do: Secret.hide({"u", "p"})
end
