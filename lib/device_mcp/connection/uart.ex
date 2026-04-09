defmodule DeviceMCP.Connection.UART do
  @moduledoc """
  Handles UART serial connection to an embedded device.

  Sends commands to the device's shell and captures output.
  Automatically reconnects if the serial port is unavailable or disconnected.
  """

  use GenServer

  require Logger

  @default_port "/dev/ttyUSB0"
  @default_speed 115_200
  @initial_retry_delay 1_000
  @max_retry_delay 30_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def eval(command, timeout \\ 15000) do
    GenServer.call(__MODULE__, {:eval, command, timeout}, timeout + 1000)
  end

  def eval_output(command, timeout \\ 15000) do
    GenServer.call(__MODULE__, {:eval_output, command, timeout}, timeout + 1000)
  end

  def attach_console(pid \\ self()) do
    GenServer.call(__MODULE__, {:attach_console, pid})
  end

  def detach_console do
    GenServer.call(__MODULE__, :detach_console)
  end

  def send_raw(data) do
    GenServer.cast(__MODULE__, {:send_raw, data})
  end

  @impl true
  def init(_opts) do
    state = %{
      uart: nil,
      connected: false,
      buffer: "",
      waiting: nil,
      console: nil,
      retry_delay: @initial_retry_delay
    }

    {:ok, connect(state)}
  end

  defp connect(state) do
    config = Application.get_env(:device_mcp, :connection, [])

    port = Keyword.get(config, :port, @default_port)
    speed = Keyword.get(config, :speed, @default_speed)

    # Start a new UART process if we don't have one
    uart =
      case state.uart do
        nil ->
          {:ok, pid} = Circuits.UART.start_link()
          pid

        existing ->
          # Close any existing connection before reconnecting
          Circuits.UART.close(existing)
          existing
      end

    case Circuits.UART.open(uart, port, speed: speed, active: true) do
      :ok ->
        Logger.info("UART connection opened on #{port}")
        %{state | uart: uart, connected: true, retry_delay: @initial_retry_delay}

      {:error, reason} ->
        Logger.error("Failed to open UART on #{port}: #{inspect(reason)}")
        schedule_reconnect(state)
        %{state | uart: uart, connected: false}
    end
  end

  defp schedule_reconnect(state) do
    Logger.info("Scheduling UART reconnection in #{state.retry_delay}ms")
    Process.send_after(self(), :reconnect, state.retry_delay)
  end

  defp next_retry_delay(current) do
    min(current * 2, @max_retry_delay)
  end

  @impl true
  def handle_call({:attach_console, pid}, _from, state) do
    ref = Process.monitor(pid)
    {:reply, :ok, %{state | console: {pid, ref}}}
  end

  def handle_call(:detach_console, _from, %{console: {_pid, ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:reply, :ok, %{state | console: nil}}
  end

  def handle_call(:detach_console, _from, state) do
    {:reply, :ok, state}
  end

  @impl true
  def handle_call({:eval, _command, _timeout}, _from, %{connected: false} = state) do
    {:reply, {:error, "Device not connected (reconnecting...)"}, state}
  end

  def handle_call({:eval, command, timeout}, from, state) do
    marker = generate_marker()

    wrapped = "echo '#{marker}_START'\n#{command}\necho '#{marker}_END'\n"

    Circuits.UART.write(state.uart, wrapped)

    timer_ref = Process.send_after(self(), {:timeout, from}, timeout)

    {:noreply, %{state | waiting: {from, marker, timer_ref, ""}}}
  end

  def handle_call({:eval_output, _command, _timeout}, _from, %{connected: false} = state) do
    {:reply, {:error, "Device not connected (reconnecting...)"}, state}
  end

  def handle_call({:eval_output, command, timeout}, from, state) do
    marker = generate_marker()

    wrapped =
      "echo '#{marker}_START'\n" <>
        "echo 'OUTPUT:'\n" <>
        "#{command} 2>&1\n" <>
        "__mcp_rc=$?\n" <>
        "echo 'RESULT:'\n" <>
        "echo \"Exit code: $__mcp_rc\"\n" <>
        "echo '#{marker}_END'\n"

    Circuits.UART.write(state.uart, wrapped)

    timer_ref = Process.send_after(self(), {:timeout, from}, timeout)

    {:noreply, %{state | waiting: {from, marker, timer_ref, ""}}}
  end

  @impl true
  def handle_cast({:send_raw, _data}, %{connected: false} = state) do
    {:noreply, state}
  end

  def handle_cast({:send_raw, data}, state) do
    Circuits.UART.write(state.uart, data)
    {:noreply, state}
  end

  @impl true
  def handle_info({:circuits_uart, _port, {:error, reason}}, state) do
    Logger.error("UART error: #{inspect(reason)}")

    if state.waiting do
      {from, _marker, timer_ref, _acc} = state.waiting
      Process.cancel_timer(timer_ref)
      GenServer.reply(from, {:error, "UART connection error: #{inspect(reason)}"})
    end

    if state.console do
      {pid, _ref} = state.console
      send(pid, {:console_data, "\r\n--- UART connection lost, reconnecting... ---\r\n"})
    end

    new_state = %{
      state
      | connected: false,
        waiting: nil,
        retry_delay: next_retry_delay(state.retry_delay)
    }

    schedule_reconnect(new_state)
    {:noreply, new_state}
  end

  def handle_info({:circuits_uart, _port, data}, %{waiting: nil, console: nil} = state) do
    DeviceMCP.History.push(data)
    {:noreply, state}
  end

  def handle_info({:circuits_uart, _port, data}, %{waiting: nil, console: {pid, _ref}} = state) do
    DeviceMCP.History.push(data)
    send(pid, {:console_data, data})
    {:noreply, state}
  end

  def handle_info(
        {:circuits_uart, _port, data},
        %{waiting: {from, marker, timer_ref, acc}} = state
      ) do
    DeviceMCP.History.push(data)
    new_acc = acc <> data

    start_marker = "#{marker}_START"
    end_marker = "#{marker}_END"

    new_acc =
      if String.contains?(new_acc, start_marker) do
        [_, rest] = String.split(new_acc, start_marker, parts: 2)
        # Strip the newline after the start marker
        String.replace_leading(rest, "\r\n", "")
        |> String.replace_leading("\r", "")
        |> String.replace_leading("\n", "")
      else
        new_acc
      end

    if String.contains?(new_acc, end_marker) do
      [result | _] = String.split(new_acc, end_marker)
      # Trim trailing whitespace/newline before end marker echo
      result = String.trim_trailing(result)
      Process.cancel_timer(timer_ref)
      GenServer.reply(from, {:ok, result})
      {:noreply, %{state | waiting: nil}}
    else
      {:noreply, %{state | waiting: {from, marker, timer_ref, new_acc}}}
    end
  end

  def handle_info(:reconnect, %{connected: false} = state) do
    Logger.info("Attempting UART reconnection...")
    new_state = connect(state)

    if new_state.connected and new_state.console do
      {pid, _ref} = new_state.console
      send(pid, {:console_data, "\r\n--- UART reconnected ---\r\n"})
    end

    {:noreply, new_state}
  end

  def handle_info(:reconnect, state) do
    # Already connected, ignore
    {:noreply, state}
  end

  def handle_info({:timeout, from}, state) do
    GenServer.reply(from, {:error, "Timeout waiting for device response"})
    {:noreply, %{state | waiting: nil}}
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, %{console: {pid, ref}} = state) do
    {:noreply, %{state | console: nil}}
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    if state.uart do
      Circuits.UART.close(state.uart)
    end

    :ok
  end

  defp generate_marker do
    :crypto.strong_rand_bytes(8) |> Base.encode16()
  end
end
