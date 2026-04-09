defmodule DeviceMCP.Tools.DeviceEvalOutput do
  @moduledoc """
  Run a command on a connected embedded device and capture all output.

  Unlike `device_eval` which returns stdout only,
  this tool captures both stdout and stderr along with the exit code.
  """

  @behaviour EMCP.Tool

  @impl EMCP.Tool
  def name, do: "device_eval_output"

  @impl EMCP.Tool
  def description, do: "Run a command on the connected device and capture stdout, stderr, and exit code"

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
            DeviceMCP.Connection.UART.eval_output(command, timeout)

          :ssh ->
            DeviceMCP.Connection.SSH.eval_output(command, timeout)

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
