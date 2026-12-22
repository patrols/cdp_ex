defmodule CDPEx.ProxyTest do
  use ExUnit.Case, async: true

  alias CDPEx.Proxy

  describe "parse/1 — URL form" do
    test "extracts scheme/host/port + credentials, stripping userinfo from the server" do
      assert {:ok, %{server: "http://host:8080", username: "user", password: "pass"}} =
               Proxy.parse("http://user:pass@host:8080")
    end

    test "credential-less URL parses with nil creds" do
      assert {:ok, %{server: "http://host:8080", username: nil, password: nil}} =
               Proxy.parse("http://host:8080")
    end

    test "preserves a non-http scheme (socks5)" do
      assert {:ok, %{server: "socks5://host:1080"}} = Proxy.parse("socks5://host:1080")
    end

    test "applies the default port for http/https" do
      assert {:ok, %{server: "http://host:80"}} = Proxy.parse("http://host")
      assert {:ok, %{server: "https://host:443"}} = Proxy.parse("https://host")
    end

    test "percent-decodes reserved characters in credentials" do
      assert {:ok, %{username: "u@ser", password: "p@ss:word"}} =
               Proxy.parse("http://u%40ser:p%40ss%3Aword@host:8080")
    end

    test "a username with no password yields a nil password" do
      assert {:ok, %{username: "user", password: nil}} = Proxy.parse("http://user@host:8080")
    end

    test "rejects a malformed/schemeless/portless URL" do
      assert {:error, {:invalid_proxy, _}} = Proxy.parse("host:8080")
      assert {:error, {:invalid_proxy, _}} = Proxy.parse("socks5://host")
      assert {:error, {:invalid_proxy, _}} = Proxy.parse("not a url")
    end

    test "wraps an IPv6 literal host in brackets in the server string" do
      assert {:ok, %{server: "http://[::1]:8080"}} = Proxy.parse("http://[::1]:8080")

      assert {:ok, %{server: "socks5://[2001:db8::1]:1080"}} =
               Proxy.parse("socks5://[2001:db8::1]:1080")
    end

    test "treats an empty username or password as absent (no auth, not a blank credential)" do
      assert {:ok, %{username: nil, password: "pass"}} = Proxy.parse("http://:pass@host:8080")
      assert {:ok, %{username: "user", password: nil}} = Proxy.parse("http://user:@host:8080")
    end
  end

  describe "parse/1 — keyword / map form" do
    test "builds the server from :server, defaulting the scheme to http" do
      assert {:ok, %{server: "http://host:8080", username: "u", password: "p"}} =
               Proxy.parse(server: "host:8080", username: "u", password: "p")
    end

    test "honours an explicit :scheme" do
      assert {:ok, %{server: "socks5://host:1080"}} =
               Proxy.parse(server: "host:1080", scheme: "socks5")
    end

    test "leaves a server that already carries a scheme untouched" do
      assert {:ok, %{server: "https://host:8443"}} = Proxy.parse(server: "https://host:8443")
    end

    test "takes credentials verbatim (no decoding) — the special-char-safe form" do
      assert {:ok, %{username: "u", password: "p@ss:word"}} =
               Proxy.parse(%{server: "host:8080", username: "u", password: "p@ss:word"})
    end

    test "rejects a missing/blank server" do
      assert {:error, {:invalid_proxy, _}} = Proxy.parse(username: "u", password: "p")
      assert {:error, {:invalid_proxy, _}} = Proxy.parse(server: "")
    end

    test "treats blank credentials as absent" do
      assert {:ok, %{username: nil, password: nil}} =
               Proxy.parse(server: "host:8080", username: "", password: "")
    end

    test "accepts both credentials absent, nil or blank as an open proxy" do
      for creds <- [[], [username: nil, password: nil], [username: "", password: nil]],
          opts <- [[server: "host:8080"] ++ creds, Map.new([server: "host:8080"] ++ creds)] do
        assert {:ok, %{username: nil, password: nil}} = Proxy.parse(opts)
      end
    end

    test "rejects only one of :username and :password" do
      for creds <- [
            [username: "u"],
            [password: "kw-half-s3cret"],
            [username: "u", password: nil],
            [username: "u", password: ""],
            [username: nil, password: "kw-half-s3cret"],
            [username: "", password: "kw-half-s3cret"]
          ],
          opts <- [[server: "host:8080"] ++ creds, Map.new([server: "host:8080"] ++ creds)] do
        assert Proxy.parse(opts) == {:error, {:invalid_proxy, :incomplete_credentials}}
      end
    end

    test "rejects a non-string :username or :password, naming only the field" do
      for {creds, field} <- [
            {[username: :u, password: "kw-type-s3cret"], :username},
            {[username: ~c"u", password: "kw-type-s3cret"], :username},
            {[username: "u", password: ~c"kw-type-s3cret"], :password},
            {[username: "u", password: 1234], :password},
            {[password: {:secret, "kw-type-s3cret"}], :password}
          ],
          opts <- [[server: "host:8080"] ++ creds, Map.new([server: "host:8080"] ++ creds)] do
        assert Proxy.parse(opts) == {:error, {:invalid_proxy, {:invalid_credentials, field}}}
      end
    end
  end

  describe "parse/1 — bad input" do
    test "rejects unsupported types, reporting only the type" do
      for {value, tag} <- [
            {nil, :atom},
            {:foo, :atom},
            {123, :number},
            {1.5, :number},
            {fn -> :ok end, :function},
            {self(), :other},
            {make_ref(), :other}
          ] do
        assert Proxy.parse(value) == {:error, {:invalid_proxy, {:unsupported, tag}}}
      end
    end

    test "rejects a charlist URL instead of crashing on it" do
      assert Proxy.parse(~c"http://user:supersecret@host:8080") ==
               {:error, {:invalid_proxy, {:unsupported, :list}}}
    end

    test "an unsupported value is reported by type, not echoed" do
      assert Proxy.parse({:url, "http://user:supersecret@host:8080"}) ==
               {:error, {:invalid_proxy, {:unsupported, :tuple}}}
    end

    test "rejects a URL with a path, query or fragment (a misparsed password)" do
      for url <- [
            "http://user:8080/x@proxy:3128",
            "http://user:pa?ss@proxy:3128",
            "http://host:8080/path",
            "http://host:8080?q=1",
            "http://host:8080#frag"
          ] do
        assert Proxy.parse(url) == {:error, {:invalid_proxy, {:malformed_url, :redacted}}}
      end

      assert {:ok, %{server: "http://host:8080"}} = Proxy.parse("http://host:8080/")
    end

    test "rejects userinfo in the keyword or map form's :server" do
      for proxy <- [
            [server: "http://user:supersecret@host:9"],
            %{server: "user:supersecret@host:9"}
          ] do
        assert Proxy.parse(proxy) == {:error, {:invalid_proxy, :userinfo_in_server}}
      end
    end
  end

  describe "credential redaction in error terms" do
    test "the malformed-url error never echoes the URL, wherever its password sits" do
      for url <- [
            "socks5://user:supersecret@host",
            "user:supersecret@host:8080",
            "socks5://user:super@secret@host",
            # no "@": URI reads "user" as the host and the password as path/query/fragment
            "http://user:pa/supersecret:host:8080",
            "http://user:pa?supersecret:host:8080",
            "http://user:pa#supersecret:host:8080"
          ] do
        assert {:error, reason} = Proxy.parse(url)
        assert reason == {:invalid_proxy, {:malformed_url, :redacted}}
        refute inspect(reason) =~ "secret"
      end
    end

    test "the missing-server error echoes only the option keys, not their values" do
      assert {:error, {:invalid_proxy, {:missing_server, keys}}} =
               Proxy.parse(username: "u", password: "supersecret")

      assert :password in keys
      refute Enum.any?(keys, &(to_string(&1) =~ "supersecret"))
    end
  end

  describe "to_arg/1 and credentials/1" do
    test "to_arg builds the --proxy-server flag" do
      {:ok, proxy} = Proxy.parse("http://host:8080")
      assert Proxy.to_arg(proxy) == "--proxy-server=http://host:8080"
    end

    test "credentials returns the pair only when both parts are present" do
      {:ok, with_creds} = Proxy.parse("http://u:p@host:8080")
      assert Proxy.credentials(with_creds) == %{username: "u", password: "p"}

      {:ok, no_creds} = Proxy.parse("http://host:8080")
      assert Proxy.credentials(no_creds) == nil

      {:ok, half} = Proxy.parse("http://u@host:8080")
      assert Proxy.credentials(half) == nil

      {:ok, empty_pass} = Proxy.parse("http://u:@host:8080")
      assert Proxy.credentials(empty_pass) == nil
    end
  end
end
