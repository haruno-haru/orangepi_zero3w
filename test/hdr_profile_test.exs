defmodule OrangePiZero3W.HDRProfileTest do
  use ExUnit.Case, async: true

  alias OrangePiZero3W.HDRProfile

  defmodule FakeAtomic do
    def set_property(ops, obj_id, prop, val) do
      ops ++ [{obj_id, prop, val}]
    end
  end

  test "matches?/1 matches only sunxi-drm" do
    assert HDRProfile.matches?(%{name: "sunxi-drm", desc: "allwinnertech SoC DRM"})
    refute HDRProfile.matches?(%{name: "vc4"})
    refute HDRProfile.matches?(%{name: "amdgpu"})
    refute HDRProfile.matches?(nil)
  end

  test "decodes connector capability bitmasks and capabilities/1" do
    assert HDRProfile.decode_dynamic_range_support(3) == [:sdr, :hdr10]
    assert HDRProfile.decode_dynamic_range_support(15) == [:sdr, :hdr10, :hdr10p, :hlg]

    assert HDRProfile.decode_pixel_format_support(71) == [
             :rgb888_8bit,
             :yuv444_8bit,
             :yuv422_8bit,
             :yuv422_10bit
           ]

    conn = %{
      id: 146,
      properties: %{
        "dynamicrange_support" => %{value: 3},
        "pixelformat_support" => %{value: 71}
      }
    }

    assert {:ok,
            %{
              dynamic_ranges: [:sdr, :hdr10],
              pixel_formats: [:rgb888_8bit, :yuv444_8bit, :yuv422_8bit, :yuv422_10bit]
            }} = HDRProfile.capabilities(conn)

    assert {:error, :missing_capabilities} = HDRProfile.capabilities(%{id: 146})
  end

  test "configure_hdr/3 builds verified SDR-to-HDR10 atomic properties via set_property/4" do
    ctx = %{
      connector: %{
        id: 146,
        properties: %{
          "dynamicrange_support" => %{value: 3},
          "pixelformat_support" => %{value: 71}
        }
      },
      plane: %{id: 92}
    }

    assert {:ok, ops} =
             HDRProfile.configure_hdr([], ctx,
               mode: :hdr10,
               input: :sdr,
               atomic_module: FakeAtomic
             )

    assert ops == [
             {146, "dynamicrange", 2},
             {146, "pixelformat", 64},
             {92, "EOTF", 1},
             {92, "COLOR_SPACE", 1},
             {92, "COLOR_RANGE", 1}
           ]
  end

  test "configure_hdr/3 auto-selects supported 10-bit pixel format and inspects device/topology props" do
    # Sink supports HDR10 (bit 1 = 2) and YUV420_10BITS (bit 7 = 128), not YUV422_10BITS
    ctx = %{
      connector_id: 146,
      device: %{
        properties: %{
          146 => %{
            "dynamicrange_support" => %{value: 3},
            "pixelformat_support" => %{value: 129}
          }
        }
      }
    }

    assert {:ok, [{146, "dynamicrange", 2}, {146, "pixelformat", 128}]} =
             HDRProfile.configure_hdr([], ctx, mode: :hdr10, atomic_module: FakeAtomic)
  end

  test "configure_hdr/3 supports native PQ HDR10 input, SDR output, and 12-bit integer masks" do
    ctx = %{connector_id: 146, plane_id: 92}

    assert {:ok, pq_ops} =
             HDRProfile.configure_hdr([], ctx,
               mode: :hdr10,
               input: :hdr10,
               atomic_module: FakeAtomic
             )

    assert pq_ops == [
             {146, "dynamicrange", 2},
             {146, "pixelformat", 64},
             {92, "EOTF", 16},
             {92, "COLOR_SPACE", 7},
             {92, "COLOR_RANGE", 2}
           ]

    assert {:ok, sdr_ops} =
             HDRProfile.configure_hdr([], ctx,
               mode: :sdr,
               atomic_module: FakeAtomic
             )

    assert sdr_ops == [
             {146, "dynamicrange", 1},
             {146, "pixelformat", 1},
             {92, "EOTF", 1},
             {92, "COLOR_SPACE", 1},
             {92, "COLOR_RANGE", 1}
           ]

    assert {:ok, 1024} = HDRProfile.encode_pixel_format(1024)
    assert {:error, {:invalid_pixel_format, 3}} = HDRProfile.encode_pixel_format(3)
    assert {:error, {:invalid_mode, 3}} = HDRProfile.encode_dynamic_range(3)
  end

  test "configure_hdr/3 enforces strict capabilities including zero mask and missing plane_id" do
    ctx = %{
      connector: %{
        id: 146,
        properties: %{
          "dynamicrange_support" => %{value: 3},
          "pixelformat_support" => %{value: 71}
        }
      }
    }

    assert {:error, {:unsupported_dynamic_range, :hlg}} =
             HDRProfile.configure_hdr([], ctx, mode: :hlg, atomic_module: FakeAtomic)

    assert {:error, {:unsupported_pixel_format, :yuv420_10bit}} =
             HDRProfile.configure_hdr([], ctx,
               mode: :hdr10,
               pixel_format: :yuv420_10bit,
               atomic_module: FakeAtomic
             )

    # Zero capability mask must fail strict validation
    zero_ctx = %{
      connector: %{
        id: 146,
        properties: %{"dynamicrange_support" => %{value: 0}, "pixelformat_support" => %{value: 0}}
      }
    }

    assert {:error, {:unsupported_dynamic_range, :hdr10}} =
             HDRProfile.configure_hdr([], zero_ctx, mode: :hdr10, atomic_module: FakeAtomic)

    # Explicit plane options without plane_id must not be silently dropped
    assert {:error, :missing_plane_id} =
             HDRProfile.configure_hdr([], ctx,
               mode: :hdr10,
               input: :hdr10,
               atomic_module: FakeAtomic
             )

    assert {:ok, [{146, "dynamicrange", 8}, {146, "pixelformat", 64}]} =
             HDRProfile.configure_hdr([], ctx,
               mode: :hlg,
               strict_capabilities: false,
               atomic_module: FakeAtomic
             )
  end

  test "configure_hdr/3 validates missing connector, non-atom atomic_module, and bad options" do
    assert {:error, :missing_connector_id} =
             HDRProfile.configure_hdr([], %{}, atomic_module: FakeAtomic)

    assert {:error, {:missing_atomic_module, "not_a_mod"}} =
             HDRProfile.configure_hdr([], %{connector_id: 146}, atomic_module: "not_a_mod")

    assert {:error, {:invalid_mode, :dolby}} =
             HDRProfile.configure_hdr([], %{connector_id: 146},
               mode: :dolby,
               atomic_module: FakeAtomic
             )

    assert {:error, {:invalid_eotf, 99}} =
             HDRProfile.configure_hdr([], %{connector_id: 146, plane_id: 92},
               eotf: 99,
               atomic_module: FakeAtomic
             )
  end

  test "configure_picture/3 validates 0..100 CRTC picture controls and rejects unknown keys" do
    assert {:ok, ops} =
             HDRProfile.configure_picture([], %{id: 99},
               brightness: 55,
               contrast: 50,
               saturation: 60,
               hue: 48,
               atomic_module: FakeAtomic
             )

    assert ops == [
             {99, "brightness", 55},
             {99, "contrast", 50},
             {99, "saturation", 60},
             {99, "hue", 48}
           ]

    assert {:error, {:invalid_picture_control, :brightness, 101}} =
             HDRProfile.configure_picture([], 99, brightness: 101, atomic_module: FakeAtomic)

    assert {:error, {:unknown_option, :brightnes}} =
             HDRProfile.configure_picture([], 99, brightnes: 60, atomic_module: FakeAtomic)
  end
end
