defmodule OrangePiZero3W.CPU do
  @moduledoc """
  CPU frequency scaling (cpufreq) inspection and control for Orange Pi Zero 3W.

  The Allwinner A733 uses a big.LITTLE topology with two cpufreq policies:

    * `:little` (`policy0`, CPUs 0..5, Cortex-A55, 416 MHz to 1794 MHz)
    * `:big` (`policy6`, CPUs 6..7, Cortex-A76, 416 MHz to 2002 MHz)
  """

  alias OrangePiZero3W.Sysfs

  @max_fallback_khz 10_000_000

  defmodule Cluster do
    @moduledoc "A Linux cpufreq policy cluster."

    @type name :: :little | :big | String.t()

    @type t :: %__MODULE__{
            policy: String.t(),
            name: name(),
            cpus: [non_neg_integer()],
            governor: String.t() | nil,
            available_governors: [String.t()],
            cur_khz: non_neg_integer() | nil,
            min_khz: non_neg_integer() | nil,
            max_khz: non_neg_integer() | nil,
            available_khz: [non_neg_integer()]
          }

    @enforce_keys [:policy, :name, :cpus]
    defstruct [
      :policy,
      :name,
      :cpus,
      governor: nil,
      available_governors: [],
      cur_khz: nil,
      min_khz: nil,
      max_khz: nil,
      available_khz: []
    ]
  end

  @doc """
  Lists all cpufreq policy clusters sorted by policy index.

  ## Options
    * `:sysfs_root` - override `/sys` root directory
  """
  @spec clusters(keyword()) :: {:ok, [Cluster.t()]}
  def clusters(opts \\ []) when is_list(opts) do
    dir = Path.join([Sysfs.sysfs_root(opts), "devices", "system", "cpu", "cpufreq"])

    list =
      dir
      |> Sysfs.list_indexed("policy")
      |> Enum.flat_map(fn path ->
        case read_cluster(path) do
          {:ok, cluster} -> [cluster]
          {:error, _} -> []
        end
      end)

    {:ok, list}
  end

  @doc """
  Fetches a single cluster by semantic atom (`:little`, `:big`) or policy name
  (e.g. `"policy0"`, `"policy6"`).
  """
  @spec cluster(Cluster.name(), keyword()) :: {:ok, Cluster.t()} | {:error, :enoent}
  def cluster(target, opts \\ []) when is_list(opts) do
    {:ok, list} = clusters(opts)

    case Enum.find(list, fn c -> c.name == target or c.policy == target end) do
      nil -> {:error, :enoent}
      found -> {:ok, found}
    end
  end

  @doc """
  Changes the scaling governor for one cluster (`:little`, `:big`, `"policy0"`) or
  all clusters (`:all`) after verifying that the governor is listed in
  `scaling_available_governors`. Accepts string or atom governor names.
  """
  @spec set_governor(Cluster.name() | :all, String.t() | atom(), keyword()) ::
          :ok | {:error, term()}
  def set_governor(target, governor, opts \\ [])

  def set_governor(target, governor, opts)
      when is_atom(governor) and not is_nil(governor) and is_list(opts) do
    set_governor(target, Atom.to_string(governor), opts)
  end

  def set_governor(:all, governor, opts)
      when is_binary(governor) and governor != "" and is_list(opts) do
    {:ok, list} = clusters(opts)

    if list == [] do
      {:error, :enoent}
    else
      Enum.reduce_while(list, :ok, fn c, :ok ->
        case apply_governor(c, governor, opts) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    end
  end

  def set_governor(target, governor, opts)
      when is_binary(governor) and governor != "" and is_list(opts) do
    with {:ok, c} <- cluster(target, opts) do
      apply_governor(c, governor, opts)
    end
  end

  def set_governor(_, _, _), do: {:error, :invalid_argument}

  @doc """
  Sets `scaling_min_freq` and/or `scaling_max_freq` (in kHz) for a cluster or `:all`.

  Writes limits in safe order and attempts best-effort rollback if a two-file update
  fails halfway through.

  ## Options
    * `:min_khz` - minimum frequency in kHz
    * `:max_khz` - maximum frequency in kHz
    * `:sysfs_root` - override `/sys` root directory
  """
  @spec set_frequency_limits(Cluster.name() | :all, keyword()) :: :ok | {:error, term()}
  def set_frequency_limits(target, opts) when is_list(opts) do
    if not Keyword.keyword?(opts) do
      {:error, :invalid_argument}
    else
      min_req = Keyword.get(opts, :min_khz)
      max_req = Keyword.get(opts, :max_khz)

      if is_nil(min_req) and is_nil(max_req) do
        {:error, :invalid_argument}
      else
        case target do
          :all ->
            {:ok, list} = clusters(opts)

            if list == [] do
              {:error, :enoent}
            else
              Enum.reduce_while(list, :ok, fn c, :ok ->
                case apply_limits(c, min_req, max_req, opts) do
                  :ok -> {:cont, :ok}
                  error -> {:halt, error}
                end
              end)
            end

          _ ->
            with {:ok, c} <- cluster(target, opts) do
              apply_limits(c, min_req, max_req, opts)
            end
        end
      end
    end
  end

  def set_frequency_limits(_, _), do: {:error, :invalid_argument}

  defp apply_governor(c, governor, opts) do
    if governor in c.available_governors do
      path =
        Path.join([
          Sysfs.sysfs_root(opts),
          "devices",
          "system",
          "cpu",
          "cpufreq",
          c.policy,
          "scaling_governor"
        ])

      Sysfs.write_value(path, governor)
    else
      {:error, {:unsupported_governor, governor}}
    end
  end

  defp apply_limits(c, min_req, max_req, opts) do
    with {:ok, eff_min, eff_max} <- validate_limits(c, min_req, max_req) do
      base = Path.join([Sysfs.sysfs_root(opts), "devices", "system", "cpu", "cpufreq", c.policy])

      case {min_req, max_req} do
        {nil, _} ->
          Sysfs.write_value(Path.join(base, "scaling_max_freq"), eff_max)

        {_, nil} ->
          Sysfs.write_value(Path.join(base, "scaling_min_freq"), eff_min)

        {_, _} ->
          max_first? = is_nil(c.max_khz) or eff_min > c.max_khz

          primary =
            if max_first?,
              do: [
                {"scaling_max_freq", eff_max, c.max_khz},
                {"scaling_min_freq", eff_min, c.min_khz}
              ],
              else: [
                {"scaling_min_freq", eff_min, c.min_khz},
                {"scaling_max_freq", eff_max, c.max_khz}
              ]

          case write_pair_with_rollback(base, primary) do
            :ok ->
              :ok

            {:error, :einval} ->
              # Retry in opposite order in case kernel thermal limits moved concurrently.
              write_pair_with_rollback(base, Enum.reverse(primary))

            error ->
              error
          end
      end
    end
  end

  defp write_pair_with_rollback(base, [{f1, v1, prev1}, {f2, v2, _prev2}]) do
    with :ok <- Sysfs.write_value(Path.join(base, f1), v1) do
      case Sysfs.write_value(Path.join(base, f2), v2) do
        :ok ->
          :ok

        error ->
          if is_integer(prev1), do: _ = Sysfs.write_value(Path.join(base, f1), prev1)
          error
      end
    end
  end

  defp validate_limits(c, min_req, max_req) do
    with :ok <- check_freq_opt(min_req, c.available_khz, :invalid_min_khz),
         :ok <- check_freq_opt(max_req, c.available_khz, :invalid_max_khz) do
      eff_min = min_req || c.min_khz
      eff_max = max_req || c.max_khz

      if is_integer(eff_min) and is_integer(eff_max) and eff_min > eff_max do
        {:error, {:min_exceeds_max, eff_min, eff_max}}
      else
        {:ok, eff_min, eff_max}
      end
    end
  end

  defp check_freq_opt(nil, _avail, _err), do: :ok

  defp check_freq_opt(val, avail, err)
       when is_integer(val) and val > 0 and val <= @max_fallback_khz do
    if avail == [] or val in avail do
      :ok
    else
      {:error, {err, val, avail}}
    end
  end

  defp check_freq_opt(val, avail, err) do
    if avail == [], do: {:error, {err, val}}, else: {:error, {err, val, avail}}
  end

  defp read_cluster(path) do
    policy = Path.basename(path)

    with {:ok, cpus} <- read_cpus(path) do
      avail_govs =
        case Sysfs.read_trimmed(Path.join(path, "scaling_available_governors")) do
          {:ok, text} -> String.split(text, ~r/\s+/, trim: true)
          _ -> []
        end

      avail_khz =
        case Sysfs.read_int_list(Path.join(path, "scaling_available_frequencies")) do
          {:ok, list} -> Enum.sort(list)
          _ -> []
        end

      {:ok,
       %Cluster{
         policy: policy,
         name: classify_cluster(policy, cpus),
         cpus: cpus,
         governor: opt_string(Path.join(path, "scaling_governor")),
         available_governors: avail_govs,
         cur_khz: opt_int(Path.join(path, "scaling_cur_freq")),
         min_khz: opt_int(Path.join(path, "scaling_min_freq")),
         max_khz: opt_int(Path.join(path, "scaling_max_freq")),
         available_khz: avail_khz
       }}
    end
  end

  defp read_cpus(path) do
    case Sysfs.read_int_list(Path.join(path, "related_cpus")) do
      {:ok, cpus} when cpus != [] -> {:ok, cpus}
      _ -> Sysfs.read_int_list(Path.join(path, "affected_cpus"))
    end
  end

  defp classify_cluster("policy0", _cpus), do: :little
  defp classify_cluster("policy6", _cpus), do: :big
  defp classify_cluster(policy, _cpus), do: policy

  defp opt_string(path) do
    case Sysfs.read_trimmed(path) do
      {:ok, ""} -> nil
      {:ok, v} -> v
      _ -> nil
    end
  end

  defp opt_int(path) do
    case Sysfs.read_integer(path) do
      {:ok, v} when v >= 0 -> v
      _ -> nil
    end
  end
end
