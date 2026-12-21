require "../application"

module Hotdish
  class Application
    getter agent = Remote::Agent::RuntimeState.new
    getter realtime = Realtime::Services.new
    getter monitoring = Monitoring::Services.new
    getter panel_node = Tailscale::PanelNode.new
    getter tailscale = Tailscale::ClientCache.new
    getter fake_move_lanes = FakeHost::MoveLanes.new
    getter move_gates = VMs::Move::Gates.new
    getter network_reservations = PrivateNetworks::Reservations.new
    getter scratch = Backups::ScratchSpace::Claims.new
    getter speed_tests = Backups::SpeedTests.new
    getter remote = Remote::ControllerState.new
    getter connections = Realtime::ConnectionRegistry.new
    getter tickets = Realtime::HostShell::Tickets::Store.new
  end
end
