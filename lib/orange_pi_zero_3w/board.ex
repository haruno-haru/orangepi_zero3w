defmodule OrangePiZero3W.Board do
  @moduledoc """
  Hardware identity, memory, kernel, and RTC introspection for Orange Pi Zero 3W.

  Reads standard Linux procfs and sysfs endpoints (`/proc/device-tree/model`,
  `/proc/device-tree/compatible`, `/proc/meminfo`, `/proc/sys/kernel/osrelease`,
  and `/sys/class/rtc/rtc0`). Works on standard Linux distributions and Nerves alike.
  """

  alias OrangePiZero3W.Sysfs

  @expected_model "Orange Pi Zero 3W"
  @expected_compatible "xunlong,orangepi-zero3w"
  @a733_compatible "arm,sun60iw2p1"

  @type rtc_info :: %{
          name: String.t() | nil,
          date: String.t() | nil,
          time: String.t() | nil,
          since_epoch: non_neg_integer() | nil,
          hctosys: boolean() | nil
        }

  @type t :: %__MODULE__{
          model: String.t() | nil,
          compatible: [String.t()],
          soc: :a733 | :unknown,
          kernel: String.t() | nil,
          mem_total_kb: non_neg_integer() | nil,
          mem_available_kb: non_neg_integer() | nil,
          rtc: rtc_info() | nil
        }

  defstruct [
    :model,
    compatible: [],
    soc: :unknown,
    kernel: nil,
    mem_total_kb: nil,
    mem_available_kb: nil,
    rtc: nil
  ]

  @doc """
  Returns `true` when the running host identifies as an Orange Pi Zero 3W.

  ## Options
    * `:proc_root` - override `/proc` root directory (useful in tests)
  """
  @spec present?(keyword()) :: boolean()
  def present?(opts \\ []) when is_list(opts) do
    model = read_model(opts)
    compatible = read_compatible(opts)
    matches_board?(model, compatible)
  end

  @doc """
  Returns `true` if the given `%OrangePiZero3W.Board{}` identifies as an Orange Pi Zero 3W.
  """
  @spec matches?(t()) :: boolean()
  def matches?(%__MODULE__{model: model, compatible: compatible}) do
    matches_board?(model, compatible)
  end

  @doc """
  Reads board identity, memory totals, kernel release, and RTC status.

  ## Options
    * `:proc_root` - override `/proc` root directory
    * `:sysfs_root` - override `/sys` root directory
  """
  @spec info(keyword()) :: {:ok, t()}
  def info(opts \\ []) when is_list(opts) do
    model = read_model(opts)
    compatible = read_compatible(opts)
    {mem_total, mem_avail} = read_meminfo(opts)

    soc =
      if @a733_compatible in compatible or model == @expected_model do
        :a733
      else
        :unknown
      end

    {:ok,
     %__MODULE__{
       model: model,
       compatible: compatible,
       soc: soc,
       kernel: read_kernel(opts),
       mem_total_kb: mem_total,
       mem_available_kb: mem_avail,
       rtc: read_rtc(opts)
     }}
  end

  @doc """
  Reads the primary RTC device (`/sys/class/rtc/rtc0`).
  """
  @spec rtc(keyword()) :: {:ok, rtc_info()} | {:error, :enoent}
  def rtc(opts \\ []) when is_list(opts) do
    case read_rtc(opts) do
      nil -> {:error, :enoent}
      info -> {:ok, info}
    end
  end

  defp matches_board?(model, compatible) do
    model == @expected_model or @expected_compatible in compatible
  end

  defp read_model(opts) do
    path = Path.join([Sysfs.proc_root(opts), "device-tree", "model"])

    case Sysfs.read_trimmed(path) do
      {:ok, ""} -> nil
      {:ok, value} -> value
      {:error, _} -> nil
    end
  end

  defp read_compatible(opts) do
    path = Path.join([Sysfs.proc_root(opts), "device-tree", "compatible"])

    case Sysfs.read_bounded(path) do
      {:ok, raw} ->
        raw
        |> String.split(<<0>>, trim: true)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))

      {:error, _} ->
        []
    end
  end

  defp read_kernel(opts) do
    path = Path.join([Sysfs.proc_root(opts), "sys", "kernel", "osrelease"])

    case Sysfs.read_trimmed(path) do
      {:ok, value} -> value
      {:error, _} -> nil
    end
  end

  defp read_meminfo(opts) do
    path = Path.join(Sysfs.proc_root(opts), "meminfo")

    case Sysfs.read_bounded(path) do
      {:ok, content} ->
        {parse_mem_kb(content, "MemTotal:"), parse_mem_kb(content, "MemAvailable:")}

      {:error, _} ->
        {nil, nil}
    end
  end

  defp parse_mem_kb(content, prefix) do
    content
    |> String.split("\n")
    |> Enum.find_value(fn line ->
      if String.starts_with?(line, prefix) do
        line
        |> String.trim_leading(prefix)
        |> String.trim()
        |> String.split(~r/\s+/)
        |> List.first()
        |> case do
          nil ->
            nil

          num ->
            case Integer.parse(num) do
              {val, ""} when val >= 0 -> val
              _ -> nil
            end
        end
      end
    end)
  end

  defp read_rtc(opts) do
    dir = Path.join([Sysfs.sysfs_root(opts), "class", "rtc", "rtc0"])

    if File.dir?(dir) do
      info = %{
        name: read_opt_string(Path.join(dir, "name")),
        date: read_opt_string(Path.join(dir, "date")),
        time: read_opt_string(Path.join(dir, "time")),
        since_epoch: read_opt_non_neg_int(Path.join(dir, "since_epoch")),
        hctosys:
          case Sysfs.read_integer(Path.join(dir, "hctosys")) do
            {:ok, 1} -> true
            {:ok, 0} -> false
            _ -> nil
          end
      }

      if Enum.all?(Map.values(info), &is_nil/1), do: nil, else: info
    else
      nil
    end
  end

  defp read_opt_string(path) do
    case Sysfs.read_trimmed(path) do
      {:ok, ""} -> nil
      {:ok, v} -> v
      _ -> nil
    end
  end

  defp read_opt_non_neg_int(path) do
    case Sysfs.read_integer(path) do
      {:ok, v} when v >= 0 -> v
      _ -> nil
    end
  end
end
