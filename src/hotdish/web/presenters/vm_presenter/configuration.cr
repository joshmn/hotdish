module Hotdish
  module Web
    module Presenters
      module VMPresenter
        class Configuration
          def load_features(page : VmPage, vm : Hotdish::VMs::VM) : Nil
            return unless vm.ready?
            host = Hotdish::Hosts.get?(vm.host_id)
            unless host && host.online?
              page.features_error = "#{page.host_name} is offline, so Hot Dish can't read this VM's features right now."
              return
            end
            page.features = Hotdish::VMs::Service.features(vm)
          rescue error : Hotdish::Host::Error | Hotdish::VMs::Error
            page.features_error = VMPresenter.sentence(error.message)
          end

          def integration_status(row : Hotdish::GuestIntegrations::Row) : {String, String}
            case row.status
            in .installed?      then {"success", "Installed"}
            in .outdated?       then {"warning", "Needs an update"}
            in .not_installed?  then {"secondary", "Not installed"}
            in .not_configured? then {"secondary", "Not set up"}
            in .unavailable?    then {"secondary", "Not available"}
            end
          end

          def load_pending(page : VmPage, vm : Hotdish::VMs::VM) : Nil
            return unless vm.ready?
            page.restart = Hotdish::VMs::Restarts.find?(vm.id)
            page.pending = Hotdish::VMs::Pending.current(vm)
          end

          def load_config(page : VmPage, vm : Hotdish::VMs::VM) : Nil
            return unless vm.ready?
            host = Hotdish::Hosts.get?(vm.host_id)
            unless host && host.online?
              page.config_error = "#{page.host_name} is offline, so Hot Dish can't read this VM's CPU and startup settings right now."
              return
            end
            config = Hotdish::VMs::Service.config(vm)
            page.config = config
            page.pending = Hotdish::VMs::Pending.record(vm, config)
          rescue error : Hotdish::Host::Error | Hotdish::VMs::Error
            page.config_error = VMPresenter.sentence(error.message)
          end

          def feature_rows(features : HostTypes::VmFeatures) : Array({String, String, Bool})
            [
              {"Give freed disk space back to the host", "When you delete files inside the VM, its weekly fstrim job tells the host and the VM's disk file shrinks.", features.discard},
              {"Random numbers from the host", "Gives the VM a fast source of randomness, so SSH keys and TLS don't stall right after boot.", features.rng},
              {"A fair share of the host's CPU", "When VMs compete for CPU, each one gets time in proportion to its vCPUs, so a 4 vCPU VM gets 4 times what a 1 vCPU VM gets. This one applies right away and follows the vCPU count when you resize.", features.cpu_weight},
              {"Crash recovery", "If the system inside the VM crashes, the host restarts the VM and Hot Dish raises an alert.", features.crash_recovery},
            ]
          end
        end
      end
    end
  end
end
