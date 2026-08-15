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
  @default_uart "ttyS1"
  @default_check_timeout 10_000
  @default_shutdown_timeout 15_000
  @default_max_log_lines 100
  @max_timeout_ms 86_400_000
  @max_log_lines_cap 10_000
  @max_line_bytes 8_192
  @max_check_output_bytes 65_536

  @type check_result :: %{
          output: String.t(),
          rfkill_soft: 0 | 1 | nil
        }

  @type status :: %{
          state: :attaching | :ready,
          script_path: String.t(),
          os_pid: pos_integer() | nil,
          hci_controller: String.t() | nil,
          uptime_ms: non_neg_integer(),
          recent_logs: [String.t()]
        }

  @doc """
  Runs `orangepi-bluetooth check` to verify prerequisites without modifying hardware state.

  Runs the check in an isolated linked task process so stray port messages cannot leak
  into the caller's mailbox and caps output accumulation at 64 KiB.

  ## Options
    * `:script_path` - helper executable path (default `"/usr/sbin/orangepi-bluetooth"`)
    * `:timeout` - command timeout in milliseconds (`1..86_400_000`, default `10_000`)
    * `:max_output_bytes` - maximum output bytes to capture (default `65_536`)
  """
  @spec check(keyword()) ::
          {:ok, check_result()}
          | {:error,
             :enoent
             | :eacces
             | :invalid_argument
             | :timeout
             | :output_too_large
             | %{exit_status: integer(), output: String.t()}}
  def check(opts \\ []) when is_list(opts) do
    script = Keyword.get(opts, :script_path, @default_script)
    timeout = Keyword.get(opts, :timeout, @default_check_timeout)
    max_bytes = Keyword.get(opts, :max_output_bytes, @max_check_output_bytes)

    with :ok <- validate_timeout(timeout, 1),
         :ok <- validate_positive_int(max_bytes, 1_048_576),
         :ok <- Sysfs.executable_regular_file?(script) do
      run_isolated_check(script, timeout, max_bytes)
    end
  end

  @doc """
  Scans `/sys/class/bluetooth/hci*` and returns the HCI controller attached to the
  configured UART (default `"ttyS1"`), or `nil` if none is attached.

  ## Options
    * `:sysfs_root` - override `/sys` root directory
    * `:uart` - UART device segment name (default `"ttyS1"`)
  """
  @spec hci_controller(keyword()) :: String.t() | nil
  def hci_controller(opts \\ []) when is_list(opts) do
    sysfs_root = Path.expand(Sysfs.sysfs_root(opts))
    uart = Keyword.get(opts, :uart, @default_uart)

    if Sysfs.valid_segment?(uart) do
      dir = Path.join([sysfs_root, "class", "bluetooth"])

      dir
      |> Sysfs.list_indexed("hci")
      |> Enum.find_value(fn entry ->
        resolved = Sysfs.resolve_real_path(entry)
        rel = Path.relative_to(resolved, sysfs_root)
        segments = Path.split(rel)

        if rel != resolved and uart in segments do
          Path.basename(entry)
        end
      end)
    else
      nil
    end
  end

  @doc """
  Returns `true` if the supervised Bluetooth UART has an attached HCI controller.
  """
  @spec ready?(GenServer.server()) :: boolean()
  def ready?(server \\ __MODULE__) do
    case status(server) do
      %{hci_controller: ctrl} when is_binary(ctrl) -> true
      _ -> false
    end
  end

  @doc """
  Waits until the Bluetooth HCI controller attaches or `timeout` milliseconds elapse.
  """
  @spec await_ready(GenServer.server(), pos_integer(), pos_integer()) ::
          {:ok, String.t()} | {:error, :timeout | :invalid_argument}
  def await_ready(server \\ __MODULE__, timeout \\ 10_000, poll_interval \\ 100)

  def await_ready(server, timeout, poll_interval)
      when is_integer(timeout) and timeout > 0 and timeout <= @max_timeout_ms and
             is_integer(poll_interval) and poll_interval > 0 do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_await_ready(server, deadline, poll_interval)
  end

  def await_ready(_, _, _), do: {:error, :invalid_argument}

  @doc """
  Returns a child specification with a shutdown budget covering the helper's
  15-second graceful detach window.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts \\ []) when is_list(opts) do
    shutdown_timeout =
      case Keyword.get(opts, :shutdown_timeout, @default_shutdown_timeout) do
        n when is_integer(n) and n >= 0 and n <= @max_timeout_ms -> n
        other -> raise ArgumentError, "invalid :shutdown_timeout: #{inspect(other)}"
      end

    id =
      case Keyword.get(opts, :name) do
        nil -> __MODULE__
        name -> name
      end

    %{
      id: id,
      start: {__MODULE__, :start_link, [opts]},
      restart: Keyword.get(opts, :restart, :permanent),
      shutdown: shutdown_timeout + 5_000,
      type: :worker
    }
  end

  @doc """
  Starts and links the Bluetooth helper GenServer.

  ## Options
    * `:name` - GenServer registration name (default `OrangePiZero3W.Bluetooth`,
      pass `nil` for unnamed process)
    * `:script_path` - helper executable path (default `"/usr/sbin/orangepi-bluetooth"`)
    * `:sysfs_root` - override `/sys` root directory
    * `:uart` - UART device segment name (default `"ttyS1"`)
    * `:shutdown_timeout` - milliseconds to wait after `SIGTERM` before `SIGKILL`
      (`0..86_400_000`, default `15_000`)
    * `:max_log_lines` - bounded recent output ring size (`1..10_000`, default `100`)
    * `:log_level` - optional `Logger` level (`:debug`, `:info`, `:warning`, or `false`,
      default `false`)
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) when is_list(opts) do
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
    log_level = Keyword.get(opts, :log_level, false)
    uart = Keyword.get(opts, :uart, @default_uart)

    with :ok <- validate_timeout(shutdown_timeout, 0),
         :ok <- validate_positive_int(max_log_lines, @max_log_lines_cap),
         :ok <- validate_log_level(log_level),
         true <- Sysfs.valid_segment?(uart),
         sysfs_root = Sysfs.sysfs_root(opts),
         :ok <- Sysfs.executable_regular_file?(script) do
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
         uart: uart,
         shutdown_timeout: shutdown_timeout,
         max_log_lines: max_log_lines,
         log_level: log_level,
         started_at: System.monotonic_time(:millisecond),
         logs: :queue.new(),
         log_count: 0,
         line_buf: ""
       }}
    else
      false -> {:stop, :invalid_argument}
      {:error, reason} -> {:stop, {reason, script}}
    end
  end

  @impl true
  def handle_call(:status, _from, state) do
    now = System.monotonic_time(:millisecond)
    hci = hci_controller(sysfs_root: state.sysfs_root, uart: state.uart)

    reply = %{
      state: if(is_binary(hci), do: :ready, else: :attaching),
      script_path: state.script_path,
      os_pid: state.os_pid,
      hci_controller: hci,
      uptime_ms: max(0, now - state.started_at),
      recent_logs: :queue.to_list(state.logs)
    }

    {:reply, reply, state}
  end

  @impl true
  def handle_info({port, {:data, {:eol, chunk}}}, %{port: port} = state) do
    line = clamp_line(state.line_buf <> chunk)
    state = %{state | line_buf: ""} |> append_log(line)
    maybe_emit_log(state.log_level, line)
    {:noreply, state}
  end

  def handle_info({port, {:data, {:noeol, chunk}}}, %{port: port} = state) do
    buf =
      if byte_size(state.line_buf) < @max_line_bytes do
        clamp_line(state.line_buf <> chunk)
      else
        state.line_buf
      end

    {:noreply, %{state | line_buf: buf}}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    state = flush_line_buf(state)
    tail = state.logs |> :queue.to_list() |> Enum.take(-5) |> Enum.join(" | ")

    Logger.warning(
      "OrangePiZero3W.Bluetooth helper exited with status #{status}" <>
        if(tail == "", do: "", else: " (recent: #{tail})")
    )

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

  defp do_await_ready(server, deadline, poll_interval) do
    case status(server) do
      %{hci_controller: ctrl} when is_binary(ctrl) ->
        {:ok, ctrl}

      _ ->
        remaining = deadline - System.monotonic_time(:millisecond)

        if remaining <= 0 do
          {:error, :timeout}
        else
          Process.sleep(min(poll_interval, remaining))
          do_await_ready(server, deadline, poll_interval)
        end
    end
  end

  defp run_isolated_check(script, timeout, max_bytes) do
    parent = self()
    ref = make_ref()

    {pid, mon} =
      spawn_monitor(fn ->
        Process.flag(:trap_exit, true)
        result = do_check(script, timeout, max_bytes)
        send(parent, {ref, result})
      end)

    receive do
      {^ref, result} ->
        Process.demonitor(mon, [:flush])
        result

      {:DOWN, ^mon, :process, ^pid, _reason} ->
        {:error, :timeout}
    after
      timeout + 2_000 ->
        Process.exit(pid, :kill)
        Process.demonitor(mon, [:flush])
        {:error, :timeout}
    end
  end

  defp do_check(script, timeout, max_bytes) do
    port =
      Port.open({:spawn_executable, script}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["check"]
      ])

    os_pid = port_os_pid(port)
    deadline = System.monotonic_time(:millisecond) + timeout

    try do
      collect_check_output(port, os_pid, deadline, max_bytes, 0, [])
    after
      graceful_stop_port(port, os_pid, 500)
    end
  end

  defp collect_check_output(port, os_pid, deadline, max_bytes, acc_bytes, chunks) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      graceful_stop_port(port, os_pid, 1_000)
      {:error, :timeout}
    else
      receive do
        {^port, {:data, data}} ->
          new_bytes = acc_bytes + byte_size(data)

          if new_bytes > max_bytes do
            graceful_stop_port(port, os_pid, 500)
            {:error, :output_too_large}
          else
            collect_check_output(port, os_pid, deadline, max_bytes, new_bytes, [
              data | chunks
            ])
          end

        {^port, {:exit_status, 0}} ->
          output = chunks |> Enum.reverse() |> IO.iodata_to_binary() |> String.trim()
          {:ok, %{output: output, rfkill_soft: parse_rfkill_soft(output)}}

        {^port, {:exit_status, status}} ->
          output = chunks |> Enum.reverse() |> IO.iodata_to_binary() |> String.trim()
          {:error, %{exit_status: status, output: output}}

        {:EXIT, ^port, _reason} ->
          output = chunks |> Enum.reverse() |> IO.iodata_to_binary() |> String.trim()
          {:error, %{exit_status: -1, output: output}}
      after
        remaining ->
          graceful_stop_port(port, os_pid, 1_000)
          {:error, :timeout}
      end
    end
  end

  defp graceful_stop_port(port, os_pid, timeout) do
    cond do
      already_exited?(port) ->
        safe_close_port(port)

      is_integer(os_pid) and os_pid > 0 ->
        # Send SIGTERM to the helper itself so its cleanup trap runs cleanly.
        send_signal(os_pid, "TERM")
        deadline = System.monotonic_time(:millisecond) + timeout

        case await_port_exit(port, deadline) do
          :exited ->
            safe_close_port(port)

          :timeout ->
            if not already_exited?(port) do
              # Snapshot direct child PIDs (such as hciattach) before killing the helper
              # so a forced SIGKILL cannot leave an orphaned child holding /dev/ttyS1.
              children = child_pids(os_pid)
              send_signal(os_pid, "KILL")
              Enum.each(children, &send_signal(&1, "KILL"))
              _ = await_port_exit(port, System.monotonic_time(:millisecond) + 500)
            end

            safe_close_port(port)
        end

      true ->
        safe_close_port(port)
    end
  end

  defp already_exited?(port) do
    if Port.info(port) == nil do
      true
    else
      receive do
        {^port, {:exit_status, _}} -> true
        {:EXIT, ^port, _} -> true
      after
        0 -> false
      end
    end
  end

  defp await_port_exit(port, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      if already_exited?(port), do: :exited, else: :timeout
    else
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
  end

  defp child_pids(os_pid) when is_integer(os_pid) and os_pid > 0 do
    case :os.type() do
      {:unix, :linux} ->
        Path.wildcard("/proc/#{os_pid}/task/*/children")
        |> Enum.flat_map(fn path ->
          case Sysfs.read_int_list(path) do
            {:ok, pids} -> Enum.filter(pids, &(&1 > 0))
            _ -> []
          end
        end)
        |> Enum.uniq()

      _ ->
        []
    end
  end

  defp find_kill do
    Enum.find(["/bin/kill", "/usr/bin/kill"], fn p ->
      Sysfs.executable_regular_file?(p) == :ok
    end)
  end

  defp send_signal(os_pid, signal)
       when is_integer(os_pid) and os_pid > 0 and signal in ["TERM", "KILL"] do
    case find_kill() do
      nil ->
        :ok

      kill_bin ->
        try do
          _ =
            System.cmd(kill_bin, ["-" <> signal, Integer.to_string(os_pid)],
              stderr_to_stdout: true
            )

          :ok
        rescue
          _ -> :ok
        end
    end
  end

  defp parse_rfkill_soft(output) do
    case Regex.run(~r/rfkill soft=([01])/, output) do
      [_, "0"] -> 0
      [_, "1"] -> 1
      _ -> nil
    end
  end

  defp clamp_line(str) when byte_size(str) <= @max_line_bytes, do: str
  defp clamp_line(str), do: binary_part(str, 0, @max_line_bytes)

  defp flush_line_buf(%{line_buf: ""} = state), do: state

  defp flush_line_buf(%{line_buf: buf} = state) do
    %{state | line_buf: ""} |> append_log(clamp_line(buf))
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

  defp maybe_emit_log(false, _line), do: :ok
  defp maybe_emit_log(level, line), do: Logger.log(level, "orangepi-bluetooth: #{line}")

  defp port_os_pid(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} when is_integer(pid) and pid > 0 -> pid
      _ -> nil
    end
  end

  defp safe_close_port(port) do
    if Port.info(port) != nil do
      Port.close(port)
    end
  rescue
    ArgumentError -> :ok
  end

  defp validate_timeout(val, min_val)
       when is_integer(val) and val >= min_val and val <= @max_timeout_ms,
       do: :ok

  defp validate_timeout(_, _), do: {:error, :invalid_argument}

  defp validate_positive_int(val, max_val)
       when is_integer(val) and val >= 1 and val <= max_val,
       do: :ok

  defp validate_positive_int(_, _), do: {:error, :invalid_argument}

  defp validate_log_level(level) when level in [false, :debug, :info, :warning], do: :ok
  defp validate_log_level(_), do: {:error, :invalid_argument}
end
