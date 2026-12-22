defmodule CDPEx.Proxy do
  @moduledoc """
  Parses the `:proxy` launch option into a Chrome `--proxy-server` flag plus, when the
  proxy is authenticated, the credentials `CDPEx.Browser` arms on each page.

  Accepts either a URL string or a keyword list / map:

      "http://user:pass@host:8080"
      [server: "host:8080", scheme: "http", username: "user", password: "pass"]

  In the URL form, credentials with reserved characters must be percent-encoded
  (e.g. `p@ss` → `p%40ss`); they are decoded back on parse. The keyword form takes
  credentials verbatim, so prefer it when a password contains reserved characters.

  Credentials never go on Chrome's command line, so a URL with a path, query or
  fragment (usually an unencoded `/`, `?` or `#` in the password) and a keyword or
  map `:server` containing `@` are rejected with `{:error, {:invalid_proxy, _}}`.

  In the keyword / map form, `:username` and `:password` go together: give both, or
  neither (absent, `nil` or `""`) for an open proxy. Only one of them returns
  `{:error, {:invalid_proxy, :incomplete_credentials}}`, and one that isn't a string
  `{:error, {:invalid_proxy, {:invalid_credentials, :username | :password}}}`, rather
  than launching through the proxy without auth. Neither error echoes the values.
  An empty password with a username (a proxy that takes an API key as the username) is
  not supported: it counts as half a login and returns `:incomplete_credentials`.

  See the `:proxy` option on `CDPEx.launch/1`.
  """

  @typedoc """
  A parsed proxy: the `scheme://host:port` value for Chrome's `--proxy-server`
  (userinfo stripped), plus optional credentials (`nil` for an open proxy).
  """
  @type t :: %{server: String.t(), username: String.t() | nil, password: String.t() | nil}

  @doc """
  Parses a `:proxy` value into `{:ok, t}` or `{:error, {:invalid_proxy, reason}}`.
  """
  @spec parse(term()) :: {:ok, t()} | {:error, {:invalid_proxy, term()}}
  def parse(url) when is_binary(url), do: parse_url(url)

  def parse(opts) when is_list(opts) do
    if Keyword.keyword?(opts),
      do: parse_opts(Map.new(opts)),
      else: {:error, {:invalid_proxy, {:unsupported, :list}}}
  end

  def parse(%{} = opts), do: parse_opts(opts)
  # Only the type: the value may be a credentialed URL in an unsupported form.
  def parse(other), do: {:error, {:invalid_proxy, {:unsupported, type_tag(other)}}}

  @doc "The `--proxy-server=…` Chrome flag for a parsed proxy."
  @spec to_arg(t()) :: String.t()
  def to_arg(%{server: server}), do: "--proxy-server=#{server}"

  @doc """
  Credentials (`%{username, password}`) when the proxy needs auth, else `nil`.

  Both parts must be present and non-empty. The keyword / map form rejects a missing
  half at `parse/1`; in the URL form (`"http://user@host:8080"`) it is treated as no
  auth (the proxy is used unauthenticated).
  """
  @spec credentials(t()) :: %{username: String.t(), password: String.t()} | nil
  def credentials(%{username: u, password: p}) when is_binary(u) and is_binary(p),
    do: %{username: u, password: p}

  def credentials(_), do: nil

  defp parse_url(url) do
    case URI.parse(url) do
      # A path, query or fragment means the URL is a misparse: an unencoded "/", "?" or
      # "#" in the password ends the authority early, leaving part of it as host:port.
      %URI{scheme: scheme, host: host, port: port, path: path, query: nil, fragment: nil} = uri
      when is_binary(scheme) and is_binary(host) and host != "" and is_integer(port) and
             path in [nil, "", "/"] ->
        {user, pass} = split_userinfo(uri.userinfo)

        {:ok,
         %{server: "#{scheme}://#{host_for_server(host)}:#{port}", username: user, password: pass}}

      _ ->
        # Never echo the URL: a malformed one can hold its password anywhere, and this
        # error surfaces from launch/1 and its telemetry, which callers routinely log.
        {:error, {:invalid_proxy, {:malformed_url, :redacted}}}
    end
  end

  defp parse_opts(%{server: server} = opts) when is_binary(server) and server != "" do
    # Userinfo in :server would reach Chrome's command line (and `ps`) via --proxy-server.
    if String.contains?(server, "@") do
      {:error, {:invalid_proxy, :userinfo_in_server}}
    else
      server = if String.contains?(server, "://"), do: server, else: "#{scheme(opts)}://#{server}"

      with {:ok, username, password} <- opts_credentials(opts) do
        {:ok, %{server: server, username: username, password: password}}
      end
    end
  end

  # Echo only the keys, never the values — opts may carry :password.
  defp parse_opts(opts), do: {:error, {:invalid_proxy, {:missing_server, Map.keys(opts)}}}

  # Half a login, or a non-string one, used to launch through the proxy without auth.
  # The errors name the field, never its value.
  defp opts_credentials(opts) do
    with {:ok, username} <- opts_credential(opts, :username),
         {:ok, password} <- opts_credential(opts, :password) do
      if is_nil(username) == is_nil(password),
        do: {:ok, username, password},
        else: {:error, {:invalid_proxy, :incomplete_credentials}}
    end
  end

  defp opts_credential(opts, key) do
    case Map.get(opts, key) do
      value when is_nil(value) or is_binary(value) -> {:ok, blank_to_nil(value)}
      _other -> {:error, {:invalid_proxy, {:invalid_credentials, key}}}
    end
  end

  @doc false
  # The kind of a value, for an error that must not echo it.
  @spec type_tag(term()) :: :atom | :number | :tuple | :function | :map | :list | :other
  def type_tag(value) when is_atom(value), do: :atom
  def type_tag(value) when is_number(value), do: :number
  def type_tag(value) when is_tuple(value), do: :tuple
  def type_tag(value) when is_function(value), do: :function
  def type_tag(value) when is_map(value), do: :map
  def type_tag(value) when is_list(value), do: :list
  def type_tag(_value), do: :other

  defp scheme(opts), do: Map.get(opts, :scheme, "http")

  # URI strips the brackets from an IPv6 literal (host: "::1"); re-wrap so the rebuilt
  # `host:port` stays unambiguous for Chrome (`[::1]:8080`, not `::1:8080`).
  defp host_for_server(host) do
    if String.contains?(host, ":"), do: "[#{host}]", else: host
  end

  # URI keeps userinfo encoded; decode the parts so a percent-encoded password round-trips.
  # An empty user/password is treated as absent (nil) so credentials/1 reads it as no auth.
  defp split_userinfo(nil), do: {nil, nil}

  defp split_userinfo(info) do
    case String.split(info, ":", parts: 2) do
      [user, pass] -> {blank_to_nil(URI.decode(user)), blank_to_nil(URI.decode(pass))}
      [user] -> {blank_to_nil(URI.decode(user)), nil}
    end
  end

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value
end
