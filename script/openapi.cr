require "../src/hotdish"
require "./openapi/routes"

Hotdish::Web::App.draw_routes
output = Path[ARGV[0]? || "openapi.yaml"]
Hotdish::Web::Api::Routes.new.generate(output)
puts "Wrote #{output}"
