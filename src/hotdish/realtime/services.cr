module Hotdish
  module Realtime
    class Services
      getter started = Atomic(Bool).new(false)
      getter pruning = Atomic(Bool).new(false)
      getter consoles : ConsoleTails { ConsoleTails.new(->(name : String) { Directory.console_reader(name) }) }
      getter spawner : Terminal::Spawner { Terminal::DefaultSpawner.new(Keys.ssh_private_key_path, Keys.known_hosts_path) }
    end
  end
end
