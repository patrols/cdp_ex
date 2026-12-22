defmodule CDPEx.Secret do
  @moduledoc false

  # Credentials are held as a closure: a fun's captured values are never printed, so
  # they stay out of crash reports, :sys.get_status/1 and :sys.get_state/1. This hides
  # them from formatters only; :erlang.fun_info(f, :env), an erl_crash.dump or f.()
  # still reveal them. A stored fun stays callable only while this module's code is
  # unchanged (hot-loading a changed version twice makes it a badfun), so keep it trivial.

  @type t(value) :: (-> value)

  @spec hide(value) :: t(value) when value: term()
  def hide(value), do: fn -> value end
end
