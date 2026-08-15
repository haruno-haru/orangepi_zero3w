defmodule OrangePiZero3W do
  @moduledoc """
  Board companion library for the Orange Pi Zero 3W (Allwinner A733 / `sun60iw2p1`).

  Provides standalone Elixir interfaces for board-specific hardware on both
  standard Linux distributions and Nerves targets without hard runtime coupling
  to any distribution framework:

    * `OrangePiZero3W.HDRProfile` - `Phosphor.DriverProfile` for Allwinner `sunxi-drm`
      HDR10, SDR-to-HDR10, HLG, and CRTC picture controls
    * `OrangePiZero3W.Bluetooth` - OTP GenServer supervising `/usr/sbin/orangepi-bluetooth`
      with graceful `SIGTERM` UART detach
    * `OrangePiZero3W.Thermal` - on-die thermal zones (`cpu_big`, `cpu_little`, `gpu`,
      `npu`, `ddr`) and cooling devices
    * `OrangePiZero3W.Fan` - dynamic `pwmfan` hwmon and cooling-step control
    * `OrangePiZero3W.CPU` - big.LITTLE (`:little` Cortex-A55 / `:big` Cortex-A76)
      cpufreq inspection and governor/limit control
    * `OrangePiZero3W.LED` - `/sys/class/leds/status_led` brightness and trigger control
    * `OrangePiZero3W.Power` - USB-C PD (`tcpm_source_psy_*`) telemetry
    * `OrangePiZero3W.Board` - device-tree identity, memory, kernel, and RTC info
  """

  alias OrangePiZero3W.{Bluetooth, Board, CPU, Fan, LED, Power, Thermal}

  @doc """
  Returns `true` if running on an Orange Pi Zero 3W.

  Delegates to `OrangePiZero3W.Board.present?/1`.
  """
  @spec present?(keyword()) :: boolean()
  def present?(opts \\ []), do: Board.present?(opts)

  @doc """
  Collects a fault-tolerant snapshot across all hardware subsystems.

  Optional hardware subsystems (`:fan`, `:led`, `:power`) return `{:ok, value}` or
  `{:error, reason}`; collection subsystems (`:thermals`, `:cpu`) return lists;
  `:hci_controller` returns the attached HCI controller name or `nil`.

  ## Options
    * `:sysfs_root` - override `/sys` root directory
    * `:proc_root` - override `/proc` root directory
    * `:led` - status LED name to inspect (default `"status_led"`)
  """
  @spec summary(keyword()) :: map()
  def summary(opts \\ []) when is_list(opts) do
    led_name = Keyword.get(opts, :led, "status_led")
    {:ok, board} = Board.info(opts)
    {:ok, thermals} = Thermal.zones(opts)
    {:ok, clusters} = CPU.clusters(opts)

    %{
      present: Board.matches?(board),
      board: board,
      thermals: thermals,
      fan: Fan.status(opts),
      cpu: clusters,
      led: LED.info(led_name, opts),
      power: Power.usb_pd(opts),
      hci_controller: Bluetooth.hci_controller(opts)
    }
  end

  @doc """
  Returns a supervisor child spec for optional board daemons.

  ## Options
    * `:bluetooth` - `true` or keyword options forwarded to `OrangePiZero3W.Bluetooth`
      (default `false`)
    * `:name` - supervisor name (default `OrangePiZero3W.Supervisor`)
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts \\ []) when is_list(opts) do
    id =
      case Keyword.get(opts, :name) do
        nil -> OrangePiZero3W.Supervisor
        name -> name
      end

    %{
      id: id,
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor
    }
  end

  @doc """
  Starts a supervisor managing configured board daemons (such as Bluetooth).
  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    children =
      case Keyword.get(opts, :bluetooth, false) do
        false ->
          []

        nil ->
          []

        true ->
          [Bluetooth]

        bt_opts when is_list(bt_opts) ->
          [{Bluetooth, bt_opts}]

        other ->
          raise ArgumentError,
                "invalid :bluetooth option (expected boolean or keyword list), got: #{inspect(other)}"
      end

    sup_opts =
      case Keyword.fetch(opts, :name) do
        {:ok, nil} -> [strategy: :one_for_one]
        {:ok, name} -> [strategy: :one_for_one, name: name]
        :error -> [strategy: :one_for_one, name: OrangePiZero3W.Supervisor]
      end

    Supervisor.start_link(children, sup_opts)
  end
end
