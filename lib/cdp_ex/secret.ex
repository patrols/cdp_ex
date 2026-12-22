defmodule CDPEx.Secret do
  @moduledoc false

  # Credentials are held as a closure: a fun's captured values are never printed, so
  # they stay out of crash reports, :sys.get_status/1 and :sys.get_state/1. The fun
  # lives in this module, not its callers, so hot-upgrading a caller can't leave a
  # long-lived process holding a fun into purged code.

  @type t(value) :: (-> value)

  @spec hide(value) :: t(value) when value: term()
  def hide(value), do: fn -> value end
end
