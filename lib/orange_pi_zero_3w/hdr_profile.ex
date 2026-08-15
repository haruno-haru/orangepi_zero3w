defmodule OrangePiZero3W.HDRProfile do
  @moduledoc """
  `Phosphor.DriverProfile` implementation for the Allwinner `sunxi-drm` KMS driver
  on Orange Pi Zero 3W (Allwinner A733 / DE352).

  The A733 `sunxi-drm` HDMI connector exposes vendor atomic properties rather than
  mainline `"HDR_OUTPUT_METADATA"` / `"Colorspace"`:

    * Connector `"dynamicrange"` (bitmask): `1` (`:sdr`), `2` (`:hdr10`),
      `4` (`:hdr10p`), `8` (`:hlg`)
    * Connector `"pixelformat"` (bitmask): `1` (`:rgb888_8bit`), `2` (`:yuv444_8bit`),
      `4` (`:yuv422_8bit`), `8` (`:yuv420_8bit`), `16` (`:rgb888_10bit`),
      `32` (`:yuv444_10bit`), `64` (`:yuv422_10bit`), `128` (`:yuv420_10bit`)
    * Plane `"EOTF"`, `"COLOR_SPACE"`, and `"COLOR_RANGE"` controlling the DE352
      color conversion / SDR-to-HDR10 3D LUT pipeline.

  ## Usage with Phosphor

  Register globally:

      config :phosphor, driver_profiles: [OrangePiZero3W.HDRProfile]

  Or pass explicitly:

      Phosphor.HDR.configure(
        req,
        %{device: dev, connector: conn, plane: plane},
        profile: OrangePiZero3W.HDRProfile,
        mode: :hdr10,
        input: :sdr
      )

  When scanning out an SDR RGB framebuffer (such as `XR24`) over a 4K60 HDR10 link,
  use `mode: :hdr10, input: :sdr` (the default). For native PQ HDR10 surfaces
  (such as `P010` or `AR30` PQ video), use `mode: :hdr10, input: :hdr10`.
  """

  import Bitwise

  if Code.ensure_loaded?(Phosphor.DriverProfile) do
    @behaviour Phosphor.DriverProfile
  end

  @dynamic_ranges %{
    sdr: 1 <<< 0,
    hdr10: 1 <<< 1,
    hdr10p: 1 <<< 2,
    hlg: 1 <<< 3
  }

  @dynamic_range_bits Map.values(@dynamic_ranges)

  @pixel_formats %{
    rgb888_8bit: 1 <<< 0,
    yuv444_8bit: 1 <<< 1,
    yuv422_8bit: 1 <<< 2,
    yuv420_8bit: 1 <<< 3,
    rgb888_10bit: 1 <<< 4,
    yuv444_10bit: 1 <<< 5,
    yuv422_10bit: 1 <<< 6,
    yuv420_10bit: 1 <<< 7,
    rgb888_12bit: 1 <<< 8,
    yuv444_12bit: 1 <<< 9,
    yuv422_12bit: 1 <<< 10,
    yuv420_12bit: 1 <<< 11
  }

  @pixel_format_bits Map.values(@pixel_formats)
  @hdr_pixel_format_priority [:yuv422_10bit, :yuv420_10bit, :yuv444_10bit, :rgb888_10bit]
  @sdr_pixel_format_priority [:rgb888_8bit, :yuv444_8bit, :yuv422_8bit, :yuv420_8bit]

  @eotf_values %{
    reserved: 0,
    bt709: 1,
    undef: 2,
    gamma22: 4,
    sdr: 1,
    gamma28: 5,
    bt601: 6,
    smpte240m: 7,
    linear: 8,
    iec61966_2_1: 13,
    srgb: 13,
    bt2020_10bit: 14,
    bt2020_12bit: 15,
    smpte2084: 16,
    pq: 16,
    hdr10: 16,
    smpte428_1: 17,
    arib_std_b67: 18,
    hlg: 18
  }

  @color_spaces %{
    gbr: 0,
    bt709: 1,
    fcc: 2,
    bt470bg: 3,
    bt601: 4,
    smpte240m: 5,
    ycgco: 6,
    bt2020_nc: 7,
    bt2020_c: 8
  }

  @color_ranges %{
    default: 0,
    full: 1,
    limited: 2
  }

  @picture_controls %{
    brightness: "brightness",
    contrast: "contrast",
    saturation: "saturation",
    hue: "hue"
  }

  @plane_option_keys [:input, :eotf, :color_space, :color_range]

  @type dynamic_range :: :sdr | :hdr10 | :hdr10p | :hlg
  @type pixel_format ::
          :rgb888_8bit
          | :yuv444_8bit
          | :yuv422_8bit
          | :yuv420_8bit
          | :rgb888_10bit
          | :yuv444_10bit
          | :yuv422_10bit
          | :yuv420_10bit
          | :rgb888_12bit
          | :yuv444_12bit
          | :yuv422_12bit
          | :yuv420_12bit

  @doc """
  Returns `true` for the Allwinner `sunxi-drm` DRM driver.
  """
  @spec matches?(map()) :: boolean()
  def matches?(%{name: "sunxi-drm"}), do: true
  def matches?(_), do: false

  @doc """
  Decodes advertised `sunxi-drm` connector capabilities (`dynamicrange_support` and
  `pixelformat_support`) from a connector struct or `Phosphor.DriverProfile` context map.
  """
  @spec capabilities(map()) ::
          {:ok, %{dynamic_ranges: [dynamic_range()], pixel_formats: [pixel_format()]}}
          | {:error, :missing_capabilities}
  def capabilities(conn_or_ctx) when is_map(conn_or_ctx) do
    props =
      case conn_or_ctx do
        %{properties: p} when is_map(p) ->
          p

        ctx ->
          case resolve_optional_id(ctx, :connector_id, :connector) do
            nil -> %{}
            conn_id -> get_connector_props(ctx, conn_id)
          end
      end

    dr_mask = extract_mask(props, "dynamicrange_support")
    pf_mask = extract_mask(props, "pixelformat_support")

    if is_nil(dr_mask) and is_nil(pf_mask) do
      {:error, :missing_capabilities}
    else
      {:ok,
       %{
         dynamic_ranges:
           if(is_integer(dr_mask), do: decode_dynamic_range_support(dr_mask), else: []),
         pixel_formats:
           if(is_integer(pf_mask), do: decode_pixel_format_support(pf_mask), else: [])
       }}
    end
  end

  @doc """
  Appends `sunxi-drm` HDR / SDR atomic properties to `atomic`.

  ## Context keys
    * `:connector_id` or `:connector` (required) - target HDMI connector
    * `:plane_id` or `:plane` (optional; required if plane options are explicitly provided) -
      primary/video plane for `EOTF`, `COLOR_SPACE`, and `COLOR_RANGE`
    * `:device` / `:topology` (optional) - used to inspect `"dynamicrange_support"` and
      `"pixelformat_support"` properties when `:connector` is not populated

  ## Options
    * `:mode` - output link dynamic range: `:hdr10` (default), `:hlg`, `:hdr10p`, or `:sdr`
    * `:input` - source framebuffer transfer/colorspace preset: `:sdr` (default),
      `:hdr10` / `:pq`, or `:hlg`
    * `:pixel_format` - connector wire format atom, `:auto` (default), or single-bit integer
      mask. In `:auto` mode, selects the best supported format from `pixelformat_support`
      (preferring `:yuv422_10bit` for HDR and `:rgb888_8bit` for SDR).
    * `:eotf` - explicit plane `"EOTF"` atom or integer (`0..20`)
    * `:color_space` - explicit plane `"COLOR_SPACE"` atom or integer (`0..20`)
    * `:color_range` - explicit plane `"COLOR_RANGE"` atom or integer (`0..20`)
    * `:strict_capabilities` - when `true` (default) and connector properties expose
      `"dynamicrange_support"` / `"pixelformat_support"`, rejects unsupported modes
    * `:atomic_module` - override `Phosphor.Atomic` (for testing)
  """
  @spec configure_hdr(term(), map(), keyword()) :: {:ok, term()} | {:error, term()}
  def configure_hdr(atomic, ctx, opts \\ []) when is_map(ctx) and is_list(opts) do
    atomic_mod = Keyword.get(opts, :atomic_module, Phosphor.Atomic)
    mode = Keyword.get(opts, :mode, :hdr10)
    input = Keyword.get(opts, :input, :sdr)
    strict? = Keyword.get(opts, :strict_capabilities, true)
    plane_id = resolve_optional_id(ctx, :plane_id, :plane)

    with :ok <- ensure_atomic_module(atomic_mod),
         {:ok, conn_id} <- fetch_id(ctx, :connector_id, :connector, :missing_connector_id),
         :ok <- validate_plane_presence(plane_id, opts),
         {:ok, dr_val} <- encode_dynamic_range(mode),
         props = get_connector_props(ctx, conn_id),
         pf_req =
           resolve_pixel_format_request(Keyword.get(opts, :pixel_format, :auto), mode, props),
         {:ok, pf_val} <- encode_pixel_format(pf_req),
         :ok <- maybe_check_capabilities(props, strict?, mode, dr_val, pf_req, pf_val),
         {:ok, plane_props} <- resolve_plane_props(input, opts) do
      req =
        atomic
        |> atomic_mod.set_property(conn_id, "dynamicrange", dr_val)
        |> atomic_mod.set_property(conn_id, "pixelformat", pf_val)

      case plane_id do
        nil ->
          {:ok, req}

        pid ->
          req =
            req
            |> atomic_mod.set_property(pid, "EOTF", plane_props.eotf)
            |> atomic_mod.set_property(pid, "COLOR_SPACE", plane_props.color_space)
            |> atomic_mod.set_property(pid, "COLOR_RANGE", plane_props.color_range)

          {:ok, req}
      end
    end
  end

  @doc """
  Appends `sunxi-drm` CRTC picture controls (`brightness`, `contrast`, `saturation`, `hue`)
  to an atomic request.

  Each value must be an integer in `0..100` (`50` is neutral on `sunxi-drm`).
  """
  @spec configure_picture(term(), pos_integer() | %{id: pos_integer()}, keyword()) ::
          {:ok, term()} | {:error, term()}
  def configure_picture(atomic, crtc_or_id, opts) when is_list(opts) do
    atomic_mod = Keyword.get(opts, :atomic_module, Phosphor.Atomic)

    with :ok <- ensure_atomic_module(atomic_mod),
         {:ok, crtc_id} <- extract_object_id(crtc_or_id, :invalid_crtc_id),
         {:ok, updates} <- validate_picture_opts(opts) do
      req =
        Enum.reduce(updates, atomic, fn {prop_name, value}, acc ->
          atomic_mod.set_property(acc, crtc_id, prop_name, value)
        end)

      {:ok, req}
    end
  end

  @doc """
  Decodes a `sunxi-drm` `"dynamicrange_support"` bitmask into a list of atoms.
  """
  @spec decode_dynamic_range_support(non_neg_integer()) :: [dynamic_range()]
  def decode_dynamic_range_support(mask) when is_integer(mask) and mask >= 0 do
    for {name, bit} <- Enum.sort_by(@dynamic_ranges, &elem(&1, 1)),
        (mask &&& bit) != 0,
        do: name
  end

  @doc """
  Decodes a `sunxi-drm` `"pixelformat_support"` bitmask into a list of atoms.
  """
  @spec decode_pixel_format_support(non_neg_integer()) :: [pixel_format()]
  def decode_pixel_format_support(mask) when is_integer(mask) and mask >= 0 do
    for {name, bit} <- Enum.sort_by(@pixel_formats, &elem(&1, 1)),
        (mask &&& bit) != 0,
        do: name
  end

  @doc """
  Encodes a dynamic range atom or single-bit mask (`1`, `2`, `4`, `8`) to the
  `sunxi-drm` `"dynamicrange"` value.
  """
  @spec encode_dynamic_range(dynamic_range() | pos_integer()) ::
          {:ok, pos_integer()} | {:error, {:invalid_mode, term()}}
  def encode_dynamic_range(mode) when is_atom(mode) do
    case Map.fetch(@dynamic_ranges, mode) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, {:invalid_mode, mode}}
    end
  end

  def encode_dynamic_range(mask) when mask in @dynamic_range_bits do
    {:ok, mask}
  end

  def encode_dynamic_range(other), do: {:error, {:invalid_mode, other}}

  @doc """
  Encodes a pixel format atom or single-bit mask (`1..2048`, powers of two) to
  the `sunxi-drm` `"pixelformat"` value.
  """
  @spec encode_pixel_format(pixel_format() | pos_integer()) ::
          {:ok, pos_integer()} | {:error, {:invalid_pixel_format, term()}}
  def encode_pixel_format(fmt) when is_atom(fmt) do
    case Map.fetch(@pixel_formats, fmt) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, {:invalid_pixel_format, fmt}}
    end
  end

  def encode_pixel_format(mask) when mask in @pixel_format_bits do
    {:ok, mask}
  end

  def encode_pixel_format(other), do: {:error, {:invalid_pixel_format, other}}

  defp resolve_pixel_format_request(:auto, mode, props) do
    priority =
      if mode == :sdr or mode == 1 do
        @sdr_pixel_format_priority
      else
        @hdr_pixel_format_priority
      end

    case extract_mask(props, "pixelformat_support") do
      mask when is_integer(mask) and mask > 0 ->
        supported = decode_pixel_format_support(mask)
        Enum.find(priority, hd(priority), &(&1 in supported))

      _ ->
        hd(priority)
    end
  end

  defp resolve_pixel_format_request(explicit, _mode, _props), do: explicit

  defp validate_plane_presence(nil, opts) do
    if Enum.any?(@plane_option_keys, &Keyword.has_key?(opts, &1)) do
      {:error, :missing_plane_id}
    else
      :ok
    end
  end

  defp validate_plane_presence(_plane_id, _opts), do: :ok

  defp resolve_plane_props(input, opts) do
    with {:ok, defaults} <- input_defaults(input),
         {:ok, eotf} <-
           encode_table(Keyword.get(opts, :eotf, defaults.eotf), @eotf_values, :invalid_eotf),
         {:ok, cs} <-
           encode_table(
             Keyword.get(opts, :color_space, defaults.color_space),
             @color_spaces,
             :invalid_color_space
           ),
         {:ok, range} <-
           encode_table(
             Keyword.get(opts, :color_range, defaults.color_range),
             @color_ranges,
             :invalid_color_range
           ) do
      {:ok, %{eotf: eotf, color_space: cs, color_range: range}}
    end
  end

  defp input_defaults(:sdr), do: {:ok, %{eotf: :bt709, color_space: :bt709, color_range: :full}}

  defp input_defaults(:hdr10),
    do: {:ok, %{eotf: :smpte2084, color_space: :bt2020_nc, color_range: :limited}}

  defp input_defaults(:pq), do: input_defaults(:hdr10)

  defp input_defaults(:hlg),
    do: {:ok, %{eotf: :hlg, color_space: :bt2020_nc, color_range: :limited}}

  defp input_defaults(other), do: {:error, {:invalid_input, other}}

  defp encode_table(val, table, err_tag) when is_atom(val) do
    case Map.fetch(table, val) do
      {:ok, int} -> {:ok, int}
      :error -> {:error, {err_tag, val}}
    end
  end

  defp encode_table(val, _table, _err_tag) when is_integer(val) and val >= 0 and val <= 20 do
    {:ok, val}
  end

  defp encode_table(val, _table, err_tag), do: {:error, {err_tag, val}}

  defp maybe_check_capabilities(_props, false, _mode, _dr_val, _pf_req, _pf_val), do: :ok

  defp maybe_check_capabilities(props, true, mode, dr_val, pf_req, pf_val) do
    with :ok <-
           check_mask(props, "dynamicrange_support", dr_val, {:unsupported_dynamic_range, mode}),
         :ok <-
           check_mask(props, "pixelformat_support", pf_val, {:unsupported_pixel_format, pf_req}) do
      :ok
    end
  end

  defp get_connector_props(ctx, conn_id) do
    cond do
      is_map(get_in(ctx, [Access.key(:connector), Access.key(:properties)])) ->
        ctx.connector.properties

      is_map(get_in(ctx, [Access.key(:topology), Access.key(:object_properties), conn_id])) ->
        ctx.topology.object_properties[conn_id]

      is_map(get_in(ctx, [Access.key(:device), Access.key(:properties), conn_id])) ->
        ctx.device.properties[conn_id]

      true ->
        %{}
    end
  end

  defp extract_mask(props, key) when is_map(props) do
    case Map.get(props, key) do
      %{value: mask} when is_integer(mask) and mask >= 0 -> mask
      mask when is_integer(mask) and mask >= 0 -> mask
      _ -> nil
    end
  end

  defp check_mask(props, key, requested_bit, error_reason) do
    case extract_mask(props, key) do
      mask when is_integer(mask) and mask >= 0 ->
        if (mask &&& requested_bit) == requested_bit, do: :ok, else: {:error, error_reason}

      nil ->
        :ok
    end
  end

  defp validate_picture_opts(opts) do
    Enum.reduce_while(opts, {:ok, []}, fn
      {:atomic_module, _}, {:ok, acc} ->
        {:cont, {:ok, acc}}

      {opt_key, val}, {:ok, acc} ->
        case Map.fetch(@picture_controls, opt_key) do
          {:ok, prop_name} when is_integer(val) and val >= 0 and val <= 100 ->
            {:cont, {:ok, [{prop_name, val} | acc]}}

          {:ok, _prop_name} ->
            {:halt, {:error, {:invalid_picture_control, opt_key, val}}}

          :error ->
            {:halt, {:error, {:unknown_option, opt_key}}}
        end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      error -> error
    end
  end

  defp ensure_atomic_module(mod) when is_atom(mod) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, :set_property, 4) do
      :ok
    else
      {:error, {:missing_atomic_module, mod}}
    end
  end

  defp ensure_atomic_module(mod), do: {:error, {:missing_atomic_module, mod}}

  defp fetch_id(ctx, id_key, struct_key, err) do
    case resolve_optional_id(ctx, id_key, struct_key) do
      nil -> {:error, err}
      id -> {:ok, id}
    end
  end

  defp resolve_optional_id(ctx, id_key, struct_key) do
    case Map.get(ctx, id_key) do
      id when is_integer(id) and id > 0 ->
        id

      _ ->
        case Map.get(ctx, struct_key) do
          %{id: id} when is_integer(id) and id > 0 -> id
          _ -> nil
        end
    end
  end

  defp extract_object_id(id, _err) when is_integer(id) and id > 0, do: {:ok, id}
  defp extract_object_id(%{id: id}, _err) when is_integer(id) and id > 0, do: {:ok, id}
  defp extract_object_id(_, err), do: {:error, err}
end
