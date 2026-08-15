defmodule OrangePiZero3W.BluetoothTest do
  use ExUnit.Case, async: true

  alias OrangePiZero3W.Bluetooth

  setup do
    base =
      Path.join(
        System.tmp_dir!(),
        "opiz3w_bt_test_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(base)
    on_exit(fn -> File.rm_rf!(base) end)
    {:ok, dir: base}
  end

  defp write_script(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, body)
    File.chmod!(path, 0o755)
    path
  end

  test "check/1 parses rfkill state, handles failures, non-exec scripts, output caps, and timeouts",
       %{dir: dir} do
    ok_script =
      write_script(dir, "bt_ok.sh", """
      #!/bin/sh
      echo "orangepi-bluetooth: prerequisites found; ttyS1 H4 1500000 baud, flow control, rfkill soft=0"
      exit 0
      """)

    assert {:ok, %{rfkill_soft: 0, output: out}} = Bluetooth.check(script_path: ok_script)
    assert out =~ "prerequisites found"

    fail_script =
      write_script(dir, "bt_fail.sh", """
      #!/bin/sh
      echo "orangepi-bluetooth: missing /dev/ttyS1" >&2
      exit 1
      """)

    assert {:error, %{exit_status: 1, output: err}} = Bluetooth.check(script_path: fail_script)
    assert err =~ "missing /dev/ttyS1"

    non_exec = Path.join(dir, "not_exec.sh")
    File.write!(non_exec, "#!/bin/sh\necho hi\n")
    File.chmod!(non_exec, 0o644)
    assert {:error, :eacces} = Bluetooth.check(script_path: non_exec)
    assert {:error, :eacces} = Bluetooth.check(script_path: dir)

    flood_script =
      write_script(dir, "bt_flood.sh", """
      #!/bin/sh
      while :; do
        echo "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
      done
      """)

    assert {:error, :output_too_large} =
             Bluetooth.check(script_path: flood_script, timeout: 1_000, max_output_bytes: 1_024)

    slow_script =
      write_script(dir, "bt_slow.sh", """
      #!/bin/sh
      child=
      trap 'kill "$child" 2>/dev/null; exit 143' TERM
      sleep 30 &
      child=$!
      wait "$child"
      """)

    assert {:error, :timeout} = Bluetooth.check(script_path: slow_script, timeout: 150)
    assert {:error, :enoent} = Bluetooth.check(script_path: Path.join(dir, "missing"))
  end

  test "hci_controller/1 resolves multi-hop symlinks and resists sysfs_root substring spoofing",
       %{
         dir: dir
       } do
    # Place sysfs_root inside a directory containing "ttyS1" to ensure no false match
    spoof_sysfs = Path.join([dir, "ttyS1", "sys"])
    usb_dir = Path.join(spoof_sysfs, "devices/platform/usb0/hci1")
    bt_dir = Path.join(spoof_sysfs, "class/bluetooth")
    File.mkdir_p!(usb_dir)
    File.mkdir_p!(bt_dir)
    File.ln_s!(usb_dir, Path.join(bt_dir, "hci1"))

    assert Bluetooth.hci_controller(sysfs_root: spoof_sysfs) == nil

    # Multi-hop symlink to real ttyS1 inside sysfs_root
    real_tty = Path.join(spoof_sysfs, "devices/platform/ttyS1/hci0")
    hop1 = Path.join(spoof_sysfs, "devices/hop_link")
    File.mkdir_p!(real_tty)
    File.ln_s!(real_tty, hop1)
    File.ln_s!(hop1, Path.join(bt_dir, "hci0"))

    assert Bluetooth.hci_controller(sysfs_root: spoof_sysfs) == "hci0"
  end

  test "supervises helper, tracks ready?/await_ready, captures bounded logs, and delivers graceful SIGTERM",
       %{dir: dir} do
    marker = Path.join(dir, "term_marker")

    script =
      write_script(dir, "bt_run.sh", """
      #!/bin/sh
      child=
      trap 'echo "clean_term" > "#{marker}"; echo "detaching"; kill "$child" 2>/dev/null; exit 143' TERM
      echo "orangepi-bluetooth: attaching ttyS1"
      echo "line 2"
      echo "line 3"
      sleep 30 &
      child=$!
      wait "$child"
      """)

    sysfs = Path.join(dir, "sys")
    tty_dir = Path.join(sysfs, "devices/platform/ttyS1/hci0")
    bt_dir = Path.join(sysfs, "class/bluetooth")
    File.mkdir_p!(tty_dir)
    File.mkdir_p!(bt_dir)
    File.ln_s!(tty_dir, Path.join(bt_dir, "hci0"))

    {:ok, pid} =
      Bluetooth.start_link(
        name: nil,
        script_path: script,
        sysfs_root: sysfs,
        max_log_lines: 2,
        shutdown_timeout: 5_000
      )

    wait_until(fn -> Bluetooth.status(pid).recent_logs == ["line 2", "line 3"] end)

    assert Bluetooth.ready?(pid)
    assert {:ok, "hci0"} = Bluetooth.await_ready(pid, 500, 20)

    status = Bluetooth.status(pid)
    assert status.state == :ready
    assert is_integer(status.os_pid) and status.os_pid > 0
    assert status.hci_controller == "hci0"
    assert status.recent_logs == ["line 2", "line 3"]

    assert :ok = Bluetooth.stop(pid)
    assert File.read!(marker) == "clean_term\n"
  end

  test "falls back to SIGKILL if helper ignores SIGTERM even under stdout flood", %{dir: dir} do
    script =
      write_script(dir, "bt_stubborn.sh", """
      #!/bin/sh
      trap '' TERM
      echo "ignoring term"
      while :; do
        echo "flood"
      done
      """)

    {:ok, pid} =
      Bluetooth.start_link(
        name: nil,
        script_path: script,
        shutdown_timeout: 200
      )

    wait_until(fn -> Bluetooth.status(pid).recent_logs != [] end)

    t0 = System.monotonic_time(:millisecond)
    assert :ok = Bluetooth.stop(pid, 5_000)
    elapsed = System.monotonic_time(:millisecond) - t0
    assert elapsed >= 180 and elapsed < 2_500
  end

  test "exits cleanly when helper crashes so supervisor can restart it", %{dir: dir} do
    script =
      write_script(dir, "bt_crash.sh", """
      #!/bin/sh
      echo "boom"
      exit 7
      """)

    Process.flag(:trap_exit, true)
    {:ok, pid} = Bluetooth.start_link(name: nil, script_path: script)
    assert_receive {:EXIT, ^pid, {:bluetooth_exited, 7}}, 2_000
  end

  defp wait_until(pred, attempts \\ 50) do
    cond do
      pred.() ->
        :ok

      attempts <= 0 ->
        flunk("condition not met before timeout")

      true ->
        Process.sleep(20)
        wait_until(pred, attempts - 1)
    end
  end
end
