require "./defaults_form/cards"
require "./defaults_form/navigation"
require "./defaults_form/check"
require "./defaults_form/after_save"

require "../forms/settings_form"
require "../../vms/images"
require "../../isos/rules"
require "../../isos"
require "../../host_hardening/policy"
require "../../remote/remote"
require "../../backups/schedule"
require "../../vms/limits"
require "../../snapshots/policy"
require "../api"
require "../presenters/vm_presenter"
require "../params"
require "../../backups/store"

module Hotdish
  module Web
    module Forms
      module DefaultsForm
        extend self

        CONNECT_OPTIONS = [
          Forms::SettingsForm::Option.new("tailscale", "Over Tailscale (recommended)"),
          Forms::SettingsForm::Option.new("public", "Over a public address"),
        ]

        SSH_OPTIONS = HostHardening::Policy::SSH_LISTEN_LABELS.map { |value, label| Forms::SettingsForm::Option.new(value, label) }

        FIREWALL_OPTIONS = HostHardening::Policy::FIREWALL_LABELS.map { |value, label| Forms::SettingsForm::Option.new(value, label) }

        CPU_MODE_OPTIONS = [
          Forms::SettingsForm::Option.new("host-model", "Like the host's CPU, host-model (recommended)"),
          Forms::SettingsForm::Option.new("host-passthrough", "Exactly the host's CPU, host-passthrough"),
        ]

        def groups : Array(Forms::SettingsForm::Card)
          Cards.new.groups
        end

        alias BackupDefaults = ::Hotdish::Backups::ScheduleDefaults

        BACKUP_FREQUENCY_OPTIONS = [
          Forms::SettingsForm::Option.new("daily", "Every day"),
          Forms::SettingsForm::Option.new("weekly", "Once a week"),
          Forms::SettingsForm::Option.new("off", "Off"),
        ]

        BACKUP_HOUR_OPTIONS = (0..23).map { |hour| Forms::SettingsForm::Option.new(hour.to_s, "#{hour.to_s.rjust(2, '0')}:00") }

        BACKUP_WEEKDAY_OPTIONS = ::Hotdish::Backups::Schedule::WEEKDAYS.map_with_index { |day, index| Forms::SettingsForm::Option.new(index.to_s, day) }

        BACKUP_COPY_OPTIONS = [
          Forms::SettingsForm::Option.new("host", "Copy on the host first"),
          Forms::SettingsForm::Option.new("stream", "Stream directly to storage"),
        ]

        def backups_card : Forms::SettingsForm::Card
          Cards.new.backups_card
        end

        def limits_card : Forms::SettingsForm::Card
          Cards.new.limits_card
        end

        def snapshots_card : Forms::SettingsForm::Card
          Cards.new.snapshots_card
        end

        def servers_card : Forms::SettingsForm::Card
          Cards.new.servers_card
        end

        def checkins_card : Forms::SettingsForm::Card
          Cards.new.checkins_card
        end

        def heavy_jobs_card : Forms::SettingsForm::Card
          Cards.new.heavy_jobs_card
        end

        def firewall_warning(port : Int32) : String
          Cards.new.firewall_warning(port)
        end

        def hardening_card : Forms::SettingsForm::Card
          Cards.new.hardening_card
        end

        def panel_card : Forms::SettingsForm::Card
          Cards.new.panel_card
        end

        def sentence(message : String?) : String
          Presenters::VMPresenter.sentence(message || "that didn't work")
        end

        def fields : Array(Forms::SettingsForm::Field)
          Cards.new.fields
        end

        SECTIONS = [
          {"vms", "VMs", ["vm", "limits", "backups", "snapshots", "capacity"]},
          {"servers", "Hosts", ["servers", "checkins", "heavy_jobs", "hardening"]},
          {"panel", "Panel", ["panel", "retention"]},
        ]

        TAB_LABELS = {
          "vm"         => "New VMs",
          "limits"     => "Speed limits",
          "capacity"   => "Capacity",
          "retention"  => "Retention",
          "backups"    => "Backups",
          "snapshots"  => "Snapshots",
          "servers"    => "Host connection",
          "checkins"   => "Check-ins",
          "heavy_jobs" => "Heavy jobs",
          "hardening"  => "Hardening",
          "panel"      => "Public panel",
        }

        def find_card(id : String?) : Forms::SettingsForm::Card?
          Cards.new.find_card(id)
        end

        def path(card : Forms::SettingsForm::Card) : String
          Navigation.new.path(card)
        end

        def section_for(card_id : String?) : {String, String, Array(String)}
          Navigation.new.section_for(card_id)
        end

        def sections(cards : Array(Forms::SettingsForm::Card)) : Array({String, String, Array(Forms::SettingsForm::Card)})
          Navigation.new.sections(cards)
        end

        def tabs(current : String?) : Array({String, String, Bool})
          Navigation.new.tabs(current)
        end

        def status(card : Forms::SettingsForm::Card) : {String, Bool}?
          Navigation.new.status(card)
        end

        def cross_check(all : Array(Forms::SettingsForm::Field), params : Hash(String, String)) : Array(String)
          Check.new.cross_check(all, params)
        end

        def after_save(changed : Array(String), changes : Hash(String, {String, String}) = {} of String => {String, String}) : Array(String)
          AfterSave.new.after_save(changed, changes)
        end
      end
    end
  end
end
