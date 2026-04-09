defmodule DeviceMCP.Tools.DeviceEval do
  @moduledoc """
  Run a command on a connected embedded device.

  The device must be connected via serial (UART) or SSH.
  Configure the connection in the application config.

  Returns the command output.
  """

  @behaviour EMCP.Tool

  @impl EMCP.Tool
  def name, do: "device_eval"

  @impl EMCP.Tool
  def description, do: "Run a command on the connected device and return the output"

  @impl EMCP.Tool
  def input_schema do
    %{
      type: :object,
      properties: %{
        command: %{type: :string, description: "Command to run on the device"},
        timeout: %{type: :integer, description: "Timeout in milliseconds (default: 15000)"}
      },
      required: [:command]
    }
  end

  @impl EMCP.Tool
  def call(_conn, args) do
    command = args["command"]
    timeout = args["timeout"] || 15000

    config = Application.get_env(:device_mcp, :connection, [])
    connection_type = Keyword.get(config, :type, :uart)

    result =
      try do
        case connection_type do
          :uart ->
            DeviceMCP.Connection.UART.eval(command, timeout)

          :ssh ->
            DeviceMCP.Connection.SSH.eval(command, timeout)

          other ->
            {:error, "Unknown connection type: #{inspect(other)}"}
        end
      catch
        :exit, {:noproc, _} ->
          {:error, "Device connection not available (process not running)"}

        :exit, reason ->
          {:error, "Device connection error: #{inspect(reason)}"}
      end

    case result do
      {:ok, output} ->
        EMCP.Tool.response([%{"type" => "text", "text" => output}])

      {:error, reason} ->
        EMCP.Tool.error(reason)
    end
  end
end
