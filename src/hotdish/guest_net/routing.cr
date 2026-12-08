require "log"
require "../vms/ipv4"
require "../vms/ipv6"

module Hotdish
  module GuestNet
    module Routing
      TABLE_BASE    = 101
      RULE_PRIORITY = 100

      record Entry, address : String, prefix : Int32, gateway : String, on_link : Bool = false do
        def ipv6? : Bool
          address.includes?(':')
        end
      end

      record Default, gateway : String, on_link : Bool, ipv6 : Bool

      record Table, id : Int32, ipv6 : Bool, gateway : String, networks : Array(String), sources : Array(String)

      record Plan, defaults : Array(Default), tables : Array(Table) do
        def policy? : Bool
          !tables.empty?
        end

        def default_for(ipv6 : Bool) : Default?
          defaults.find { |entry| entry.ipv6 == ipv6 }
        end

        def tables_for(ipv6 : Bool) : Array(Table)
          tables.select { |table| table.ipv6 == ipv6 }
        end
      end

      def self.plan(entries : Array(Entry)) : Plan
        defaults = [] of Default
        tables = [] of Table
        next_id = TABLE_BASE
        {false, true}.each do |ipv6|
          family = entries.select { |entry| entry.ipv6? == ipv6 }
          lead = family.find { |entry| !entry.gateway.empty? }
          next unless lead
          main_gateway = normalize(lead.gateway)
          defaults << Default.new(lead.gateway, lead.on_link || ipv6, ipv6)
          others = family.reject { |entry| entry.gateway.empty? || normalize(entry.gateway) == main_gateway }
          others.group_by { |entry| normalize(entry.gateway) }.each do |gateway, members|
            networks = members.compact_map { |entry| network_of(entry) }.uniq
            sources = members.map { |entry| "#{normalize(entry.address)}/#{ipv6 ? 128 : 32}" }.uniq
            tables << Table.new(next_id, ipv6, gateway, networks, sources)
            next_id += 1
          end
        end
        Plan.new(defaults, tables)
      end

      def self.write_netplan(io : IO, indent : String, plan : Plan, literal_default : Bool = true, policy : Bool = true) : Nil
        tables = policy ? plan.tables : [] of Table
        return if plan.defaults.empty? && tables.empty?
        io << indent << "routes:\n"
        plan.defaults.each do |entry|
          io << indent << "  - to: " << default_target(entry.ipv6, literal_default) << "\n"
          io << indent << "    via: \"" << entry.gateway << "\"\n"
          io << indent << "    on-link: true\n" if entry.on_link
        end
        tables.each do |table|
          io << indent << "  - to: " << default_target(table.ipv6, literal_default) << "\n"
          io << indent << "    via: \"" << table.gateway << "\"\n"
          io << indent << "    on-link: true\n"
          io << indent << "    table: " << table.id << "\n"
          table.networks.each do |network|
            io << indent << "  - to: \"" << network << "\"\n"
            io << indent << "    scope: link\n"
            io << indent << "    table: " << table.id << "\n"
          end
        end
        return if tables.empty?
        io << indent << "routing-policy:\n"
        tables.each do |table|
          table.sources.each do |source|
            io << indent << "  - from: \"" << source << "\"\n"
            io << indent << "    table: " << table.id << "\n"
            io << indent << "    priority: " << RULE_PRIORITY << "\n"
          end
        end
      end

      def self.write_keyfile(io : IO, plan : Plan, ipv6 : Bool, first_route : Int32) : Nil
        route = first_route
        rule = 1
        plan.tables_for(ipv6).each do |table|
          io << "route" << route << "=" << (ipv6 ? "::/0" : "0.0.0.0/0") << "," << table.gateway << "\n"
          io << "route" << route << "_options=onlink=true,table=" << table.id << "\n"
          route += 1
          table.networks.each do |network|
            io << "route" << route << "=" << network << "\n"
            io << "route" << route << "_options=table=" << table.id << "\n"
            route += 1
          end
          table.sources.each do |source|
            io << "routing-rule" << rule << "=priority " << RULE_PRIORITY << " from " << source << " table " << table.id << "\n"
            rule += 1
          end
        end
      end

      private def self.default_target(ipv6 : Bool, literal : Bool) : String
        return "default" if literal
        ipv6 ? "\"::/0\"" : "\"0.0.0.0/0\""
      end

      private def self.normalize(address : String) : String
        if address.includes?(':')
          VMs::IPv6.parse?(address).try { |value| VMs::IPv6.format(value) } || address.strip.downcase
        else
          VMs::IPv4.parse?(address).try { |value| VMs::IPv4.format(value) } || address.strip
        end
      end

      private def self.network_of(entry : Entry) : String?
        if entry.ipv6?
          return nil if entry.prefix >= 128
          value = VMs::IPv6.parse?(entry.address) || return nil
          "#{VMs::IPv6.format(value & VMs::IPv6.mask(entry.prefix))}/#{entry.prefix}"
        else
          return nil if entry.prefix >= 32
          value = VMs::IPv4.parse?(entry.address) || return nil
          "#{VMs::IPv4.format(value & VMs::IPv4.mask(entry.prefix))}/#{entry.prefix}"
        end
      end
    end
  end
end
