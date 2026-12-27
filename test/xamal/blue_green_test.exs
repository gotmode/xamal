defmodule Xamal.BlueGreenTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Xamal.BlueGreen
  alias Xamal.SSH.ConnectionPool

  defmodule FakeSSHCli do
    @behaviour :ssh_server_channel

    @impl true
    def init([handler]), do: {:ok, %{handler: handler}}

    @impl true
    def handle_msg({:ssh_channel_up, channel, conn}, state) do
      {:ok, Map.merge(state, %{channel: channel, conn: conn})}
    end

    def handle_msg(_msg, state), do: {:ok, state}

    @impl true
    def handle_ssh_msg(
          {:ssh_cm, conn, {:exec, channel, want_reply, cmd}},
          %{handler: handler} = state
        ) do
      :ssh_connection.reply_request(conn, want_reply, :success, channel)
      {status, out} = handler.(to_string(cmd))
      if out != "", do: :ssh_connection.send(conn, channel, out)
      :ssh_connection.send_eof(conn, channel)
      :ssh_connection.exit_status(conn, channel, status)
      :ssh_connection.close(conn, channel)
      {:stop, channel, state}
    end

    def handle_ssh_msg(_msg, state), do: {:ok, state}

    @impl true
    def terminate(_reason, _state), do: :ok
  end

  @config %Xamal.Configuration{
    raw_config: %{"service" => "my-app"},
    caddy: %Xamal.Configuration.Caddy{app_port: 4000},
    ssh: %Xamal.Configuration.Ssh{user: "deploy"},
    release: %Xamal.Configuration.Release{name: "webapp", mix_env: "prod"}
  }

  describe "renamed_release_message/3" do
    test "names the old release and gives the cleanup for both ports" do
      message =
        BlueGreen.renamed_release_message(
          "10.0.0.5",
          @config,
          "/etc/systemd/system/myapp@.service\n"
        )

      assert message =~ "different release name (myapp)"
      assert message =~ ~s(release.name is now "webapp")
      assert message =~ "sudo systemctl disable --now myapp@4000 myapp@4001"
      assert message =~ "sudo rm /etc/systemd/system/myapp@.service"
      assert message =~ "sudo systemctl daemon-reload"
      assert message =~ "mix xamal.server.bootstrap && mix xamal.deploy"
    end

    test "lists every old name when there are several" do
      found = "/etc/systemd/system/old_one@.service\n/etc/systemd/system/old_two@.service\n"
      message = BlueGreen.renamed_release_message("h", @config, found)

      assert message =~ "(old_one, old_two)"
      assert message =~ "sudo rm /etc/systemd/system/old_one@.service"
      assert message =~ "sudo rm /etc/systemd/system/old_two@.service"
    end
  end

  describe "swap/5 error handling" do
    @describetag :tmp_dir
    @describetag :capture_log

    setup %{tmp_dir: dir} do
      system_dir = Path.join(dir, "system")
      File.mkdir_p!(system_dir)

      {_, 0} =
        System.cmd("ssh-keygen", [
          "-q",
          "-t",
          "ed25519",
          "-N",
          "",
          "-f",
          Path.join(system_dir, "ssh_host_ed25519_key")
        ])

      {:ok, log_agent} = Agent.start_link(fn -> [] end)
      {:ok, fail_agent} = Agent.start_link(fn -> nil end)

      handler = fn cmd ->
        Agent.update(log_agent, fn cmds -> cmds ++ [cmd] end)
        fail_matcher = Agent.get(fail_agent, & &1)

        cond do
          is_function(fail_matcher, 1) and fail_matcher.(cmd) ->
            {1, "simulated failure\n"}

          String.contains?(cmd, "grep -lxF 'WorkingDirectory=") ->
            {1, ""}

          String.contains?(cmd, "cat /opt/xamal/my-app/active_port") ->
            {0, "4000\n"}

          String.starts_with?(cmd, "curl ") ->
            {0, "200"}

          true ->
            {0, ""}
        end
      end

      {:ok, daemon} =
        :ssh.daemon({127, 0, 0, 1}, 0,
          system_dir: String.to_charlist(system_dir),
          no_auth_needed: true,
          ssh_cli: {FakeSSHCli, [handler]}
        )

      {:ok, info} = :ssh.daemon_info(daemon)
      port = Keyword.fetch!(info, :port)

      on_exit(fn ->
        ConnectionPool.close_all()
        :ssh.stop_daemon(daemon)
      end)

      config = %Xamal.Configuration{
        raw_config: %{"service" => "my-app"},
        service: "my-app",
        readiness_delay: 0,
        drain_timeout: 5,
        caddy: %Xamal.Configuration.Caddy{app_port: 4000, ssl: false, hosts: []},
        ssh: %Xamal.Configuration.Ssh{user: "deploy", port: port},
        release: %Xamal.Configuration.Release{name: "webapp", mix_env: "prod"},
        health_check: %Xamal.Configuration.HealthCheck{path: "/health", interval: 0, timeout: 2}
      }

      context = %Xamal.Context{config: config}

      %{
        config: config,
        context: context,
        log_agent: log_agent,
        fail_agent: fail_agent
      }
    end

    defp fail_on(fail_agent, substring) do
      Agent.update(fail_agent, fn _ -> &String.contains?(&1, substring) end)
    end

    defp recorded_commands(log_agent), do: Agent.get(log_agent, & &1)

    defp run_swap(config, context, opts \\ [skip_hooks: true]) do
      capture_io(fn ->
        BlueGreen.swap("127.0.0.1", config, "v2", opts, context)
      end)
    end

    test "raises and halts before start or stop when link_current fails", ctx do
      fail_on(ctx.fail_agent, "ln -sfn ")

      assert_raise RuntimeError, ~r/127\.0\.0\.1/, fn ->
        run_swap(ctx.config, ctx.context)
      end

      cmds = recorded_commands(ctx.log_agent)
      refute Enum.any?(cmds, &String.contains?(&1, "systemctl start"))
      refute Enum.any?(cmds, &String.contains?(&1, "systemctl stop"))
    end

    test "raises, rolls back failed boot, and relinks current when Systemd.start fails", ctx do
      fail_on(ctx.fail_agent, "systemctl start webapp@4001")

      assert_raise RuntimeError, ~r/127\.0\.0\.1/, fn ->
        run_swap(ctx.config, ctx.context, skip_hooks: true, rollback_version: "v1")
      end

      cmds = recorded_commands(ctx.log_agent)
      refute Enum.any?(cmds, &String.starts_with?(&1, "curl "))
      refute Enum.any?(cmds, &String.contains?(&1, "systemctl stop webapp@4000"))
      assert Enum.any?(cmds, &String.contains?(&1, "systemctl stop webapp@4001"))

      relink_cmds =
        Enum.filter(cmds, fn cmd ->
          String.contains?(cmd, "ln -sfn ") and String.contains?(cmd, "/releases/v1")
        end)

      assert length(relink_cmds) == 1
    end

    test "raises and halts before reload or stop when Caddy.write_caddyfile fails", ctx do
      fail_on(ctx.fail_agent, "/opt/xamal/my-app/Caddyfile")

      assert_raise RuntimeError, ~r/127\.0\.0\.1/, fn ->
        run_swap(ctx.config, ctx.context)
      end

      cmds = recorded_commands(ctx.log_agent)
      refute Enum.any?(cmds, &String.contains?(&1, "caddy reload"))
      refute Enum.any?(cmds, &String.contains?(&1, "systemctl stop"))
    end

    test "raises when Systemd.stop of the old release fails after enabling new release and disabling old release",
         ctx do
      fail_on(ctx.fail_agent, "systemctl stop webapp@4000")

      assert_raise RuntimeError, ~r/127\.0\.0\.1/, fn ->
        run_swap(ctx.config, ctx.context)
      end

      cmds = recorded_commands(ctx.log_agent)
      assert Enum.any?(cmds, &String.contains?(&1, "> /opt/xamal/my-app/active_port"))
      assert Enum.any?(cmds, &String.contains?(&1, "systemctl enable webapp@4001"))
      assert Enum.any?(cmds, &String.contains?(&1, "systemctl disable webapp@4000"))
    end

    test "gives Systemd.stop an SSH timeout longer than drain_timeout", ctx do
      config = %{ctx.config | drain_timeout: 120}
      context = %{ctx.context | config: config}

      assert BlueGreen.stop_timeout(%{ctx.config | drain_timeout: 30}) > 30_000
      assert BlueGreen.stop_timeout(config) > 120_000

      parent = self()
      {:ok, trace_agent} = Agent.start_link(fn -> [] end)

      tracer =
        spawn_link(fn ->
          trace_loop = fn loop ->
            receive do
              {:trace, _, :call, mfa} ->
                Agent.update(trace_agent, fn calls -> calls ++ [mfa] end)
                loop.(loop)

              {:flush, from} ->
                send(from, :flushed)
            end
          end

          trace_loop.(trace_loop)
        end)

      :erlang.trace(parent, true, [:call, {:tracer, tracer}])
      :erlang.trace_pattern({Xamal.SSH, :execute, 3}, true, [:local])

      try do
        run_swap(config, context)
      after
        :erlang.trace_pattern({Xamal.SSH, :execute, 3}, false, [:local])
        :erlang.trace(parent, false, [:call])
      end

      send(tracer, {:flush, parent})
      assert_receive :flushed, 1_000

      stop_opts =
        Agent.get(trace_agent, & &1)
        |> Enum.find_value(fn
          {Xamal.SSH, :execute, [_host, cmd, opts]} ->
            if String.contains?(cmd, "systemctl stop webapp@4000"), do: opts

          _ ->
            nil
        end)

      assert is_list(stop_opts)
      assert Keyword.get(stop_opts, :timeout, 30_000) > 120_000
    end

    test "raises when Systemd.enable fails after recording active_port", ctx do
      fail_on(ctx.fail_agent, "systemctl enable webapp@4001")

      assert_raise RuntimeError, ~r/127\.0\.0\.1/, fn ->
        run_swap(ctx.config, ctx.context)
      end

      cmds = recorded_commands(ctx.log_agent)
      assert Enum.any?(cmds, &String.contains?(&1, "> /opt/xamal/my-app/active_port"))
      refute Enum.any?(cmds, &String.contains?(&1, "systemctl disable"))
    end

    test "raises when Systemd.disable fails after recording active_port", ctx do
      fail_on(ctx.fail_agent, "systemctl disable webapp@4000")

      assert_raise RuntimeError, ~r/127\.0\.0\.1/, fn ->
        run_swap(ctx.config, ctx.context)
      end

      cmds = recorded_commands(ctx.log_agent)
      assert Enum.any?(cmds, &String.contains?(&1, "> /opt/xamal/my-app/active_port"))
    end

    test "raises and halts before stopping old slot when Caddy.write_active_port fails", ctx do
      fail_on(ctx.fail_agent, "> /opt/xamal/my-app/active_port")

      assert_raise RuntimeError, ~r/127\.0\.0\.1/, fn ->
        run_swap(ctx.config, ctx.context)
      end

      cmds = recorded_commands(ctx.log_agent)
      refute Enum.any?(cmds, &String.contains?(&1, "systemctl stop webapp@4000"))
    end

    test "records active_port right after Caddy reload even when post-caddy-reload hook fails",
         %{tmp_dir: dir} = ctx do
      hooks_dir = Path.join(dir, "hooks")
      File.mkdir_p!(hooks_dir)
      hook_file = Path.join(hooks_dir, "post-caddy-reload")
      File.write!(hook_file, "#!/bin/sh\nexit 1\n")
      File.chmod!(hook_file, 0o755)

      config = %{ctx.config | hooks_path: hooks_dir, roles: []}
      context = %{ctx.context | config: config}

      assert_raise RuntimeError, ~r/post-caddy-reload/, fn ->
        run_swap(config, context, skip_hooks: false)
      end

      cmds = recorded_commands(ctx.log_agent)
      reload_idx = Enum.find_index(cmds, &String.contains?(&1, "caddy reload"))

      active_port_idx =
        Enum.find_index(cmds, &String.contains?(&1, "> /opt/xamal/my-app/active_port"))

      assert is_integer(reload_idx)
      assert is_integer(active_port_idx)
      assert reload_idx < active_port_idx
      refute Enum.any?(cmds, &String.contains?(&1, "systemctl stop webapp@4000"))
    end

    test "records active_port before hand_over rotates out the old slot in both-slots mode",
         ctx do
      both_slots_caddy = %Xamal.Configuration.Caddy{
        app_port: 4000,
        ssl: false,
        hosts: [],
        health_uri: "/up",
        health_interval: 0,
        health_fails: 0
      }

      config = %{ctx.config | caddy: both_slots_caddy}
      context = %{ctx.context | config: config}

      # Fail only when hand_over tries to rotate port 4000 out of rotation.
      Agent.update(ctx.fail_agent, fn _ ->
        fn cmd ->
          String.contains?(cmd, "rotation") and String.contains?(cmd, "4000")
        end
      end)

      assert_raise RuntimeError, ~r/take port 4000 out of rotation/, fn ->
        run_swap(config, context, skip_hooks: true)
      end

      cmds = recorded_commands(ctx.log_agent)

      active_port_idx =
        Enum.find_index(cmds, &String.contains?(&1, "> /opt/xamal/my-app/active_port"))

      rotate_out_old_idx =
        Enum.find_index(cmds, fn cmd ->
          String.contains?(cmd, "rotation") and String.contains?(cmd, "4000")
        end)

      assert is_integer(active_port_idx)
      assert is_integer(rotate_out_old_idx)
      assert active_port_idx < rotate_out_old_idx
    end

    test "completes swap, writes active_port right after traffic switches and before stopping old slot",
         ctx do
      port =
        ExUnit.CaptureIO.with_io(fn ->
          BlueGreen.swap("127.0.0.1", ctx.config, "v2", [skip_hooks: true], ctx.context)
        end)
        |> elem(0)

      assert port == 4001

      cmds = recorded_commands(ctx.log_agent)
      reload_idx = Enum.find_index(cmds, &String.contains?(&1, "caddy reload"))

      active_port_idx =
        Enum.find_index(cmds, &String.contains?(&1, "> /opt/xamal/my-app/active_port"))

      enable_idx = Enum.find_index(cmds, &String.contains?(&1, "systemctl enable webapp@4001"))
      disable_idx = Enum.find_index(cmds, &String.contains?(&1, "systemctl disable webapp@4000"))
      stop_idx = Enum.find_index(cmds, &String.contains?(&1, "systemctl stop webapp@4000"))

      assert is_integer(reload_idx)
      assert is_integer(active_port_idx)
      assert is_integer(enable_idx)
      assert is_integer(disable_idx)
      assert is_integer(stop_idx)
      assert reload_idx < active_port_idx
      assert active_port_idx < enable_idx
      assert enable_idx < disable_idx
      assert disable_idx < stop_idx
    end
  end
end
