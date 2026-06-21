defmodule OrangePiZero3W.Bluetooth do
  @moduledoc """
  OTP supervisor-friendly controller for the Orange Pi Zero 3W AIC8800D80 Bluetooth UART helper.

  Supervises `/usr/sbin/orangepi-bluetooth run` (which manages the shared AIC8800D80
  SDIO/UART wake handshake, `rfkill`, `hci_uart` / `aic8800_btlpm` modules, and
  `hciattach -n -s 1500000 /dev/ttyS1 any 1500000 flow nosleep`) and performs a
  graceful `SIGTERM` shutdown so the helper can power off the HCI controller cleanly
  and release `BT_WAKE` before detaching the UART.

  Works on both standard Linux distributions and Nerves targets.
  """

  use GenServer
  require Logger

  alias OrangePiZero3W.Sysfs

  @default_script "/usr/sbin/orangepi-bluetooth"
  @default_check_timeout 10_000
  @default_shutdown_timeout 15_000
  @default_max_log_lines 100

  @type check_result :: %{
          output: String.t(),
          rfkill_soft: 0 | 1 | nil
        }

  @type status :: %{
          state: :running | :stopping,
          script_path: String.t(),
          os_pid: pos_integer() | nil,
          hci_controller: String.t() | nil,
          uptime_ms: non_neg_integer(),
          recent_logs: [String.t()]
        }

  @doc """
  Runs `orangepi-bluetooth check` to verify prerequisites without modifying hardware state.

  ## Options
    * `:script_path` - helper executable path (default `"/usr/sbin/orangepi-bluetooth"`)
    * `:timeout` - command timeout in milliseconds (default `10_000`)
  """
  @spec check(keyword()) ::
          {:ok, check_result()}
          | {:error, :enoent | :timeout | %{exit_status: integer(), output: String.t()}}
  def check(opts \\ []) do
    script = Keyword.get(opts, :script_path, @default_script)
    timeout = Keyword.get(opts, :timeout, @default_check_timeout)

    if not File.exists?(script) do
      {:error, :enoent}
    else
      port =
        Port.open({:spawn_executable, script}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          args: ["check"]
        ])

      os_pid = port_os_pid(port)
      deadline = System.monotonic_time(:millisecond) + timeout
      collect_check_output(port, os_pid, deadline, [])
    end
  end

  @doc """
  Scans `/sys/class/bluetooth/hci*` and returns the HCI controller attached to `ttyS1`
  (e.g. `"hci0"`), or `nil` if none is attached.

  ## Options
    * `:sysfs_root` - override `/sys` root directory
  """
  @spec hci_controller(keyword()) :: String.t() | nil
  def hci_controller(opts \\ []) do
    dir = Path.join([Sysfs.sysfs_root(opts), "class", "bluetooth"])

    dir
    |> Sysfs.list_matching("hci")
    |> Enum.find_value(fn entry ->
      base = Path.basename(entry)

      if Regex.match?(~r/^hci\d+$/, base) do
        target = resolve_symlink(entry)

        if String.contains?(target, "/ttyS1/") or String.ends_with?(target, "/ttyS1") do
          base
        end
      end
    end)
  end

  @doc """
  Returns a child specification with a 20-second shutdown budget so `orangepi-bluetooth`
  receives the full 15-second graceful detach window.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    shutdown_timeout = Keyword.get(opts, :shutdown_timeout, @default_shutdown_timeout)

    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      restart: Keyword.get(opts, :restart, :permanent),
      shutdown: shutdown_timeout + 5_000,
      type: :worker
    }
  end

  @doc """
  Starts and links the Bluetooth helper supervisor GenServer.

  ## Options
    * `:name` - GenServer registration name (default `OrangePiZero3W.Bluetooth`,
      pass `nil` for unnamed process)
    * `:script_path` - helper executable path (default `"/usr/sbin/orangepi-bluetooth"`)
    * `:sysfs_root` - override `/sys` root directory
    * `:shutdown_timeout` - milliseconds to wait after `SIGTERM` before `SIGKILL`
      (default `15_000`)
    * `:max_log_lines` - bounded recent output ring size (default `100`)
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    gen_opts =
      case Keyword.fetch(opts, :name) do
        {:ok, nil} -> []
        {:ok, name} -> [name: name]
        :error -> [name: __MODULE__]
      end

    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc """
  Returns live runtime status, OS PID, attached HCI controller, uptime, and recent logs.
  """
  @spec status(GenServer.server()) :: status()
  def status(server \\ __MODULE__) do
    GenServer.call(server, :status)
  end

  @doc """
  Gracefully stops the Bluetooth helper by sending `SIGTERM` and waiting for clean UART detach.
  """
  @spec stop(GenServer.server(), timeout()) :: :ok
  def stop(server \\ __MODULE__, timeout \\ 20_000) do
    GenServer.stop(server, :normal, timeout)
  end

  @impl true
  def init(opts) do
    script = Keyword.get(opts, :script_path, @default_script)
    shutdown_timeout = Keyword.get(opts, :shutdown_timeout, @default_shutdown_timeout)
    max_log_lines = Keyword.get(opts, :max_log_lines, @default_max_log_lines)
    sysfs_root = Sysfs.sysfs_root(opts)

    if not File.exists?(script) do
      {:stop, {:enoent, script}}
    else
      Process.flag(:trap_exit, true)

      port =
        Port.open({:spawn_executable, script}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          {:line, 4096},
          {:args, ["run"]}
        ])

      os_pid = port_os_pid(port)

      {:ok,
       %{
         port: port,
         os_pid: os_pid,
         script_path: script,
         sysfs_root: sysfs_root,
         shutdown_timeout: shutdown_timeout,
         max_log_lines: max(1, max_log_lines),
         started_at: System.monotonic_time(:millisecond),
         logs: :queue.new(),
         log_count: 0,
         line_buf: "",
         state: :running
       }}
    end
  end

  @impl true
  def handle_call(:status, _from, state) do
    now = System.monotonic_time(:millisecond)

    reply = %{
      state: state.state,
      script_path: state.script_path,
      os_pid: state.os_pid,
      hci_controller: hci_controller(sysfs_root: state.sysfs_root),
      uptime_ms: max(0, now - state.started_at),
      recent_logs: :queue.to_list(state.logs)
    }

    {:reply, reply, state}
  end

  @impl true
  def handle_info({port, {:data, {:eol, chunk}}}, %{port: port} = state) do
    line = state.line_buf <> chunk
    state = %{state | line_buf: ""} |> append_log(line)
    {:noreply, state}
  end

  def handle_info({port, {:data, {:noeol, chunk}}}, %{port: port} = state) do
    buf =
      if byte_size(state.line_buf) + byte_size(chunk) <= 8192 do
        state.line_buf <> chunk
      else
        state.line_buf
      end

    {:noreply, %{state | line_buf: buf}}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    state = flush_line_buf(state)
    Logger.warning("OrangePiZero3W.Bluetooth helper exited with status #{status}")
    {:stop, {:bluetooth_exited, status}, %{state | port: nil, os_pid: nil}}
  end

  def handle_info({:EXIT, port, reason}, %{port: port} = state) do
    {:stop, {:port_exit, reason}, %{state | port: nil, os_pid: nil}}
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, %{port: nil}), do: :ok

  def terminate(_reason, %{port: port, os_pid: os_pid, shutdown_timeout: timeout}) do
    graceful_stop_port(port, os_pid, timeout)
    :ok
  end

  defp graceful_stop_port(port, os_pid, timeout) do
    if is_integer(os_pid) and os_pid > 0 do
      send_signal(os_pid, "TERM")
      deadline = System.monotonic_time(:millisecond) + timeout

      case await_port_exit(port, deadline) do
        :exited ->
          :ok

        :timeout ->
          send_signal(os_pid, "KILL")
          _ = await_port_exit(port, System.monotonic_time(:millisecond) + 1_000)
          safe_close_port(port)
      end
    else
      safe_close_port(port)
    end
  end

  defp await_port_exit(port, deadline) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {^port, {:exit_status, _status}} ->
        :exited

      {^port, {:data, _}} ->
        await_port_exit(port, deadline)

      {:EXIT, ^port, _} ->
        :exited
    after
      remaining ->
        :timeout
    end
  end

  defp collect_check_output(port, os_pid, deadline, chunks) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {^port, {:data, data}} ->
        collect_check_output(port, os_pid, deadline, [data | chunks])

      {^port, {:exit_status, 0}} ->
        output = chunks |> Enum.reverse() |> IO.iodata_to_binary() |> String.trim()
        {:ok, %{output: output, rfkill_soft: parse_rfkill_soft(output)}}

      {^port, {:exit_status, status}} ->
        output = chunks |> Enum.reverse() |> IO.iodata_to_binary() |> String.trim()
        {:error, %{exit_status: status, output: output}}
    after
      remaining ->
        graceful_stop_port(port, os_pid, 1_000)
        {:error, :timeout}
    end
  end

  defp parse_rfkill_soft(output) do
    case Regex.run(~r/rfkill soft=([01])/, output) do
      [_, "0"] -> 0
      [_, "1"] -> 1
      _ -> nil
    end
  end

  defp flush_line_buf(%{line_buf: ""} = state), do: state

  defp flush_line_buf(%{line_buf: buf} = state) do
    %{state | line_buf: ""} |> append_log(buf)
  end

  defp append_log(state, line) do
    logs = :queue.in(line, state.logs)

    if state.log_count >= state.max_log_lines do
      {{:value, _}, trimmed} = :queue.out(logs)
      %{state | logs: trimmed}
    else
      %{state | logs: logs, log_count: state.log_count + 1}
    end
  end

  defp port_os_pid(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} when is_integer(pid) and pid > 0 -> pid
      _ -> nil
    end
  end

  defp send_signal(os_pid, signal)
       when is_integer(os_pid) and os_pid > 0 and signal in ["TERM", "KILL"] do
    kill_bin = System.find_executable("kill") || "/bin/kill"

    if File.exists?(kill_bin) do
      _ = System.cmd(kill_bin, ["-" <> signal, Integer.to_string(os_pid)], stderr_to_stdout: true)
    end

    :ok
  end

  defp safe_close_port(port) do
    if Port.info(port) != nil do
      Port.close(port)
    end
  rescue
    ArgumentError -> :ok
  end

  defp resolve_symlink(path) do
    case File.read_link(path) do
      {:ok, target} ->
        if Path.type(target) == :absolute do
          target
        else
          Path.expand(target, Path.dirname(path))
        end

      {:error, _} ->
        path
    end
  end
end
