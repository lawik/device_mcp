defmodule Mix.Tasks.DeviceMcp do
  @moduledoc """
  Starts the DeviceMCP server connected to a device.

  ## Examples

      mix device_mcp /dev/ttyUSB0
      mix device_mcp device.local --user root
      mix device_mcp --serial /dev/ttyACM0 --speed 9600
      mix device_mcp --ssh 192.168.1.100 --port 4000

  See `DeviceMCP.CLI` for all options.
  """

  use Mix.Task

  @shortdoc "Start DeviceMCP server connected to a device"

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.start")
    DeviceMCP.CLI.run(args)
    DeviceMCP.CLI.repl()
  end
end
