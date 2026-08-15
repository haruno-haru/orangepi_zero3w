defmodule OrangePiZero3W.Fan do
  @moduledoc """
  PWM cooling fan control and telemetry for Orange Pi Zero 3W.

  Discovers the `"pwmfan"` hwmon device dynamically under `/sys/class/hwmon/hwmon*`
  and the matching `"pwm-fan"` thermal cooling device under `/sys/class/thermal/`
  rather than relying on fixed device indices.
  """

  alias OrangePiZero3W.{Sysfs, Thermal}

  @type mode :: :off | :manual | :automatic

  @type status :: %{
          hwmon: String.t(),
          pwm: 0..255,
          percent: float(),
          mode: mode() | integer() | nil,
          cooling_device: String.t() | nil,
          cooling_state: non_neg_integer() | nil,
          cooling_max_state: non_neg_integer() | nil
        }

  @doc """
  Reads current PWM duty cycle, mode, and thermal cooling state of the fan.

  ## Options
    * `:sysfs_root` - override `/sys` root directory
  """
  @spec status(keyword()) :: {:ok, status()} | {:error, term()}
  def status(opts \\ []) when is_list(opts) do
    with {:ok, {hwmon_id, hwmon_path, _}} <- find_pwmfan(opts),
         {:ok, pwm} <- Sysfs.read_integer(Path.join(hwmon_path, "pwm1")),
         true <- pwm >= 0 and pwm <= 255 do
      mode =
        case Sysfs.read_integer(Path.join(hwmon_path, "pwm1_enable")) do
          {:ok, 0} -> :off
          {:ok, 1} -> :manual
          {:ok, 2} -> :automatic
          {:ok, other} -> other
          {:error, _} -> nil
        end

      cooling = find_cooling_fan(opts)

      {:ok,
       %{
         hwmon: hwmon_id,
         pwm: pwm,
         percent: Float.round(pwm / 255.0 * 100.0, 1),
         mode: mode,
         cooling_device: cooling && cooling.id,
         cooling_state: cooling && cooling.cur_state,
         cooling_max_state: cooling && cooling.max_state
       }}
    else
      false -> {:error, :invalid_format}
      error -> error
    end
  end

  @doc """
  Sets the raw PWM duty cycle (`0..255`).

  ## Options
    * `:mode` - optional mode to apply before writing `pwm1` (e.g. `mode: :manual`)
    * `:sysfs_root` - override `/sys` root directory
  """
  @spec set_pwm(0..255, keyword()) :: :ok | {:error, term()}
  def set_pwm(pwm, opts \\ [])

  def set_pwm(pwm, opts) when is_integer(pwm) and pwm >= 0 and pwm <= 255 and is_list(opts) do
    with {:ok, {_id, hwmon_path, _}} <- find_pwmfan(opts),
         :ok <- maybe_apply_mode(hwmon_path, Keyword.get(opts, :mode)) do
      Sysfs.write_value(Path.join(hwmon_path, "pwm1"), pwm)
    end
  end

  def set_pwm(pwm, opts) when is_integer(pwm) and is_list(opts) do
    {:error, {:out_of_range, pwm, 0..255}}
  end

  def set_pwm(_, _opts), do: {:error, :invalid_argument}

  @doc """
  Sets the fan speed as a percentage (`0..100`).

  ## Options
    * `:mode` - optional mode to apply before writing `pwm1` (e.g. `mode: :manual`)
    * `:sysfs_root` - override `/sys` root directory
  """
  @spec set_percent(number(), keyword()) :: :ok | {:error, term()}
  def set_percent(percent, opts \\ [])

  def set_percent(percent, opts)
      when is_number(percent) and percent >= 0 and percent <= 100 and is_list(opts) do
    pwm = round(percent * 255 / 100)
    set_pwm(pwm, opts)
  end

  def set_percent(percent, opts) when is_number(percent) and is_list(opts) do
    {:error, {:out_of_range, percent, 0..100}}
  end

  def set_percent(_, _opts), do: {:error, :invalid_argument}

  @doc """
  Sets `pwm1_enable` mode (`:off`, `:manual`, or `:automatic`).
  """
  @spec set_mode(mode(), keyword()) :: :ok | {:error, term()}
  def set_mode(mode, opts \\ [])

  def set_mode(mode, opts) when mode in [:off, :manual, :automatic] and is_list(opts) do
    with {:ok, {_id, hwmon_path, _}} <- find_pwmfan(opts) do
      write_mode(hwmon_path, mode)
    end
  end

  def set_mode(_, _opts), do: {:error, :invalid_argument}

  @doc """
  Sets the thermal cooling device discrete speed step (`0..max_state`).
  """
  @spec set_cooling_state(non_neg_integer(), keyword()) :: :ok | {:error, term()}
  def set_cooling_state(state, opts \\ [])

  def set_cooling_state(state, opts) when is_integer(state) and state >= 0 and is_list(opts) do
    case find_cooling_fan(opts) do
      nil ->
        {:error, :enoent}

      %{id: id, max_state: max} when state <= max ->
        path = Path.join([Sysfs.sysfs_root(opts), "class", "thermal", id, "cur_state"])
        Sysfs.write_value(path, state)

      %{max_state: max} ->
        {:error, {:out_of_range, state, 0..max}}
    end
  end

  def set_cooling_state(_, _opts), do: {:error, :invalid_argument}

  defp maybe_apply_mode(_hwmon_path, nil), do: :ok

  defp maybe_apply_mode(hwmon_path, mode) when mode in [:off, :manual, :automatic],
    do: write_mode(hwmon_path, mode)

  defp maybe_apply_mode(_hwmon_path, _bad), do: {:error, :invalid_argument}

  defp write_mode(hwmon_path, mode) do
    raw =
      case mode do
        :off -> 0
        :manual -> 1
        :automatic -> 2
      end

    Sysfs.write_value(Path.join(hwmon_path, "pwm1_enable"), raw)
  end

  defp find_pwmfan(opts) do
    Sysfs.find_hwmon(opts, &(&1 == "pwmfan"))
  end

  defp find_cooling_fan(opts) do
    {:ok, devs} = Thermal.cooling_devices(opts)
    Enum.find(devs, &(&1.type == "pwm-fan"))
  end
end
