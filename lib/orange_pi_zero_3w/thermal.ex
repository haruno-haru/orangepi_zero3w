defmodule OrangePiZero3W.Thermal do
  @moduledoc """
  Thermal zone and cooling device telemetry for Orange Pi Zero 3W (Allwinner A733).

  The A733 exposes five on-die thermal sensors under `/sys/class/thermal/thermal_zone*`:

    * `:cpu_big` (`"cpub_thermal_zone"`, Cortex-A76 cluster)
    * `:cpu_little` (`"cpul_thermal_zone"`, Cortex-A55 cluster)
    * `:gpu` (`"gpu_thermal_zone"`, PowerVR GPU)
    * `:npu` (`"npu_thermal_zone"`, VeriSilicon NPU)
    * `:ddr` (`"ddr_thermal_zone"`, DRAM controller)
  """

  alias OrangePiZero3W.Sysfs

  defmodule Zone do
    @moduledoc "A single Linux thermal zone reading."

    @type name :: :cpu_big | :cpu_little | :gpu | :npu | :ddr | String.t()

    @type t :: %__MODULE__{
            id: String.t(),
            name: name(),
            raw_type: String.t(),
            millicelsius: integer(),
            celsius: float()
          }

    @enforce_keys [:id, :name, :raw_type, :millicelsius, :celsius]
    defstruct [:id, :name, :raw_type, :millicelsius, :celsius]
  end

  defmodule CoolingDevice do
    @moduledoc "A Linux thermal cooling device entry."

    @type t :: %__MODULE__{
            id: String.t(),
            type: String.t(),
            cur_state: non_neg_integer() | nil,
            max_state: non_neg_integer()
          }

    @enforce_keys [:id, :type, :cur_state, :max_state]
    defstruct [:id, :type, :cur_state, :max_state]
  end

  @known_types %{
    "cpub_thermal_zone" => :cpu_big,
    "cpul_thermal_zone" => :cpu_little,
    "gpu_thermal_zone" => :gpu,
    "npu_thermal_zone" => :npu,
    "ddr_thermal_zone" => :ddr
  }

  @doc """
  Lists all readable thermal zones sorted by zone index.

  ## Options
    * `:sysfs_root` - override `/sys` root directory
  """
  @spec zones(keyword()) :: {:ok, [Zone.t()]}
  def zones(opts \\ []) when is_list(opts) do
    dir = Path.join([Sysfs.sysfs_root(opts), "class", "thermal"])

    entries =
      dir
      |> Sysfs.list_indexed("thermal_zone")
      |> Enum.flat_map(fn path ->
        case read_zone(path) do
          {:ok, zone} -> [zone]
          {:error, _} -> []
        end
      end)

    {:ok, entries}
  end

  @doc """
  Reads a single thermal zone by semantic atom (e.g. `:cpu_big`, `:npu`),
  raw type string, or sysfs directory name (e.g. `"thermal_zone0"`).
  """
  @spec zone(Zone.name(), keyword()) :: {:ok, Zone.t()} | {:error, :enoent}
  def zone(target, opts \\ []) when is_list(opts) do
    {:ok, list} = zones(opts)

    case Enum.find(list, fn z ->
           z.name == target or z.id == target or z.raw_type == target
         end) do
      nil -> {:error, :enoent}
      found -> {:ok, found}
    end
  end

  @doc """
  Returns the hottest thermal zone struct.
  """
  @spec hottest_zone(keyword()) :: {:ok, Zone.t()} | {:error, :enoent}
  def hottest_zone(opts \\ []) when is_list(opts) do
    case zones(opts) do
      {:ok, []} -> {:error, :enoent}
      {:ok, list} -> {:ok, Enum.max_by(list, & &1.millicelsius)}
    end
  end

  @doc """
  Returns the hottest thermal zone reading in degrees Celsius.
  """
  @spec max_celsius(keyword()) :: {:ok, float()} | {:error, :enoent}
  def max_celsius(opts \\ []) when is_list(opts) do
    with {:ok, zone} <- hottest_zone(opts) do
      {:ok, zone.celsius}
    end
  end

  @doc """
  Lists all thermal cooling devices under `/sys/class/thermal/cooling_device*`.

  A Linux `THERMAL_NO_TARGET` (`-1`) value in `cur_state` is normalized to `nil`.
  """
  @spec cooling_devices(keyword()) :: {:ok, [CoolingDevice.t()]}
  def cooling_devices(opts \\ []) when is_list(opts) do
    dir = Path.join([Sysfs.sysfs_root(opts), "class", "thermal"])

    entries =
      dir
      |> Sysfs.list_indexed("cooling_device")
      |> Enum.flat_map(fn path ->
        case read_cooling_device(path) do
          {:ok, dev} -> [dev]
          {:error, _} -> []
        end
      end)

    {:ok, entries}
  end

  defp read_zone(path) do
    with {:ok, raw_type} <- Sysfs.read_trimmed(Path.join(path, "type")),
         {:ok, mc} <- Sysfs.read_integer(Path.join(path, "temp")) do
      {:ok,
       %Zone{
         id: Path.basename(path),
         name: Map.get(@known_types, raw_type, raw_type),
         raw_type: raw_type,
         millicelsius: mc,
         celsius: Float.round(mc / 1000.0, 3)
       }}
    end
  end

  defp read_cooling_device(path) do
    with {:ok, type} <- Sysfs.read_trimmed(Path.join(path, "type")),
         {:ok, cur} <- Sysfs.read_integer(Path.join(path, "cur_state")),
         {:ok, max} <- Sysfs.read_integer(Path.join(path, "max_state")),
         true <- cur >= -1 and max >= 0 do
      {:ok,
       %CoolingDevice{
         id: Path.basename(path),
         type: type,
         cur_state: if(cur == -1, do: nil, else: cur),
         max_state: max
       }}
    else
      _ -> {:error, :invalid_format}
    end
  end
end
