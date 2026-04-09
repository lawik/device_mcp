defmodule DeviceMCP.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    EMCP.SessionStore.ETS.init()

    config = Application.get_env(:device_mcp, :connection, [])

    children =
      if Keyword.has_key?(config, :type) do
        # Connection configured via config.exs — start everything
        connection_child =
          case Keyword.fetch!(config, :type) do
            :uart -> DeviceMCP.Connection.UART
            :ssh -> DeviceMCP.Connection.SSH
          end

        port = Application.get_env(:device_mcp, :port, 13000)

        [
          DeviceMCP.History,
          {Bandit, plug: DeviceMCP.Router, port: port},
          connection_child
        ]
      else
        # No config — CLI.run/1 will start children later
        []
      end

    opts = [strategy: :one_for_one, name: DeviceMCP.Supervisor]
    Supervisor.start_link(children, opts)
  end
end
