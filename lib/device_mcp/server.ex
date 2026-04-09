defmodule DeviceMCP.Server do
  @moduledoc """
  MCP Server for interacting with embedded devices.

  Exposes tools for running commands on connected devices
  via serial (UART) or SSH connections.
  """

  use EMCP.Server,
    name: "device-mcp",
    version: "0.1.0",
    tools: [
      DeviceMCP.Tools.DeviceEval,
      DeviceMCP.Tools.DeviceEvalOutput
    ]
end
