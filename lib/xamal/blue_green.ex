defmodule Xamal.BlueGreen do
  @moduledoc false

  import Xamal.Hooks
  import Xamal.Output
  import Xamal.Remote

  alias Xamal.Commands.{Caddy, Server, Systemd}
  alias Xamal.{Configuration, HealthCheck}

  @stop_timeout_buffer_seconds 30

  def swap(host, config, version, opts, context) do
    refuse_renamed_release!(host, config)
    ports = select_ports(host, config)
    rollback_version = Keyword.get(opts, :rollback_version)
    skip_hooks = Keyword.get(opts, :skip_hooks, true)
    sync_unit(host, config)
    ssh_exec!(host, Server.link_current(config, version), config)
    # A slot gets no traffic until it passed the health check below.
    rotate(host, config, :out, ports.new)
    start_release!(host, config, ports.new, rollback_version)
    wait_for_health!(host, config, ports.new, rollback_version)
    rotate(host, config, :in, ports.new)
    reload_caddy(host, config, ports.new, skip_hooks, context)
    hand_over(host, config, ports)
    enable_new_release(host, config, ports)
    stop_old_release(host, config, ports)
    ports.new
  end

  # Bootstrap is the only other place the unit is written, so without this a
  # config change to it (drain_timeout, ssh.user, ...) never reached servers.
  # The new definition applies to the instance started next in this swap; the
  # serving instance keeps running.
  defp sync_unit(host, config) do
    case ssh_exec(host, Systemd.sync_unit(config), config) do
      {:ok, output} ->
        if output =~ "unit-updated" do
          say(
            "  Updated systemd unit #{config.release.name}@.service on #{host_label(config, host)}",
            :yellow
          )
        end

      {:error, reason} ->
        raise "Failed to update the systemd unit on #{host_label(config, host)}: #{inspect(reason)}"
    end
  end

  # A release.name change would install a unit under the new name and then
  # stop instances that were never running, leaving the old-named instance
  # serving on its port and enabled for reboot. Stop before touching anything.
  defp refuse_renamed_release!(host, config) do
    case ssh_exec(host, Systemd.units_under_other_names(config), config) do
      {:ok, found} -> raise renamed_release_message(host, config, found)
      {:error, _} -> :ok
    end
  end

  @doc false
  def renamed_release_message(host, config, found) do
    old_names =
      found
      |> String.split("\n", trim: true)
      |> Enum.map(&(&1 |> Path.basename() |> String.replace_suffix("@.service", "")))

    ports = [config.caddy.app_port, Configuration.Caddy.alt_port(config.caddy)]

    cleanup =
      Enum.map_join(old_names, "\n", fn old ->
        instances = Enum.map_join(ports, " ", &"#{old}@#{&1}")

        "    sudo systemctl disable --now #{instances}\n" <>
          "    sudo rm /etc/systemd/system/#{old}@.service"
      end)

    """
    #{host_label(config, host)} runs this app under a different release name (#{Enum.join(old_names, ", ")}), \
    but release.name is now #{inspect(config.release.name)}.

    Deploying would leave the old service running on its port and enabled on \
    reboot. Renaming a release is a migration: on #{host_label(config, host)}, stop and remove the \
    old units, then bootstrap and deploy under the new name.

    #{cleanup}
        sudo systemctl daemon-reload

    Then run: mix xamal.server.bootstrap && mix xamal.deploy

    This takes the app down until the new deploy finishes.
    """
  end

  defp select_ports(host, config) do
    app_port = config.caddy.app_port
    alt_port = Configuration.Caddy.alt_port(config.caddy)
    active_port = read_active_port(host, config) || app_port
    new_port = if active_port == app_port, do: alt_port, else: app_port
    %{active: active_port, new: new_port}
  end

  defp start_release!(host, config, new_port, rollback_version) do
    case ssh_exec(host, Systemd.start(config, new_port), config) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        rollback_failed_boot(
          host,
          config,
          new_port,
          rollback_version,
          "Failed to start release on #{host_label(config, host)} (port #{new_port})!"
        )

        raise "Failed to start release on #{host_label(config, host)} (port #{new_port}): #{inspect(reason)}"
    end
  end

  defp wait_for_health!(host, config, new_port, rollback_version) do
    health_check = config.health_check
    delay = Configuration.readiness_delay(config)

    say(
      "  Waiting for health check (#{health_check.path}, timeout #{health_check.timeout}s)...",
      :magenta
    )

    Process.sleep(delay * 1000)

    case HealthCheck.wait_until_ready_remote(host, new_port, config,
           path: health_check.path,
           interval: health_check.interval,
           timeout: health_check.timeout
         ) do
      :ok ->
        say("  Health check passed on #{host_label(config, host)} (port #{new_port})", :green)

      {:error, :timeout} ->
        rollback_failed_boot(
          host,
          config,
          new_port,
          rollback_version,
          "Health check timed out on #{host_label(config, host)} (port #{new_port})!"
        )

        raise "Health check failed for #{host_label(config, host)} after #{health_check.timeout}s"
    end
  end

  defp rollback_failed_boot(host, config, new_port, rollback_version, message) do
    say("  #{message}", :red)
    ssh_exec(host, Systemd.stop(config, new_port), config, timeout: stop_timeout(config))

    if rollback_version do
      ssh_exec(host, Server.link_current(config, rollback_version), config)
    end
  end

  defp reload_caddy(host, config, new_port, skip_hooks, context) do
    run_hook("pre-caddy-reload", [skip_hooks: skip_hooks], context)

    if Configuration.Caddy.both_slots?(config.caddy) do
      # The Caddyfile names both slots, so it changes only with the config
      # itself. A reload closes every client connection Caddy holds, on every
      # site of the host, so an unchanged file is never reloaded.
      case ssh_exec(host, Caddy.write_caddyfile_if_changed(config, new_port), config) do
        {:ok, output} ->
          reload_if_changed(host, config, output)

        {:error, reason} ->
          raise "Failed to write the Caddyfile on #{host_label(config, host)}: #{inspect(reason)}"
      end
    else
      ssh_exec!(host, Caddy.write_caddyfile(config, new_port), config)
      reload_caddy!(host, config)
    end

    ssh_exec!(host, Caddy.write_active_port(config, new_port), config)
    run_hook("post-caddy-reload", [skip_hooks: skip_hooks], context)
  end

  defp reload_if_changed(host, config, output) do
    if output =~ "caddyfile-changed",
      do: reload_caddy!(host, config),
      else: say("  Caddyfile unchanged, Caddy not reloaded", :magenta)
  end

  # With both slots behind Caddy, the new slot is in rotation now. Wait for
  # Caddy's checks to see it, take the old slot out, and wait for Caddy to
  # stop sending it requests, so stopping it drops nothing.
  defp hand_over(host, config, %{active: active_port, new: new_port})
       when active_port != new_port do
    if Configuration.Caddy.both_slots?(config.caddy) do
      delay = Configuration.Caddy.rotation_delay(config.caddy)
      say("  Waiting #{delay}s for Caddy to send traffic to port #{new_port}...", :magenta)
      Process.sleep(delay * 1000)
      rotate(host, config, :out, active_port)

      say(
        "  Waiting #{delay}s for Caddy to stop sending traffic to port #{active_port}...",
        :magenta
      )

      Process.sleep(delay * 1000)
    end
  end

  defp hand_over(_host, _config, _ports), do: :ok

  defp rotate(host, config, direction, port) do
    if Configuration.Caddy.both_slots?(config.caddy) do
      cmd =
        if direction == :in,
          do: Caddy.rotate_in(config, port),
          else: Caddy.rotate_out(config, port)

      case ssh_exec(host, cmd, config) do
        {:ok, _} ->
          :ok

        {:error, reason} ->
          raise "Failed to take port #{port} #{direction} of rotation on #{host_label(config, host)}: #{inspect(reason)}"
      end
    end
  end

  @doc false
  def stop_timeout(config) do
    (max(Configuration.drain_timeout(config), 0) + @stop_timeout_buffer_seconds) * 1000
  end

  defp stop_old_release(host, config, %{active: active_port, new: new_port})
       when active_port != new_port do
    drain = Configuration.drain_timeout(config)
    say("  Stopping old release (#{drain}s drain timeout)...", :magenta)
    ssh_exec!(host, Systemd.stop(config, active_port), config, timeout: stop_timeout(config))
  end

  defp stop_old_release(_host, _config, _ports), do: :ok

  defp enable_new_release(host, config, %{active: active_port, new: new_port}) do
    ssh_exec!(host, Systemd.enable(config, new_port), config)

    if active_port != new_port do
      ssh_exec!(host, Systemd.disable(config, active_port), config)
    end
  end
end
