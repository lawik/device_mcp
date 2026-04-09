defmodule DeviceMCP.Connection.SSH do
  @moduledoc """
  Handles SSH connection to an embedded device.

  Uses a Port to maintain an interactive SSH session and run commands.
  Automatically reconnects if the SSH connection drops (e.g. device reboot).
  """

  use GenServer

  require Logger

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

  def reconnect do
    GenServer.call(__MODULE__, :reconnect, 10_000)
  end

  @impl true
  def init(_opts) do
    state = %{
      port: nil,
      buffer: "",
      waiting: nil,
      console: nil,
      retry_delay: @initial_retry_delay
    }

    {:ok, connect(state)}
  end

  defp connect(state) do
    config = Application.get_env(:device_mcp, :connection, [])

    host = Keyword.fetch!(config, :host)
    user = Keyword.get(config, :user, "root")
    port = Keyword.get(config, :port, 22)

    ssh_args = [
      "-o",
      "StrictHostKeyChecking=no",
      "-o",
      "UserKnownHostsFile=/dev/null",
      "-o",
      "ServerAliveInterval=60",
      "-p",
      "#{port}",
      "-tt",
      "#{user}@#{host}"
    ]

    try do
      port_ref =
        Port.open({:spawn_executable, System.find_executable("ssh")}, [
          :binary,
          :exit_status,
          args: ssh_args
        ])

      Logger.info("SSH connection started to #{user}@#{host}:#{port}")
      %{state | port: port_ref, retry_delay: @initial_retry_delay}
    rescue
      e ->
        Logger.error("Failed to start SSH connection: #{inspect(e)}")
        schedule_reconnect(state)
        %{state | port: nil}
    end
  end

  defp schedule_reconnect(state) do
    Logger.info("Scheduling SSH reconnection in #{state.retry_delay}ms")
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

  def handle_call(:reconnect, _from, %{port: nil} = state) do
    new_state = connect(state)
    {:reply, if(new_state.port, do: :ok, else: {:error, "reconnect failed"}), new_state}
  end

  def handle_call(:reconnect, _from, state) do
    # Close existing port and reconnect
    Port.close(state.port)
    new_state = connect(%{state | port: nil})
    {:reply, if(new_state.port, do: :ok, else: {:error, "reconnect failed"}), new_state}
  end

  @impl true
  def handle_call({:eval, _command, _timeout}, _from, %{port: nil} = state) do
    {:reply, {:error, "Device not connected (reconnecting...)"}, state}
  end

  def handle_call({:eval, command, timeout}, from, state) do
    marker = generate_marker()

    wrapped = "echo '#{marker}_START'\n#{command}\necho '#{marker}_END'\n"

    Port.command(state.port, wrapped)

    timer_ref = Process.send_after(self(), {:timeout, from}, timeout)

    {:noreply, %{state | waiting: {from, marker, timer_ref, ""}}}
  end

  def handle_call({:eval_output, _command, _timeout}, _from, %{port: nil} = state) do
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

    Port.command(state.port, wrapped)

    timer_ref = Process.send_after(self(), {:timeout, from}, timeout)

    {:noreply, %{state | waiting: {from, marker, timer_ref, ""}}}
  end

  @impl true
  def handle_cast({:send_raw, _data}, %{port: nil} = state) do
    {:noreply, state}
  end

  def handle_cast({:send_raw, data}, state) do
    Port.command(state.port, data)
    {:noreply, state}
  end

  @impl true
  def handle_info({port, {:data, data}}, %{port: port, waiting: nil, console: nil} = state) do
    DeviceMCP.History.push(data)
    {:noreply, state}
  end

  def handle_info(
        {port, {:data, data}},
        %{port: port, waiting: nil, console: {pid, _ref}} = state
      ) do
    DeviceMCP.History.push(data)
    send(pid, {:console_data, data})
    {:noreply, state}
  end

  def handle_info(
        {port, {:data, data}},
        %{port: port, waiting: {from, marker, timer_ref, acc}} = state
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

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    Logger.error("SSH process exited with status: #{status}")

    if state.waiting do
      {from, _marker, timer_ref, _acc} = state.waiting
      Process.cancel_timer(timer_ref)
      GenServer.reply(from, {:error, "SSH connection closed unexpectedly"})
    end

    # Notify console of disconnection
    if state.console do
      {pid, _ref} = state.console
      send(pid, {:console_data, "\r\n--- SSH connection lost, reconnecting... ---\r\n"})
    end

    new_state = %{
      state
      | port: nil,
        waiting: nil,
        retry_delay: next_retry_delay(state.retry_delay)
    }

    schedule_reconnect(new_state)
    {:noreply, new_state}
  end

  def handle_info(:reconnect, %{port: nil} = state) do
    Logger.info("Attempting SSH reconnection...")
    new_state = connect(state)

    if new_state.port do
      # Notify console of reconnection
      if new_state.console do
        {pid, _ref} = new_state.console
        send(pid, {:console_data, "\r\n--- SSH reconnected ---\r\n"})
      end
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
    if state.port do
      Port.close(state.port)
    end

    :ok
  end

  defp generate_marker do
    :crypto.strong_rand_bytes(8) |> Base.encode16()
  end
end
