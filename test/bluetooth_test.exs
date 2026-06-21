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

  test "check/1 parses rfkill state and handles failures and timeouts", %{dir: dir} do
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

  test "supervises helper, captures bounded logs, and delivers graceful SIGTERM on stop", %{
    dir: dir
  } do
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

    status = Bluetooth.status(pid)
    assert status.state == :running
    assert is_integer(status.os_pid) and status.os_pid > 0
    assert status.hci_controller == "hci0"
    assert status.recent_logs == ["line 2", "line 3"]

    assert :ok = Bluetooth.stop(pid)
    assert File.read!(marker) == "clean_term\n"
  end

  test "falls back to SIGKILL if helper ignores SIGTERM", %{dir: dir} do
    script =
      write_script(dir, "bt_stubborn.sh", """
      #!/bin/sh
      trap '' TERM
      echo "ignoring term"
      while :; do
        :
      done
      """)

    {:ok, pid} =
      Bluetooth.start_link(
        name: nil,
        script_path: script,
        shutdown_timeout: 200
      )

    wait_until(fn -> Bluetooth.status(pid).recent_logs == ["ignoring term"] end)

    t0 = System.monotonic_time(:millisecond)
    assert :ok = Bluetooth.stop(pid, 5_000)
    elapsed = System.monotonic_time(:millisecond) - t0
    assert elapsed >= 180 and elapsed < 2_500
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
end
