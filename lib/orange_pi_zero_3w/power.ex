defmodule OrangePiZero3W.Power do
  @moduledoc """
  USB-C Power Delivery (`tcpm_source_psy_*`) hwmon telemetry for Orange Pi Zero 3W.

  Discovers the HUSB311 / FUSB302 Type-C PD power supply hwmon node dynamically
  under `/sys/class/hwmon/hwmon*`.
  """

  alias OrangePiZero3W.Sysfs

  @type usb_pd_info :: %{
          hwmon: String.t(),
          name: String.t(),
          voltage_mv: non_neg_integer() | nil,
          min_voltage_mv: non_neg_integer() | nil,
          max_voltage_mv: non_neg_integer() | nil,
          current_ma: non_neg_integer() | nil,
          max_current_ma: non_neg_integer() | nil,
          power_mw: non_neg_integer() | nil
        }

  @doc """
  Reads USB-C PD voltage and current attributes from the `tcpm_source_psy_*` hwmon device.

  ## Options
    * `:sysfs_root` - override `/sys` root directory
  """
  @spec usb_pd(keyword()) :: {:ok, usb_pd_info()} | {:error, :enoent}
  def usb_pd(opts \\ []) when is_list(opts) do
    with {:ok, {hwmon_id, dir, name}} <-
           Sysfs.find_hwmon(opts, &String.starts_with?(&1, "tcpm_source_psy")) do
      v = opt_non_neg_int(Path.join(dir, "in0_input"))
      c = opt_non_neg_int(Path.join(dir, "curr1_input"))

      power_mw =
        if is_integer(v) and is_integer(c) do
          div(v * c, 1000)
        else
          nil
        end

      {:ok,
       %{
         hwmon: hwmon_id,
         name: name,
         voltage_mv: v,
         min_voltage_mv: opt_non_neg_int(Path.join(dir, "in0_min")),
         max_voltage_mv: opt_non_neg_int(Path.join(dir, "in0_max")),
         current_ma: c,
         max_current_ma: opt_non_neg_int(Path.join(dir, "curr1_max")),
         power_mw: power_mw
       }}
    end
  end

  defp opt_non_neg_int(path) do
    case Sysfs.read_integer(path) do
      {:ok, v} when v >= 0 -> v
      _ -> nil
    end
  end
end
